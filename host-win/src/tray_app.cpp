#include "tray_app.hpp"
#include "audio_router.hpp"
#include "host_ipc.hpp"
#include "nnstream_version.h"
#include "service_host.hpp"

#include <windows.h>
#include <shellapi.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <iterator>
#include <string>
#include <vector>

namespace nn::win {

namespace {

constexpr UINT kTrayCallbackMsg = WM_APP + 101;
constexpr UINT kTrayRevealMsg = WM_APP + 102;
constexpr UINT kTrayIconId = 1;
constexpr UINT_PTR kStatusTimerId = 1;

constexpr UINT kCmdToggleAutoStart = 1001;
constexpr UINT kCmdCopyIp = 1002;
constexpr UINT kCmdRestartOrStart = 1003;
constexpr UINT kCmdOpenLog = 1004;
constexpr UINT kCmdStopAndExit = 1005;
constexpr UINT kCmdExitTrayOnly = 1006;
constexpr UINT kCmdRestoreDisplay = 1007;
constexpr UINT kCmdRestoreAudio = 1008;
constexpr UINT kCmdEnableSteamAudio = 1009;
constexpr UINT kCmdLangAuto = 1010;
constexpr UINT kCmdLangEnglish = 1011;
constexpr UINT kCmdLangChinese = 1012;

constexpr wchar_t kTrayWindowClassName[] = L"nnStreamTrayHiddenWindow";
constexpr wchar_t kTrayRegSubKey[] = L"Software\\nnStream";
constexpr wchar_t kTrayRegLangValue[] = L"Language";

enum class TrayVisualState {
    Stopped,
    Idle,
    Streaming,
};

enum class UiLangMode {
    Auto = 0,
    English = 1,
    Chinese = 2,
};

UiLangMode LoadUiLangMode() {
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kTrayRegSubKey, 0, KEY_READ, &key) != ERROR_SUCCESS) {
        return UiLangMode::Auto;
    }
    wchar_t buf[32]{};
    DWORD bytes = sizeof(buf);
    DWORD type = 0;
    UiLangMode mode = UiLangMode::Auto;
    if (RegQueryValueExW(key, kTrayRegLangValue, nullptr, &type, reinterpret_cast<LPBYTE>(buf), &bytes) ==
            ERROR_SUCCESS &&
        type == REG_SZ) {
        if (_wcsicmp(buf, L"en") == 0) {
            mode = UiLangMode::English;
        } else if (_wcsicmp(buf, L"zh") == 0) {
            mode = UiLangMode::Chinese;
        }
    }
    RegCloseKey(key);
    return mode;
}

void SaveUiLangMode(UiLangMode mode) {
    HKEY key = nullptr;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, kTrayRegSubKey, 0, nullptr, 0, KEY_WRITE, nullptr, &key, nullptr) !=
        ERROR_SUCCESS) {
        return;
    }
    const wchar_t* val = (mode == UiLangMode::English) ? L"en" : (mode == UiLangMode::Chinese ? L"zh" : L"auto");
    const DWORD bytes = static_cast<DWORD>((std::wcslen(val) + 1) * sizeof(wchar_t));
    RegSetValueExW(key, kTrayRegLangValue, 0, REG_SZ, reinterpret_cast<const BYTE*>(val), bytes);
    RegCloseKey(key);
}

bool ResolveIsChinese(UiLangMode mode) {
    if (mode == UiLangMode::Chinese) return true;
    if (mode == UiLangMode::English) return false;
    return PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_CHINESE;
}

std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, nullptr, 0);
    if (len <= 1) return {};
    std::wstring out(static_cast<size_t>(len - 1), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, out.data(), len);
    return out;
}

void CopyTextToClipboard(HWND hwnd, const std::wstring& text) {
    if (!OpenClipboard(hwnd)) return;
    EmptyClipboard();
    const size_t bytes = (text.size() + 1) * sizeof(wchar_t);
    HGLOBAL mem = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (mem) {
        void* dst = GlobalLock(mem);
        if (dst) {
            std::memcpy(dst, text.c_str(), bytes);
            GlobalUnlock(mem);
            SetClipboardData(CF_UNICODETEXT, mem);
        } else {
            GlobalFree(mem);
        }
    }
    CloseClipboard();
}

