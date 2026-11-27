#include <winsock2.h>
#include <ws2tcpip.h>

#include "host_ipc.hpp"

#include <sddl.h>

#include <chrono>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <io.h>
#include <iostream>
#include <iterator>
#include <mutex>
#include <streambuf>

namespace nn::win {

namespace {

class TimestampedLogBuf : public std::streambuf {
public:
    explicit TimestampedLogBuf(HANDLE file_handle) : handle_(file_handle) {}

    ~TimestampedLogBuf() override {
        std::lock_guard<std::mutex> lock(mu_);
        if (!pending_.empty()) {
            FlushLineLocked();
        }
        if (handle_ && handle_ != INVALID_HANDLE_VALUE) {
            CloseHandle(handle_);
            handle_ = INVALID_HANDLE_VALUE;
        }
    }

protected:
    int_type overflow(int_type ch) override {
        if (traits_type::eq_int_type(ch, traits_type::eof())) {
            return traits_type::not_eof(ch);
        }
        const char c = traits_type::to_char_type(ch);
        std::lock_guard<std::mutex> lock(mu_);
        AppendCharLocked(c);
        return ch;
    }

    std::streamsize xsputn(const char* s, std::streamsize count) override {
        if (!s || count <= 0) return 0;
        std::lock_guard<std::mutex> lock(mu_);
        for (std::streamsize i = 0; i < count; ++i) {
            AppendCharLocked(s[i]);
        }
        return count;
    }

private:
    void AppendCharLocked(char c) {
        if (c == '\r') {
            return;
        }
        if (c == '\n') {
            FlushLineLocked();
        } else {
            pending_.push_back(c);
        }
    }

    void FlushLineLocked() {
        if (!handle_ || handle_ == INVALID_HANDLE_VALUE) {
            pending_.clear();
            return;
        }
        SYSTEMTIME st{};
        GetLocalTime(&st);
        char prefix[32]{};
        const int plen = std::snprintf(prefix,
                                       sizeof(prefix),
                                       "[%04u-%02u-%02u %02u:%02u:%02u.%03u] ",
                                       st.wYear,
                                       st.wMonth,
                                       st.wDay,
                                       st.wHour,
                                       st.wMinute,
                                       st.wSecond,
                                       st.wMilliseconds);
        std::string out;
        out.reserve(static_cast<size_t>(plen) + pending_.size() + 2);
        out.append(prefix, static_cast<size_t>(plen));
        out.append(pending_);
        out.append("\r\n");
        pending_.clear();

        DWORD written = 0;
        WriteFile(handle_, out.data(), static_cast<DWORD>(out.size()), &written, nullptr);
    }

