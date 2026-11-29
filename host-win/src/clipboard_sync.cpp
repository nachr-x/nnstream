#include "clipboard_sync.hpp"
#include "nnstream/protocol.hpp"

#include <shellapi.h>

#include <cwchar>
#include <cstring>
#include <iostream>
#include <vector>

namespace nn::win {

namespace {

constexpr UINT kMsgApplyRemoteText = WM_APP + 1;
constexpr UINT kMsgSetEnabled = WM_APP + 2;
constexpr UINT kMsgQuit = WM_APP + 3;
constexpr wchar_t kClipboardWndClassName[] = L"nnStreamClipboardSyncWindow";

std::string NormalizeToLf(const std::string& in) {
    std::string out;
    out.reserve(in.size());
    for (size_t i = 0; i < in.size(); ++i) {
        if (in[i] == '\r') {
            out.push_back('\n');
            if (i + 1 < in.size() && in[i + 1] == '\n') {
                ++i;
            }
        } else {
            out.push_back(in[i]);
        }
    }
    return out;
}

std::string NormalizeToCrLf(const std::string& lf) {
    std::string out;
    out.reserve(lf.size() + lf.size() / 8 + 8);
    for (char ch : lf) {
        if (ch == '\n') {
            out.push_back('\r');
            out.push_back('\n');
        } else {
            out.push_back(ch);
        }
    }
    return out;
}

uint64_t Fnv1a64(const std::string& s) {
    uint64_t h = 14695981039346656037ULL;
    for (unsigned char c : s) {
        h ^= static_cast<uint64_t>(c);
        h *= 1099511628211ULL;
    }
    return h;
}

bool Utf8ToWide(const std::string& utf8, std::wstring& out_wide) {
    out_wide.clear();
    if (utf8.empty()) {
        return true;
    }
    const int needed = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
    if (needed <= 0) {
        return false;
    }
    out_wide.resize(static_cast<size_t>(needed));
    const int written =
        MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out_wide.data(), needed);
    return written == needed;
}

bool WideToUtf8(const std::wstring& wide, std::string& out_utf8) {
    out_utf8.clear();
    if (wide.empty()) {
        return true;
    }
    const int needed = WideCharToMultiByte(CP_UTF8,
                                           0,
                                           wide.data(),
                                           static_cast<int>(wide.size()),
                                           nullptr,
                                           0,
                                           nullptr,
                                           nullptr);
    if (needed <= 0) {
        return false;
    }
    out_utf8.resize(static_cast<size_t>(needed));
    const int written = WideCharToMultiByte(CP_UTF8,
                                            0,
                                            wide.data(),
                                            static_cast<int>(wide.size()),
                                            out_utf8.data(),
                                            needed,
                                            nullptr,
                                            nullptr);
    return written == needed;
}

bool IsInputDesktopDefault() {
    HDESK input_desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
    if (!input_desk) {
        return false;
    }
    wchar_t name[256]{};
    DWORD bytes = 0;
    const BOOL got = GetUserObjectInformationW(input_desk, UOI_NAME, name, sizeof(name), &bytes);
    CloseDesktop(input_desk);
    return got != FALSE && _wcsicmp(name, L"Default") == 0;
}

bool OpenClipboardWithRetry(HWND hwnd) {
    for (int attempt = 0; attempt < 5; ++attempt) {
        if (OpenClipboard(hwnd)) {
            return true;
        }
        Sleep(15);
    }
    return false;
}

void SetClipboardDwordFormat(UINT format, DWORD value) {
    if (format == 0) {
        return;
    }
    HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, sizeof(DWORD));
    if (!hMem) {
        return;
    }
    auto* ptr = static_cast<DWORD*>(GlobalLock(hMem));
    if (!ptr) {
        GlobalFree(hMem);
        return;
    }
    *ptr = value;
    GlobalUnlock(hMem);
    if (!SetClipboardData(format, hMem)) {
        GlobalFree(hMem);
    }
}

} // namespace

ClipboardSync::~ClipboardSync() {
    Stop();
}

bool ClipboardSync::Start(LocalTextCallback on_local_text) {
    Stop();
    on_local_text_ = std::move(on_local_text);
    enabled_ = false;
    running_ = true;

    HANDLE ready_event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!ready_event) {
        running_ = false;
        return false;
    }

    bool init_ok = false;
    HINSTANCE hinst = GetModuleHandleW(nullptr);
    thread_ = std::thread(&ClipboardSync::ThreadMain, this, hinst, ready_event, &init_ok);
    WaitForSingleObject(ready_event, 5000);
    CloseHandle(ready_event);

    if (!init_ok) {
        Stop();
        return false;
    }
    return true;
}

void ClipboardSync::Stop() {
    running_ = false;
    enabled_ = false;

    HWND target = nullptr;
    {
        std::lock_guard<std::mutex> lock(hwnd_mutex_);
        target = hwnd_;
    }
    if (target) {
        PostMessageW(target, kMsgQuit, 0, 0);
    }

    if (thread_.joinable()) {
        thread_.join();
    }

    {
        std::lock_guard<std::mutex> lock(hwnd_mutex_);
        hwnd_ = nullptr;
    }
    {
        std::lock_guard<std::mutex> lock(pending_mutex_);
        pending_remote_text_.clear();
    }
}