bool RunElevatedSelf(const wchar_t* args) {
    const std::wstring exe = GetExecutablePath();
    SHELLEXECUTEINFOW sei{};
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = L"runas";
    sei.lpFile = exe.c_str();
    sei.lpParameters = args;
    sei.nShow = SW_HIDE;
    if (!ShellExecuteExW(&sei)) {
        return false;
    }
    if (sei.hProcess) {
        WaitForSingleObject(sei.hProcess, 8000);
        CloseHandle(sei.hProcess);
    }
    return true;
}

bool RunElevatedPowerShellScript(const std::wstring& script_path, const std::wstring& extra_args) {
    std::wstring params = L"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script_path + L"\" " + extra_args;
    SHELLEXECUTEINFOW sei{};
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = L"runas";
    sei.lpFile = L"powershell.exe";
    sei.lpParameters = params.c_str();
    sei.nShow = SW_HIDE;
    if (!ShellExecuteExW(&sei)) {
        return false;
    }
    if (sei.hProcess) {
        WaitForSingleObject(sei.hProcess, 15000);
        CloseHandle(sei.hProcess);
    }
    return true;
}

// Builds a crisp 32x32 ARGB tray icon from embedded nnstream.ico (resource ID 1) with a live status dot overlay.
HICON CreateStatusTrayIcon(TrayVisualState state) {
    constexpr int W = 32;
    constexpr int H = 32;

    BITMAPV5HEADER bi{};
    bi.bV5Size = sizeof(bi);
    bi.bV5Width = W;
    bi.bV5Height = -H; // top-down
    bi.bV5Planes = 1;
    bi.bV5BitCount = 32;
    bi.bV5Compression = BI_BITFIELDS;
    bi.bV5RedMask = 0x00FF0000;
    bi.bV5GreenMask = 0x0000FF00;
    bi.bV5BlueMask = 0x000000FF;
    bi.bV5AlphaMask = 0xFF000000;

    void* bits = nullptr;
    HDC hdc = GetDC(nullptr);
    HBITMAP color_bmp = CreateDIBSection(hdc, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!color_bmp || !bits) {
        ReleaseDC(nullptr, hdc);
        if (color_bmp) DeleteObject(color_bmp);
        return LoadIconW(nullptr, IDI_APPLICATION);
    }

    auto* px = static_cast<uint32_t*>(bits);
    std::memset(px, 0, W * H * sizeof(uint32_t));

    // Try loading embedded official app icon (resource ID 1 from app.rc) at 32x32.
    bool loaded_base = false;
    if (HICON base_icon = static_cast<HICON>(
            LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(1), IMAGE_ICON, W, H, LR_DEFAULTCOLOR))) {
        ICONINFO base_ii{};
        if (GetIconInfo(base_icon, &base_ii)) {
            if (base_ii.hbmColor) {
                BITMAP bm{};
                if (GetObjectW(base_ii.hbmColor, sizeof(bm), &bm) && bm.bmWidth == W && bm.bmHeight == H) {
                    BITMAPINFOHEADER src_bi{};
                    src_bi.biSize = sizeof(src_bi);
                    src_bi.biWidth = W;
                    src_bi.biHeight = -H; // top-down
                    src_bi.biPlanes = 1;
                    src_bi.biBitCount = 32;
                    src_bi.biCompression = BI_RGB;
                    if (GetDIBits(hdc, base_ii.hbmColor, 0, H, px,
                                  reinterpret_cast<BITMAPINFO*>(&src_bi), DIB_RGB_COLORS) == H) {
                        loaded_base = true;
                    }
                }
            }
            if (base_ii.hbmColor) DeleteObject(base_ii.hbmColor);
            if (base_ii.hbmMask) DeleteObject(base_ii.hbmMask);
        }
        DestroyIcon(base_icon);
    }
    ReleaseDC(nullptr, hdc);

    auto make_bgra = [](uint8_t r, uint8_t g, uint8_t b, uint8_t a) -> uint32_t {
        return (static_cast<uint32_t>(a) << 24) |
               (static_cast<uint32_t>(r) << 16) |
               (static_cast<uint32_t>(g) << 8) |
               static_cast<uint32_t>(b);
    };

    auto blend = [&](int x, int y, uint8_t r, uint8_t g, uint8_t b, float alpha) {
        if (x < 0 || x >= W || y < 0 || y >= H || alpha <= 0.0f) return;
        alpha = std::clamp(alpha, 0.0f, 1.0f);
        uint32_t dst = px[y * W + x];
        float da = ((dst >> 24) & 0xFF) / 255.0f;
        float dr = ((dst >> 16) & 0xFF) / 255.0f;
        float dg = ((dst >> 8) & 0xFF) / 255.0f;
        float db = (dst & 0xFF) / 255.0f;

        float out_a = alpha + da * (1.0f - alpha);
        if (out_a <= 1e-5f) return;
        float out_r = ((r / 255.0f) * alpha + dr * da * (1.0f - alpha)) / out_a;
        float out_g = ((g / 255.0f) * alpha + dg * da * (1.0f - alpha)) / out_a;
        float out_b = ((b / 255.0f) * alpha + db * da * (1.0f - alpha)) / out_a;
        px[y * W + x] = make_bgra(static_cast<uint8_t>(std::round(out_r * 255.0f)),
                                  static_cast<uint8_t>(std::round(out_g * 255.0f)),
                                  static_cast<uint8_t>(std::round(out_b * 255.0f)),
                                  static_cast<uint8_t>(std::round(out_a * 255.0f)));
    };

    // Status dot color per state
    uint8_t dot_r = 34, dot_g = 197, dot_b = 94; // emerald green (Idle)
    if (state == TrayVisualState::Streaming) {
        dot_r = 56; dot_g = 189; dot_b = 248; // electric sky blue (Streaming)
    } else if (state == TrayVisualState::Stopped) {
        dot_r = 156; dot_g = 163; dot_b = 175; // muted grey (Stopped)
    }

    if (loaded_base) {
        // Slightly desaturate & dim when host service is stopped so state is immediately recognizable.
        if (state == TrayVisualState::Stopped) {
            for (int i = 0; i < W * H; ++i) {
                uint32_t c = px[i];
                uint8_t a = static_cast<uint8_t>((c >> 24) & 0xFF);
                if (a == 0) continue;
                uint8_t r = static_cast<uint8_t>((c >> 16) & 0xFF);
                uint8_t g = static_cast<uint8_t>((c >> 8) & 0xFF);
                uint8_t b = static_cast<uint8_t>(c & 0xFF);
                float lum = 0.299f * r + 0.587f * g + 0.114f * b;
                auto mix = [&](uint8_t v) -> uint8_t {
                    return static_cast<uint8_t>(std::clamp(std::round((v * 0.25f + lum * 0.75f) * 0.78f), 0.0f, 255.0f));
                };
                px[i] = make_bgra(mix(r), mix(g), mix(b), a);
            }
        }
    } else {
        // Fallback SDF badge if embedded icon resource is unavailable.
        uint8_t bg_r = 24, bg_g = 30, bg_b = 42;
        uint8_t fg_r = 226, fg_g = 236, fg_b = 248;
        if (state == TrayVisualState::Streaming) {
            bg_r = 16; bg_g = 38; bg_b = 76;
            fg_r = 186; fg_g = 230; fg_b = 253;
        } else if (state == TrayVisualState::Stopped) {
            bg_r = 46; bg_g = 50; bg_b = 58;
            fg_r = 168; fg_g = 176; fg_b = 188;
        }
        const float cx = 15.5f, cy = 15.5f, half = 13.5f, rad = 6.0f;
        for (int y = 0; y < H; ++y) {
            for (int x = 0; x < W; ++x) {
                float dx = std::max(0.0f, std::fabs(x - cx) - (half - rad));
                float dy = std::max(0.0f, std::fabs(y - cy) - (half - rad));
                float dist = std::sqrt(dx * dx + dy * dy) - rad;
                float cov = std::clamp(0.5f - dist, 0.0f, 1.0f);
                if (cov > 0.0f) {
                    blend(x, y, bg_r, bg_g, bg_b, cov);
                    if (dist > -1.3f && dist < 0.2f) {
                        blend(x, y, 255, 255, 255, cov * 0.16f);
                    }
                }
            }
        }
        for (int y = 8; y <= 19; ++y) {
            for (int x = 7; x <= 24; ++x) {
                const bool border = (x == 7 || x == 8 || x == 23 || x == 24 || y == 8 || y == 9 || y == 18 || y == 19);
                if (border) {
                    blend(x, y, fg_r, fg_g, fg_b, 0.96f);
                } else if (state == TrayVisualState::Streaming) {
                    blend(x, y, 56, 189, 248, 0.28f);
                }
            }
        }
        for (int y = 20; y <= 22; ++y) {
            for (int x = 14; x <= 17; ++x) {
                blend(x, y, fg_r, fg_g, fg_b, 0.92f);
            }
        }
        for (int x = 11; x <= 20; ++x) {
            blend(x, 23, fg_r, fg_g, fg_b, 0.95f);
            blend(x, 24, fg_r, fg_g, fg_b, 0.85f);
        }
    }

    // Status dot in bottom-right corner (center 25.0, 25.0)
    for (int y = 18; y < H; ++y) {
        for (int x = 18; x < W; ++x) {
            float d = std::hypot(x - 25.0f, y - 25.0f);
            float ring_cov = std::clamp(5.6f - d, 0.0f, 1.0f);
            if (ring_cov > 0.0f) {
                blend(x, y, 10, 14, 22, ring_cov);
            }
            float dot_cov = std::clamp(4.0f - d, 0.0f, 1.0f);
            if (dot_cov > 0.0f) {
                blend(x, y, dot_r, dot_g, dot_b, dot_cov);
            }
        }
    }

    HBITMAP mask_bmp = CreateBitmap(W, H, 1, 1, nullptr);
    ICONINFO ii{};
    ii.fIcon = TRUE;
    ii.hbmColor = color_bmp;
    ii.hbmMask = mask_bmp;
    HICON icon = CreateIconIndirect(&ii);

    DeleteObject(color_bmp);
    DeleteObject(mask_bmp);
    return icon;
}