    HANDLE handle_ = INVALID_HANDLE_VALUE;
    std::mutex mu_;
    std::string pending_;
};

TimestampedLogBuf* g_timestamped_log_buf = nullptr;

} // namespace

std::wstring GetExecutablePath() {
    wchar_t buf[MAX_PATH * 2]{};
    DWORD len = GetModuleFileNameW(nullptr, buf, static_cast<DWORD>(std::size(buf)));
    if (len == 0 || len >= std::size(buf)) {
        return L"";
    }
    return std::wstring(buf, len);
}

std::wstring GetExecutableDir() {
    std::wstring path = GetExecutablePath();
    size_t pos = path.find_last_of(L"\\/");
    if (pos == std::wstring::npos) {
        return L".";
    }
    return path.substr(0, pos);
}

std::wstring GetLogFilePath(const wchar_t* filename) {
    return GetExecutableDir() + L"\\" + filename;
}

bool CreateSecurityAttributesFromSddl(const wchar_t* sddl, SECURITY_ATTRIBUTES& out_sa) {
    out_sa = {};
    out_sa.nLength = sizeof(out_sa);
    out_sa.bInheritHandle = FALSE;
    return ConvertStringSecurityDescriptorToSecurityDescriptorW(
               sddl, SDDL_REVISION_1, &out_sa.lpSecurityDescriptor, nullptr) != FALSE;
}

bool RedirectStandardStreamsToLog(const std::wstring& log_path, bool truncate_if_large) {
    if (truncate_if_large) {
        WIN32_FILE_ATTRIBUTE_DATA fad{};
        if (GetFileAttributesExW(log_path.c_str(), GetFileExInfoStandard, &fad)) {
            uint64_t sz = (static_cast<uint64_t>(fad.nFileSizeHigh) << 32) | fad.nFileSizeLow;
            if (sz > 4ULL * 1024ULL * 1024ULL) {
                DeleteFileW(log_path.c_str());
            }
        }
    }

    // Open with FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE and user-readable ACL
    // so Notepad ("打开运行日志") and PowerShell can always read host.log live without sharing violations.
    SECURITY_ATTRIBUTES sa{};
    const bool has_sa = CreateSecurityAttributesFromSddl(L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;AU)", sa);
    HANDLE h = CreateFileW(log_path.c_str(),
                           FILE_APPEND_DATA | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           has_sa ? &sa : nullptr,
                           OPEN_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL,
                           nullptr);
    if (has_sa && sa.lpSecurityDescriptor) {
        LocalFree(sa.lpSecurityDescriptor);
    }
    if (h == INVALID_HANDLE_VALUE) {
        return false;
    }
    SetFilePointer(h, 0, nullptr, FILE_END);

    // Duplicate a dedicated HANDLE for the thread-safe timestamped C++ streambuf.
    HANDLE dup_handle = INVALID_HANDLE_VALUE;
    if (DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &dup_handle, 0, FALSE, DUPLICATE_SAME_ACCESS)) {
        // Intentional process-lifetime allocation so std::cout/std::cerr remain valid through static teardown.
        g_timestamped_log_buf = new TimestampedLogBuf(dup_handle);
    }

    // Initialize UCRT stdout/stderr streams safely in a WIN32 subsystem process, then dup2 to our shared HANDLE.
    FILE* f_out = nullptr;
    FILE* f_err = nullptr;
    _wfreopen_s(&f_out, L"NUL", L"a", stdout);
    _wfreopen_s(&f_err, L"NUL", L"a", stderr);

    int log_fd = _open_osfhandle(reinterpret_cast<intptr_t>(h), _O_WRONLY | _O_TEXT | _O_APPEND);
    if (log_fd == -1) {
        CloseHandle(h);
        return false;
    }
    if (f_out && _fileno(stdout) >= 0) {
        _dup2(log_fd, _fileno(stdout));
        setvbuf(stdout, nullptr, _IONBF, 0);
    }
    if (f_err && _fileno(stderr) >= 0) {
        _dup2(log_fd, _fileno(stderr));
        setvbuf(stderr, nullptr, _IONBF, 0);
    }
    _close(log_fd);

    if (g_timestamped_log_buf) {
        std::cout.rdbuf(g_timestamped_log_buf);
        std::cerr.rdbuf(g_timestamped_log_buf);
    } else {
        std::cout << std::unitbuf;
        std::cerr << std::unitbuf;
    }
    return true;
}

void AppendLogLine(const std::wstring& log_path, const std::string& line) {
    SECURITY_ATTRIBUTES sa{};
    const bool has_sa = CreateSecurityAttributesFromSddl(L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;AU)", sa);
    HANDLE h = CreateFileW(log_path.c_str(),
                           FILE_APPEND_DATA,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           has_sa ? &sa : nullptr,
                           OPEN_ALWAYS,
                           FILE_ATTRIBUTE_NORMAL,
                           nullptr);
    if (has_sa && sa.lpSecurityDescriptor) {
        LocalFree(sa.lpSecurityDescriptor);
    }
    if (h == INVALID_HANDLE_VALUE) {
        return;
    }

    SYSTEMTIME st{};
    GetLocalTime(&st);
    char prefix[64]{};
    std::snprintf(prefix,
                  sizeof(prefix),
                  "[%04u-%02u-%02u %02u:%02u:%02u] ",
                  st.wYear,
                  st.wMonth,
                  st.wDay,
                  st.wHour,
                  st.wMinute,
                  st.wSecond);
    std::string full = std::string(prefix) + line + "\r\n";
    DWORD written = 0;
    WriteFile(h, full.data(), static_cast<DWORD>(full.size()), &written, nullptr);
    CloseHandle(h);
}