void ClipboardSync::SetEnabled(bool enabled) {
    enabled_.store(enabled);
    std::lock_guard<std::mutex> lock(hwnd_mutex_);
    if (hwnd_) {
        PostMessageW(hwnd_, kMsgSetEnabled, enabled ? 1 : 0, 0);
    }
}

void ClipboardSync::ApplyRemoteText(const std::string& utf8_text) {
    if (!enabled_.load() || utf8_text.empty() || utf8_text.size() > nn::proto::kMaxClipboardTextBytes) {
        return;
    }
    {
        std::lock_guard<std::mutex> lock(pending_mutex_);
        pending_remote_text_ = utf8_text;
    }
    std::lock_guard<std::mutex> lock(hwnd_mutex_);
    if (hwnd_) {
        PostMessageW(hwnd_, kMsgApplyRemoteText, 0, 0);
    }
}

void ClipboardSync::ThreadMain(HINSTANCE hinst, HANDLE ready_event, bool* out_ok) {
    // Pin this dedicated window thread permanently to winsta0\default so
    // AddClipboardFormatListener stays intact across Lock Screen / UAC switches.
    HDESK default_desk = OpenDesktopW(
        L"Default",
        0,
        FALSE,
        DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS | DESKTOP_CREATEWINDOW | DESKTOP_HOOKCONTROL);
    if (default_desk) {
        SetThreadDesktop(default_desk);
        CloseDesktop(default_desk);
    }

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = &ClipboardSync::WndProc;
    wc.hInstance = hinst;
    wc.lpszClassName = kClipboardWndClassName;
    if (RegisterClassExW(&wc) == 0 && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        std::cerr << "[Clipboard] RegisterClassExW failed: " << GetLastError() << "\n";
        *out_ok = false;
        SetEvent(ready_event);
        return;
    }

    HWND wnd = CreateWindowExW(0,
                               kClipboardWndClassName,
                               L"",
                               0,
                               0,
                               0,
                               0,
                               0,
                               HWND_MESSAGE,
                               nullptr,
                               hinst,
                               this);
    if (!wnd) {
        std::cerr << "[Clipboard] CreateWindowExW failed: " << GetLastError() << "\n";
        *out_ok = false;
        SetEvent(ready_event);
        return;
    }

    const bool listening = (AddClipboardFormatListener(wnd) != FALSE);
    if (!listening) {
        std::cerr << "[Clipboard] AddClipboardFormatListener failed: " << GetLastError() << "\n";
    }

    {
        std::lock_guard<std::mutex> lock(hwnd_mutex_);
        hwnd_ = wnd;
    }
    baseline_seq_ = GetClipboardSequenceNumber();
    last_self_written_seq_ = 0;
    has_remote_echo_guard_ = false;
    remote_echo_hash_ = 0;
    remote_echo_len_ = 0;
    remote_echo_expires_ms_ = 0;

    *out_ok = listening;
    SetEvent(ready_event);

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (listening) {
        RemoveClipboardFormatListener(wnd);
    }
    {
        std::lock_guard<std::mutex> lock(hwnd_mutex_);
        if (hwnd_ == wnd) {
            hwnd_ = nullptr;
        }
    }
    DestroyWindow(wnd);
    UnregisterClassW(kClipboardWndClassName, hinst);
}