class TrayController {
public:
    ~TrayController() { Cleanup(); }

    int Run() {
        mutex_ = CreateMutexW(nullptr, FALSE, kTrayMutexName);
        if (mutex_ && GetLastError() == ERROR_ALREADY_EXISTS) {
            // If user opened nnStream from Start Menu while tray is already running,
            // notify the running tray to show a helpful status toast.
            if (HWND existing = FindWindowW(kTrayWindowClassName, nullptr)) {
                PostMessageW(existing, kTrayRevealMsg, 0, 0);
            }
            CloseHandle(mutex_);
            mutex_ = nullptr;
            return 0;
        }

        // Wait briefly for Explorer taskbar when started early during Windows logon.
        for (int i = 0; i < 60 && !FindWindowW(L"Shell_TrayWnd", nullptr); ++i) {
            Sleep(500);
        }

        icon_stopped_ = CreateStatusTrayIcon(TrayVisualState::Stopped);
        icon_idle_ = CreateStatusTrayIcon(TrayVisualState::Idle);
        icon_streaming_ = CreateStatusTrayIcon(TrayVisualState::Streaming);

        taskbar_created_msg_ = RegisterWindowMessageW(L"TaskbarCreated");

        WNDCLASSEXW wc{};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = &TrayController::StaticWndProc;
        wc.hInstance = GetModuleHandleW(nullptr);
        wc.lpszClassName = kTrayWindowClassName;
        RegisterClassExW(&wc);

        hwnd_ = CreateWindowExW(0,
                                wc.lpszClassName,
                                L"nnStream Tray",
                                WS_OVERLAPPED,
                                0,
                                0,
                                0,
                                0,
                                nullptr,
                                nullptr,
                                wc.hInstance,
                                this);
        if (!hwnd_) {
            return 1;
        }

        lang_mode_ = LoadUiLangMode();
        cached_local_ip_ = QueryLocalIpv4();
        AddTrayIcon();
        RefreshState();
        SetTimer(hwnd_, kStatusTimerId, 1500, nullptr);

        MSG msg{};
        while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }

        Cleanup();
        return 0;
    }

private:
    static LRESULT CALLBACK StaticWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        TrayController* self = nullptr;
        if (msg == WM_NCCREATE) {
            auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
            self = static_cast<TrayController*>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        } else {
            self = reinterpret_cast<TrayController*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        }
        return self ? self->WndProc(hwnd, msg, wp, lp) : DefWindowProcW(hwnd, msg, wp, lp);
    }

    LRESULT WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        if (msg == taskbar_created_msg_ && taskbar_created_msg_ != 0) {
            AddTrayIcon();
            RefreshState();
            return 0;
        }

        switch (msg) {
            case WM_TIMER:
                if (wp == kStatusTimerId) {
                    RefreshState();
                }
                return 0;

            case kTrayCallbackMsg: {
                const UINT ev = LOWORD(lp);
                if (ev == WM_RBUTTONUP || ev == WM_LBUTTONUP || ev == WM_CONTEXTMENU) {
                    ShowContextMenu();
                }
                return 0;
            }

            case kTrayRevealMsg:
                ShowRunningBalloon();
                return 0;

            case WM_COMMAND:
                HandleCommand(LOWORD(wp));
                return 0;

            case WM_DESTROY:
                RemoveTrayIcon();
                PostQuitMessage(0);
                return 0;

            default:
                return DefWindowProcW(hwnd, msg, wp, lp);
        }
    }

    const wchar_t* Tr(const wchar_t* zh, const wchar_t* en) const {
        return ResolveIsChinese(lang_mode_) ? zh : en;
    }

    void AddTrayIcon() {
        nid_ = {};
        nid_.cbSize = sizeof(nid_);
        nid_.hWnd = hwnd_;
        nid_.uID = kTrayIconId;
        nid_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        nid_.uCallbackMessage = kTrayCallbackMsg;
        nid_.hIcon = icon_idle_;
        wcsncpy_s(nid_.szTip,
                  Tr(L"nnStream v" NN_APP_VERSION_WSTR L" · 串流服务端",
                     L"nnStream v" NN_APP_VERSION_WSTR L" · Streaming Host"),
                  _TRUNCATE);
        Shell_NotifyIconW(NIM_ADD, &nid_);
        nid_.uVersion = NOTIFYICON_VERSION_4;
        Shell_NotifyIconW(NIM_SETVERSION, &nid_);
        tray_added_ = true;
    }

    void RemoveTrayIcon() {
        if (tray_added_) {
            Shell_NotifyIconW(NIM_DELETE, &nid_);
            tray_added_ = false;
        }
    }

    void ShowRunningBalloon() {
        RefreshState();
        if (!tray_added_) return;
        NOTIFYICONDATAW b = nid_;
        b.uFlags = NIF_INFO;
        b.dwInfoFlags = NIIF_INFO;
        wcsncpy_s(b.szInfoTitle,
                  Tr(L"nnStream 正在后台运行", L"nnStream is running in the background"),
                  _TRUNCATE);
        std::wstring msg =
            ResolveIsChinese(lang_mode_)
                ? (L"本机 IP: " + Utf8ToWide(cached_local_ip_) +
                   L" (端口 48990)\n可在右下角系统托盘（或 ^ 折叠区）点击图标管理。")
                : (L"Local IP: " + Utf8ToWide(cached_local_ip_) +
                   L" (Port 48990)\nClick the nnStream icon in the system tray to manage.");
        wcsncpy_s(b.szInfo, msg.c_str(), _TRUNCATE);
        Shell_NotifyIconW(NIM_MODIFY, &b);
    }

    void RefreshState() {
        has_worker_snap_ = ReadHostStatusSnapshot(snap_);
        service_running_ = IsWindowsServiceRunning() || has_worker_snap_;

        if (has_worker_snap_ && snap_.local_ip[0] != '\0') {
            cached_local_ip_ = snap_.local_ip;
        } else if (cached_local_ip_.empty() || cached_local_ip_ == "127.0.0.1") {
            cached_local_ip_ = QueryLocalIpv4();
        }

        TrayVisualState visual = TrayVisualState::Stopped;
        std::wstring tip;
        if (has_worker_snap_ && snap_.streaming) {
            visual = TrayVisualState::Streaming;
            wchar_t buf[128]{};
            std::swprintf(buf,
                          std::size(buf),
                          Tr(L"nnStream v" NN_APP_VERSION_WSTR L" · 串流中 %ux%u@%uHz%ls",
                             L"nnStream v" NN_APP_VERSION_WSTR L" · Streaming %ux%u@%uHz%ls"),
                          snap_.width,
                          snap_.height,
                          snap_.fps,
                          snap_.hdr_active ? L" HDR" : L"");
            tip = buf;
        } else if (service_running_) {
            visual = TrayVisualState::Idle;
            tip = std::wstring(Tr(L"nnStream v" NN_APP_VERSION_WSTR L" · 等待连接 (",
                                  L"nnStream v" NN_APP_VERSION_WSTR L" · Ready (")) +
                  Utf8ToWide(cached_local_ip_) + L":48990)";
        } else {
            visual = TrayVisualState::Stopped;
            tip = Tr(L"nnStream v" NN_APP_VERSION_WSTR L" · 服务已停止",
                     L"nnStream v" NN_APP_VERSION_WSTR L" · Service Stopped");
        }

        if (tray_added_) {
            nid_.uFlags = NIF_ICON | NIF_TIP;
            nid_.hIcon = (visual == TrayVisualState::Streaming)
                             ? icon_streaming_
                             : (visual == TrayVisualState::Idle ? icon_idle_ : icon_stopped_);
            wcsncpy_s(nid_.szTip, tip.c_str(), _TRUNCATE);
            Shell_NotifyIconW(NIM_MODIFY, &nid_);
        }
    }

    bool QueryAutoStartState() {
        std::string reply;
        if (SendServicePipeCommand("GET_AUTOSTART", reply, 800)) {
            return reply == "1";
        }
        bool enabled = false;
        if (QueryWindowsServiceAutoStart(enabled)) {
            return enabled;
        }
        return false;
    }

    void ShowContextMenu() {
        RefreshState();
        const bool auto_start = QueryAutoStartState();
        const bool zh = ResolveIsChinese(lang_mode_);

        HMENU menu = CreatePopupMenu();
        if (!menu) return;

        // Status header lines (minimal, clean)
        AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, L"nnStream v" NN_APP_VERSION_WSTR);
        std::wstring status_line;
        if (has_worker_snap_ && snap_.streaming) {
            wchar_t buf[128]{};
            std::swprintf(buf,
                          std::size(buf),
                          zh ? L"● 串流中 · %ux%u@%uHz%ls" : L"● Streaming · %ux%u@%uHz%ls",
                          snap_.width,
                          snap_.height,
                          snap_.fps,
                          snap_.hdr_active ? L" HDR" : L"");
            status_line = buf;
        } else if (service_running_) {
            if (has_worker_snap_ && snap_.vdd_warm_standby) {
                status_line = std::wstring(zh ? L"● 待机（虚拟显示器待命） · " : L"● Standby (Virtual Display) · ") +
                              Utf8ToWide(cached_local_ip_);
            } else {
                status_line = std::wstring(zh ? L"● 运行中 · " : L"● Ready · ") + Utf8ToWide(cached_local_ip_);
            }
        } else {
            status_line = zh ? L"○ 服务已停止" : L"○ Service Stopped";
        }
        AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, status_line.c_str());

        std::wstring sub_line;
        if (has_worker_snap_ && snap_.client_connected && snap_.client_ip[0] != '\0') {
            sub_line = std::wstring(zh ? L"客户端 " : L"Client ") + Utf8ToWide(snap_.client_ip) +
                       (zh ? L" · 端口 48990/48991" : L" · Ports 48990/48991");
        } else if (has_worker_snap_) {
            wchar_t buf[128]{};
            std::swprintf(buf,
                          std::size(buf),
                          zh ? L"端口 %u/%u · 虚拟屏 %ls · 声卡 %ls · 手柄 %ls"
                             : L"Ports %u/%u · VDD %ls · Audio %ls · Gamepad %ls",
                          snap_.control_port,
                          snap_.media_port,
                          snap_.has_vdd ? L"✓" : L"×",
                          snap_.has_virtual_audio ? L"✓" : L"×",
                          snap_.has_vigem ? L"✓" : L"×");
            sub_line = buf;
        } else {
            sub_line = zh ? L"端口 TCP 48990 / UDP 48991" : L"Ports TCP 48990 / UDP 48991";
        }
        AppendMenuW(menu, MF_STRING | MF_DISABLED | MF_GRAYED, 0, sub_line.c_str());

        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);

        // Minimal core actions
        AppendMenuW(menu,
                    MF_STRING | (auto_start ? MF_CHECKED : MF_UNCHECKED),
                    kCmdToggleAutoStart,
                    zh ? L"开机自动启动" : L"Start at Boot");

        std::wstring copy_label =
            std::wstring(zh ? L"复制本机 IP (" : L"Copy Local IP (") + Utf8ToWide(cached_local_ip_) + L")";
        AppendMenuW(menu, MF_STRING, kCmdCopyIp, copy_label.c_str());

        AppendMenuW(menu,
                    MF_STRING,
                    kCmdRestartOrStart,
                    service_running_ ? (zh ? L"重启串流服务" : L"Restart Host Service")
                                     : (zh ? L"启动串流服务" : L"Start Host Service"));

        if (has_worker_snap_ && !snap_.streaming && snap_.vdd_warm_standby) {
            AppendMenuW(menu,
                        MF_STRING,
                        kCmdRestoreDisplay,
                        zh ? L"恢复原显示器" : L"Restore Original Display");
        }

        if ((has_worker_snap_ && snap_.audio_routed) || AudioRouter::HasPersistedRestoreState()) {
            AppendMenuW(menu,
                        MF_STRING,
                        kCmdRestoreAudio,
                        zh ? L"恢复默认音频设备" : L"Restore Default Audio Device");
        }

        if (has_worker_snap_ && !snap_.has_virtual_audio && !AudioRouter::FindLocalSteamAudioInf().empty()) {
            AppendMenuW(menu,
                        MF_STRING,
                        kCmdEnableSteamAudio,
                        zh ? L"启用本机 Steam 虚拟声卡" : L"Enable Local Steam Virtual Audio");
        }

        AppendMenuW(menu, MF_STRING, kCmdOpenLog, zh ? L"打开运行日志" : L"Open Log File");

        // Language submenu
        HMENU lang_menu = CreatePopupMenu();
        if (lang_menu) {
            AppendMenuW(lang_menu,
                        MF_STRING | (lang_mode_ == UiLangMode::Auto ? MF_CHECKED : MF_UNCHECKED),
                        kCmdLangAuto,
                        zh ? L"跟随系统 (Auto)" : L"Auto (System)");
            AppendMenuW(lang_menu,
                        MF_STRING | (lang_mode_ == UiLangMode::English ? MF_CHECKED : MF_UNCHECKED),
                        kCmdLangEnglish,
                        L"English");
            AppendMenuW(lang_menu,
                        MF_STRING | (lang_mode_ == UiLangMode::Chinese ? MF_CHECKED : MF_UNCHECKED),
                        kCmdLangChinese,
                        L"简体中文");
            AppendMenuW(menu,
                        MF_POPUP,
                        reinterpret_cast<UINT_PTR>(lang_menu),
                        zh ? L"语言 / Language" : L"Language / 语言");
        }

        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);

        if (service_running_) {
            AppendMenuW(menu, MF_STRING, kCmdStopAndExit, zh ? L"停止服务并退出" : L"Stop Service & Exit");
        } else {
            AppendMenuW(menu, MF_STRING, kCmdExitTrayOnly, zh ? L"退出托盘" : L"Exit Tray");
        }

        POINT pt{};
        GetCursorPos(&pt);
        SetForegroundWindow(hwnd_);
        TrackPopupMenuEx(menu, TPM_RIGHTALIGN | TPM_BOTTOMALIGN | TPM_LEFTBUTTON, pt.x, pt.y, hwnd_, nullptr);
        PostMessageW(hwnd_, WM_NULL, 0, 0);
        DestroyMenu(menu);
    }

    void HandleCommand(UINT cmd) {
        switch (cmd) {
            case kCmdToggleAutoStart: {
                const bool next = !QueryAutoStartState();
                std::string reply;
                if (!SendServicePipeCommand(next ? "SET_AUTOSTART 1" : "SET_AUTOSTART 0", reply, 1500) ||
                    reply != "OK") {
                    // Fallback when service is stopped: elevate once to update SCM start type.
                    std::string err;
                    if (!SetWindowsServiceAutoStart(next, err)) {
                        RunElevatedSelf(next ? L"--set-autostart 1" : L"--set-autostart 0");
                    }
                }
                RefreshState();
                break;
            }

            case kCmdCopyIp:
                CopyTextToClipboard(hwnd_, Utf8ToWide(cached_local_ip_));
                break;

            case kCmdRestartOrStart: {
                if (service_running_) {
                    std::string reply;
                    if (!SendServicePipeCommand("RESTART_WORKER", reply, 2000) || reply != "OK") {
                        RunElevatedSelf(L"--start-service");
                    }
                } else {
                    std::string err;
                    if (!StartWindowsService(err)) {
                        RunElevatedSelf(L"--start-service");
                    }
                }
                Sleep(400);
                RefreshState();
                break;
            }

            case kCmdOpenLog: {
                const std::wstring log_path = GetLogFilePath(L"host.log");
                ShellExecuteW(nullptr, L"open", L"notepad.exe", log_path.c_str(), nullptr, SW_SHOWNORMAL);
                break;
            }

            case kCmdRestoreDisplay: {
                std::string reply;
                SendServicePipeCommand("RESTORE_DISPLAY", reply, 2000);
                Sleep(300);
                RefreshState();
                break;
            }

            case kCmdRestoreAudio: {
                std::string reply;
                if (!SendServicePipeCommand("RESTORE_AUDIO", reply, 2000) || reply != "OK") {
                    AudioRouter fallback_router;
                    fallback_router.RecoverFromCrashState();
                }
                Sleep(300);
                RefreshState();
                break;
            }

            case kCmdEnableSteamAudio: {
                const std::wstring install_dir = GetExecutableDir();
                const std::wstring script_path = install_dir + L"\\scripts\\manage-drivers.ps1";
                const DWORD attrs = GetFileAttributesW(script_path.c_str());
                if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                    const std::wstring args = L"-Action EnableLocalSteamAudio -InstallDir \"" + install_dir + L"\"";
                    RunElevatedPowerShellScript(script_path, args);
                    Sleep(600);
                    RefreshState();
                }
                break;
            }

            case kCmdStopAndExit: {
                std::string reply;
                if (!SendServicePipeCommand("STOP_SERVICE", reply, 2000) || reply != "OK") {
                    std::string err;
                    if (!StopWindowsService(err)) {
                        RunElevatedSelf(L"--stop-service");
                    }
                }
                DestroyWindow(hwnd_);
                break;
            }

            case kCmdExitTrayOnly:
                DestroyWindow(hwnd_);
                break;

            case kCmdLangAuto:
                lang_mode_ = UiLangMode::Auto;
                SaveUiLangMode(lang_mode_);
                RefreshState();
                break;

            case kCmdLangEnglish:
                lang_mode_ = UiLangMode::English;
                SaveUiLangMode(lang_mode_);
                RefreshState();
                break;

            case kCmdLangChinese:
                lang_mode_ = UiLangMode::Chinese;
                SaveUiLangMode(lang_mode_);
                RefreshState();
                break;

            default:
                break;
        }
    }

    void Cleanup() {
        RemoveTrayIcon();
        if (icon_stopped_) {
            DestroyIcon(icon_stopped_);
            icon_stopped_ = nullptr;
        }
        if (icon_idle_) {
            DestroyIcon(icon_idle_);
            icon_idle_ = nullptr;
        }
        if (icon_streaming_) {
            DestroyIcon(icon_streaming_);
            icon_streaming_ = nullptr;
        }
        if (mutex_) {
            CloseHandle(mutex_);
            mutex_ = nullptr;
        }
    }

    HWND hwnd_ = nullptr;
    HANDLE mutex_ = nullptr;
    NOTIFYICONDATAW nid_{};
    bool tray_added_ = false;
    UINT taskbar_created_msg_ = 0;

    HICON icon_stopped_ = nullptr;
    HICON icon_idle_ = nullptr;
    HICON icon_streaming_ = nullptr;

    HostStatusSnapshot snap_{};
    bool has_worker_snap_ = false;
    bool service_running_ = false;
    UiLangMode lang_mode_ = UiLangMode::Auto;
    std::string cached_local_ip_;
};

} // namespace

int RunTrayMode() {
    TrayController controller;
    return controller.Run();
}

} // namespace nn::win