std::string QueryLocalIpv4() {
    WSADATA wsa{};
    const bool started = (WSAStartup(MAKEWORD(2, 2), &wsa) == 0);

    std::string result = "127.0.0.1";
    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s != INVALID_SOCKET) {
        sockaddr_in dst{};
        dst.sin_family = AF_INET;
        dst.sin_port = htons(53);
        inet_pton(AF_INET, "192.168.1.1", &dst.sin_addr);
        if (connect(s, reinterpret_cast<sockaddr*>(&dst), sizeof(dst)) != SOCKET_ERROR) {
            sockaddr_in local{};
            int len = sizeof(local);
            if (getsockname(s, reinterpret_cast<sockaddr*>(&local), &len) != SOCKET_ERROR) {
                char ip[INET_ADDRSTRLEN]{};
                if (inet_ntop(AF_INET, &local.sin_addr, ip, sizeof(ip))) {
                    result = ip;
                }
            }
        }
        closesocket(s);
    }

    if (result == "127.0.0.1") {
        // Fallback: try external route probe (UDP connect sends zero packets).
        SOCKET s2 = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (s2 != INVALID_SOCKET) {
            sockaddr_in dst{};
            dst.sin_family = AF_INET;
            dst.sin_port = htons(53);
            inet_pton(AF_INET, "8.8.8.8", &dst.sin_addr);
            if (connect(s2, reinterpret_cast<sockaddr*>(&dst), sizeof(dst)) != SOCKET_ERROR) {
                sockaddr_in local{};
                int len = sizeof(local);
                if (getsockname(s2, reinterpret_cast<sockaddr*>(&local), &len) != SOCKET_ERROR) {
                    char ip[INET_ADDRSTRLEN]{};
                    if (inet_ntop(AF_INET, &local.sin_addr, ip, sizeof(ip))) {
                        result = ip;
                    }
                }
            }
            closesocket(s2);
        }
    }

    if (started) {
        WSACleanup();
    }
    return result;
}

bool SyncThreadToInputDesktop() {
    HDESK input_desk = OpenInputDesktop(0, FALSE, GENERIC_ALL);
    if (!input_desk) {
        input_desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS | DESKTOP_WRITEOBJECTS | DESKTOP_SWITCHDESKTOP);
    }
    if (!input_desk) {
        return false;
    }

    HDESK current_desk = GetThreadDesktop(GetCurrentThreadId());
    wchar_t cur_name[256]{};
    wchar_t in_name[256]{};
    DWORD len1 = 0;
    DWORD len2 = 0;
    GetUserObjectInformationW(current_desk, UOI_NAME, cur_name, sizeof(cur_name), &len1);
    GetUserObjectInformationW(input_desk, UOI_NAME, in_name, sizeof(in_name), &len2);

    bool ok = true;
    if (_wcsicmp(cur_name, in_name) != 0) {
        ok = (SetThreadDesktop(input_desk) != FALSE);
    }
    CloseDesktop(input_desk);
    return ok;
}

StatusSharedMemWriter::~StatusSharedMemWriter() {
    Shutdown();
}