LRESULT CALLBACK ClipboardSync::WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_NCCREATE) {
        const auto* cs = reinterpret_cast<const CREATESTRUCTW*>(lp);
        if (cs && cs->lpCreateParams) {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }

    auto* self = reinterpret_cast<ClipboardSync*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (self) {
        return self->HandleMessage(hwnd, msg, wp, lp);
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

LRESULT ClipboardSync::HandleMessage(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CLIPBOARDUPDATE:
            HandleLocalClipboardUpdate();
            return 0;
        case kMsgApplyRemoteText:
            HandleApplyRemoteText();
            return 0;
        case kMsgSetEnabled:
            HandleSetEnabled(wp != 0);
            return 0;
        case kMsgQuit:
            PostQuitMessage(0);
            return 0;
        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

void ClipboardSync::HandleSetEnabled(bool enabled) {
    if (enabled) {
        baseline_seq_ = GetClipboardSequenceNumber();
        last_self_written_seq_ = 0;
        has_remote_echo_guard_ = false;
        remote_echo_hash_ = 0;
        remote_echo_len_ = 0;
        remote_echo_expires_ms_ = 0;
    } else {
        has_remote_echo_guard_ = false;
        remote_echo_hash_ = 0;
        remote_echo_len_ = 0;
        remote_echo_expires_ms_ = 0;
        last_self_written_seq_ = 0;
        std::lock_guard<std::mutex> lock(pending_mutex_);
        pending_remote_text_.clear();
    }
}

void ClipboardSync::HandleApplyRemoteText() {
    std::string raw;
    {
        std::lock_guard<std::mutex> lock(pending_mutex_);
        raw.swap(pending_remote_text_);
    }
    if (!enabled_.load() || !running_.load() || raw.empty() || !IsInputDesktopDefault()) {
        return;
    }

    const std::string lf = NormalizeToLf(raw);
    if (lf.empty() || lf.size() > nn::proto::kMaxClipboardTextBytes) {
        return;
    }
    const std::string crlf = NormalizeToCrLf(lf);

    std::wstring wide;
    if (!Utf8ToWide(crlf, wide)) {
        return;
    }

    const size_t alloc_bytes = (wide.size() + 1) * sizeof(wchar_t);
    HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, alloc_bytes);
    if (!hMem) {
        return;
    }
    void* dst = GlobalLock(hMem);
    if (!dst) {
        GlobalFree(hMem);
        return;
    }
    std::memcpy(dst, wide.c_str(), alloc_bytes);
    GlobalUnlock(hMem);

    HWND owner = nullptr;
    {
        std::lock_guard<std::mutex> lock(hwnd_mutex_);
        owner = hwnd_;
    }
    if (!OpenClipboardWithRetry(owner)) {
        GlobalFree(hMem);
        return;
    }

    EmptyClipboard();
    if (!SetClipboardData(CF_UNICODETEXT, hMem)) {
        GlobalFree(hMem);
        CloseClipboard();
        return;
    }

    // Exclude remote text from Win+V clipboard history, cloud clipboard upload, and monitor processing.
    static const UINT fmt_exclude = RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing");
    static const UINT fmt_history = RegisterClipboardFormatW(L"CanIncludeInClipboardHistory");
    static const UINT fmt_cloud = RegisterClipboardFormatW(L"CanUploadToCloudClipboard");
    SetClipboardDwordFormat(fmt_exclude, 0);
    SetClipboardDwordFormat(fmt_history, 0);
    SetClipboardDwordFormat(fmt_cloud, 0);

    remote_echo_hash_ = Fnv1a64(lf);
    remote_echo_len_ = lf.size();
    remote_echo_expires_ms_ = GetTickCount64() + 1000ULL;
    has_remote_echo_guard_ = true;
    CloseClipboard();

    // Update self-written sequence immediately after CloseClipboard() so the
    // queued WM_CLIPBOARDUPDATE generated by our own SetClipboardData is skipped.
    last_self_written_seq_ = GetClipboardSequenceNumber();
}

void ClipboardSync::HandleLocalClipboardUpdate() {
    if (!enabled_.load() || !running_.load() || !IsInputDesktopDefault()) {
        return;
    }

    const DWORD seq = GetClipboardSequenceNumber();
    if (seq == last_self_written_seq_ || seq == baseline_seq_) {
        return;
    }

    // Ignore Explorer file copies or non-text payloads, and reset any one-shot remote echo guard.
    if (IsClipboardFormatAvailable(CF_HDROP) || !IsClipboardFormatAvailable(CF_UNICODETEXT)) {
        has_remote_echo_guard_ = false;
        remote_echo_expires_ms_ = 0;
        return;
    }

    HWND owner = nullptr;
    {
        std::lock_guard<std::mutex> lock(hwnd_mutex_);
        owner = hwnd_;
    }
    if (!OpenClipboardWithRetry(owner)) {
        return;
    }

    std::wstring wide;
    HANDLE hData = GetClipboardData(CF_UNICODETEXT);
    if (hData) {
        const SIZE_T byte_size = GlobalSize(hData);
        const size_t max_chars = byte_size / sizeof(wchar_t);
        const auto* ptr = static_cast<const wchar_t*>(GlobalLock(hData));
        if (ptr) {
            if (max_chars > 0) {
                const size_t len = wcsnlen(ptr, max_chars);
                wide.assign(ptr, len);
            }
            GlobalUnlock(hData);
        }
    }
    CloseClipboard();

    if (wide.empty()) {
        has_remote_echo_guard_ = false;
        remote_echo_expires_ms_ = 0;
        return;
    }

    std::string utf8;
    if (!WideToUtf8(wide, utf8)) {
        return;
    }
    const std::string lf = NormalizeToLf(utf8);
    if (lf.empty() || lf.size() > nn::proto::kMaxClipboardTextBytes) {
        has_remote_echo_guard_ = false;
        remote_echo_expires_ms_ = 0;
        return;
    }

    const uint64_t hash = Fnv1a64(lf);
    if (has_remote_echo_guard_) {
        const ULONGLONG now_ms = GetTickCount64();
        const bool is_recent_echo =
            (now_ms <= remote_echo_expires_ms_) && (hash == remote_echo_hash_) && (lf.size() == remote_echo_len_);
        has_remote_echo_guard_ = false;
        remote_echo_expires_ms_ = 0;
        if (is_recent_echo) {
            return;
        }
    }

    if (on_local_text_) {
        on_local_text_(lf);
    }
}

} // namespace nn::win