bool StatusSharedMemWriter::Initialize() {
    Shutdown();
    SECURITY_ATTRIBUTES sa{};
    // SYSTEM & Admins: full access; Authenticated Users (--tray): read-only access.
    const bool has_sa = CreateSecurityAttributesFromSddl(L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GR;;;AU)", sa);

    mapping_ = CreateFileMappingW(INVALID_HANDLE_VALUE,
                                  has_sa ? &sa : nullptr,
                                  PAGE_READWRITE,
                                  0,
                                  sizeof(HostStatusSnapshot),
                                  kStatusMapName);
    if (has_sa && sa.lpSecurityDescriptor) {
        LocalFree(sa.lpSecurityDescriptor);
    }
    if (!mapping_) {
        return false;
    }

    view_ = static_cast<HostStatusSnapshot*>(
        MapViewOfFile(mapping_, FILE_MAP_WRITE, 0, 0, sizeof(HostStatusSnapshot)));
    if (!view_) {
        CloseHandle(mapping_);
        mapping_ = nullptr;
        return false;
    }

    std::memset(view_, 0, sizeof(HostStatusSnapshot));
    view_->magic = kStatusMagic;
    view_->version = kStatusVersion;
    return true;
}

void StatusSharedMemWriter::Update(const HostStatusSnapshot& snap) {
    if (!view_) return;
    HostStatusSnapshot copy = snap;
    copy.magic = kStatusMagic;
    copy.version = kStatusVersion;
    copy.heartbeat_ms = GetTickCount64();
    std::memcpy(view_, &copy, sizeof(HostStatusSnapshot));
}

void StatusSharedMemWriter::Shutdown() {
    if (view_) {
        std::memset(view_, 0, sizeof(HostStatusSnapshot));
        UnmapViewOfFile(view_);
        view_ = nullptr;
    }
    if (mapping_) {
        CloseHandle(mapping_);
        mapping_ = nullptr;
    }
}

bool ReadHostStatusSnapshot(HostStatusSnapshot& out_snap) {
    out_snap = {};
    HANDLE mapping = OpenFileMappingW(FILE_MAP_READ, FALSE, kStatusMapName);
    if (!mapping) {
        return false;
    }
    const auto* view = static_cast<const HostStatusSnapshot*>(
        MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, sizeof(HostStatusSnapshot)));
    if (!view) {
        CloseHandle(mapping);
        return false;
    }

    std::memcpy(&out_snap, view, sizeof(HostStatusSnapshot));
    UnmapViewOfFile(view);
    CloseHandle(mapping);

    if (out_snap.magic != kStatusMagic || out_snap.version != kStatusVersion) {
        return false;
    }
    // Check heartbeat freshness (within last 6 seconds).
    const uint64_t now = GetTickCount64();
    if (now > out_snap.heartbeat_ms + 6000ULL) {
        return false;
    }
    return true;
}

bool SendServicePipeCommand(const std::string& command, std::string& out_reply, uint32_t timeout_ms) {
    out_reply.clear();
    if (!WaitNamedPipeW(kControlPipeName, timeout_ms)) {
        return false;
    }

    HANDLE pipe = CreateFileW(kControlPipeName,
                              GENERIC_READ | GENERIC_WRITE,
                              0,
                              nullptr,
                              OPEN_EXISTING,
                              0,
                              nullptr);
    if (pipe == INVALID_HANDLE_VALUE) {
        return false;
    }

    DWORD mode = PIPE_READMODE_MESSAGE;
    SetNamedPipeHandleState(pipe, &mode, nullptr, nullptr);

    DWORD written = 0;
    const BOOL wok = WriteFile(pipe, command.data(), static_cast<DWORD>(command.size()), &written, nullptr);
    if (!wok || written != command.size()) {
        CloseHandle(pipe);
        return false;
    }

    char buf[512]{};
    DWORD read = 0;
    const BOOL rok = ReadFile(pipe, buf, sizeof(buf) - 1, &read, nullptr);
    CloseHandle(pipe);
    if (!rok) {
        return false;
    }
    out_reply.assign(buf, read);
    return true;
}

} // namespace nn::win
