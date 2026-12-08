#include "service_host.hpp"
#include "host_ipc.hpp"

#include <windows.h>
#include <objbase.h>
#include <shlobj.h>
#include <userenv.h>
#include <wtsapi32.h>

#include <atomic>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace nn::win {

namespace {

SERVICE_STATUS_HANDLE g_status_handle = nullptr;
SERVICE_STATUS g_service_status{};
HANDLE g_stop_event = nullptr;
HANDLE g_wake_event = nullptr;
HANDLE g_worker_restore_event = nullptr;
HANDLE g_worker_restore_audio_event = nullptr;
std::atomic<bool> g_restart_worker_requested{false};
std::atomic<bool> g_launch_tray_requested{false};
std::atomic<bool> g_service_stopping{false};
std::atomic<DWORD> g_pending_tray_session{0xFFFFFFFFu};

std::wstring ServiceLogPath() {
    return GetLogFilePath(L"service.log");
}

void SvcLog(const std::string& msg) {
    AppendLogLine(ServiceLogPath(), msg);
}

void ReportServiceStatus(DWORD state, DWORD exit_code = NO_ERROR, DWORD wait_hint = 0) {
    static DWORD check_point = 1;
    g_service_status.dwCurrentState = state;
    g_service_status.dwWin32ExitCode = exit_code;
    g_service_status.dwWaitHint = wait_hint;

    if (state == SERVICE_START_PENDING) {
        g_service_status.dwControlsAccepted = 0;
    } else {
        g_service_status.dwControlsAccepted =
            SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN | SERVICE_ACCEPT_SESSIONCHANGE;
    }

    if (state == SERVICE_RUNNING || state == SERVICE_STOPPED) {
        g_service_status.dwCheckPoint = 0;
    } else {
        g_service_status.dwCheckPoint = check_point++;
    }

    if (g_status_handle) {
        SetServiceStatus(g_status_handle, &g_service_status);
    }
}

void EnablePrivilege(HANDLE token, const wchar_t* priv_name) {
    TOKEN_PRIVILEGES tp{};
    if (LookupPrivilegeValueW(nullptr, priv_name, &tp.Privileges[0].Luid)) {
        tp.PrivilegeCount = 1;
        tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
        AdjustTokenPrivileges(token, FALSE, &tp, sizeof(tp), nullptr, nullptr);
    }
}

// Spawns nnstream-host.exe --worker as SYSTEM inside the active physical console session.
// Running as SYSTEM in Session 1 allows DXGI capture + SendInput across Lock Screen, UAC, and elevated games.
bool LaunchWorkerInSession(DWORD session_id, PROCESS_INFORMATION& out_pi) {
    out_pi = {};
    if (session_id == 0xFFFFFFFFu) {
        return false;
    }

    HANDLE self_token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(),
                          TOKEN_DUPLICATE | TOKEN_ASSIGN_PRIMARY | TOKEN_QUERY | TOKEN_ADJUST_DEFAULT |
                              TOKEN_ADJUST_SESSIONID | TOKEN_ADJUST_PRIVILEGES,
                          &self_token)) {
        SvcLog("OpenProcessToken failed: " + std::to_string(GetLastError()));
        return false;
    }

    HANDLE dup_token = nullptr;
    if (!DuplicateTokenEx(self_token,
                          MAXIMUM_ALLOWED,
                          nullptr,
                          SecurityIdentification,
                          TokenPrimary,
                          &dup_token)) {
        SvcLog("DuplicateTokenEx failed: " + std::to_string(GetLastError()));
        CloseHandle(self_token);
        return false;
    }
    CloseHandle(self_token);

    if (!SetTokenInformation(dup_token, TokenSessionId, &session_id, sizeof(session_id))) {
        SvcLog("SetTokenInformation(TokenSessionId) failed: " + std::to_string(GetLastError()));
        CloseHandle(dup_token);
        return false;
    }

    EnablePrivilege(dup_token, SE_ASSIGNPRIMARYTOKEN_NAME);
    EnablePrivilege(dup_token, SE_INCREASE_QUOTA_NAME);
    EnablePrivilege(dup_token, SE_TCB_NAME);
    EnablePrivilege(dup_token, SE_INC_BASE_PRIORITY_NAME);

    const std::wstring exe = GetExecutablePath();
    std::wstring cmdline = L"\"" + exe + L"\" --worker";
    std::vector<wchar_t> cmd_buf(cmdline.begin(), cmdline.end());
    cmd_buf.push_back(L'\0');

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    wchar_t desktop[] = L"winsta0\\default";
    si.lpDesktop = desktop;
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;

    const DWORD flags = CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW | HIGH_PRIORITY_CLASS;
    const BOOL ok = CreateProcessAsUserW(dup_token,
                                         exe.c_str(),
                                         cmd_buf.data(),
                                         nullptr,
                                         nullptr,
                                         FALSE,
                                         flags,
                                         nullptr,
                                         GetExecutableDir().c_str(),
                                         &si,
                                         &out_pi);
    const DWORD err = ok ? 0 : GetLastError();
    CloseHandle(dup_token);

    if (!ok) {
        SvcLog("CreateProcessAsUserW(--worker) in session " + std::to_string(session_id) +
               " failed: " + std::to_string(err));
        return false;
    }

    SvcLog("Launched --worker PID=" + std::to_string(out_pi.dwProcessId) +
           " in console session " + std::to_string(session_id));
    return true;
}

// Spawns nnstream-host.exe --tray as the logged-in user in the interactive session so Explorer tray works natively.
bool LaunchTrayInUserSession(DWORD session_id) {
    if (session_id == 0xFFFFFFFFu) {
        return false;
    }

    HANDLE user_token = nullptr;
    if (!WTSQueryUserToken(session_id, &user_token)) {
        // Normal when sitting at Lock Screen before any user has logged in.
        return false;
    }

    HANDLE primary_token = nullptr;
    if (!DuplicateTokenEx(user_token,
                          MAXIMUM_ALLOWED,
                          nullptr,
                          SecurityIdentification,
                          TokenPrimary,
                          &primary_token)) {
        CloseHandle(user_token);
        return false;
    }
    CloseHandle(user_token);

    LPVOID env = nullptr;
    CreateEnvironmentBlock(&env, primary_token, FALSE);

    const std::wstring exe = GetExecutablePath();
    std::wstring cmdline = L"\"" + exe + L"\" --tray";
    std::vector<wchar_t> cmd_buf(cmdline.begin(), cmdline.end());
    cmd_buf.push_back(L'\0');

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    wchar_t desktop[] = L"winsta0\\default";
    si.lpDesktop = desktop;
    si.dwFlags = STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;

    PROCESS_INFORMATION pi{};
    const DWORD flags = CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW;
    const BOOL ok = CreateProcessAsUserW(primary_token,
                                         exe.c_str(),
                                         cmd_buf.data(),
                                         nullptr,
                                         nullptr,
                                         FALSE,
                                         flags,
                                         env,
                                         GetExecutableDir().c_str(),
                                         &si,
                                         &pi);
    if (env) {
        DestroyEnvironmentBlock(env);
    }
    CloseHandle(primary_token);

    if (!ok) {
        SvcLog("CreateProcessAsUserW(--tray) in session " + std::to_string(session_id) +
               " failed: " + std::to_string(GetLastError()));
        return false;
    }

    SvcLog("Launched --tray PID=" + std::to_string(pi.dwProcessId) +
           " in user session " + std::to_string(session_id));
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return true;
}

void StopWorkerGracefully(PROCESS_INFORMATION& pi, HANDLE worker_stop_evt) {
    if (!pi.hProcess) return;
    if (worker_stop_evt) {
        SetEvent(worker_stop_evt);
    }
    DWORD wait = WaitForSingleObject(pi.hProcess, 4000);
    if (wait != WAIT_OBJECT_0) {
        SvcLog("Worker did not exit cleanly within 4s; terminating PID=" + std::to_string(pi.dwProcessId));
        TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, 2000);
    }
    if (worker_stop_evt) {
        ResetEvent(worker_stop_evt);
    }
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    pi = {};
}

void ControlPipeThread() {
    SECURITY_ATTRIBUTES sa{};
    // Allow SYSTEM, Administrators, and Authenticated Users (--tray) to send control commands.
    const bool has_sa = CreateSecurityAttributesFromSddl(L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;AU)", sa);

    while (!g_service_stopping.load()) {
        HANDLE pipe = CreateNamedPipeW(kControlPipeName,
                                       PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
                                       PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT,
                                       4,
                                       1024,
                                       1024,
                                       0,
                                       has_sa ? &sa : nullptr);
        if (pipe == INVALID_HANDLE_VALUE) {
            Sleep(500);
            continue;
        }

        OVERLAPPED ov{};
        ov.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        BOOL connected = ConnectNamedPipe(pipe, &ov);
        if (!connected) {
            DWORD err = GetLastError();
            if (err == ERROR_IO_PENDING) {
                HANDLE waits[2] = {ov.hEvent, g_stop_event};
                DWORD w = WaitForMultipleObjects(2, waits, FALSE, INFINITE);
                if (w == WAIT_OBJECT_0) {
                    DWORD dummy = 0;
                    connected = GetOverlappedResult(pipe, &ov, &dummy, FALSE);
                } else {
                    CancelIo(pipe);
                    CloseHandle(ov.hEvent);
                    CloseHandle(pipe);
                    break;
                }
            } else if (err == ERROR_PIPE_CONNECTED) {
                connected = TRUE;
            }
        }
        CloseHandle(ov.hEvent);

        if (connected) {
            char req_buf[256]{};
            DWORD bytes_read = 0;
            if (ReadFile(pipe, req_buf, sizeof(req_buf) - 1, &bytes_read, nullptr) && bytes_read > 0) {
                std::string cmd(req_buf, bytes_read);
                while (!cmd.empty() && (cmd.back() == '\r' || cmd.back() == '\n' || cmd.back() == ' ')) {
                    cmd.pop_back();
                }

                std::string reply = "ERR unknown";
                if (cmd == "PING") {
                    reply = "OK";
                } else if (cmd == "GET_AUTOSTART") {
                    bool enabled = false;
                    if (QueryWindowsServiceAutoStart(enabled)) {
                        reply = enabled ? "1" : "0";
                    } else {
                        reply = "ERR query";
                    }
                } else if (cmd == "SET_AUTOSTART 1" || cmd == "SET_AUTOSTART 0") {
                    const bool enable = (cmd.back() == '1');
                    std::string err;
                    if (SetWindowsServiceAutoStart(enable, err)) {
                        SvcLog(std::string("Autostart set to ") + (enable ? "ON" : "OFF") + " via tray");
                        reply = "OK";
                    } else {
                        reply = "ERR " + err;
                    }
                } else if (cmd == "RESTART_WORKER") {
                    SvcLog("Worker restart requested via tray");
                    g_restart_worker_requested = true;
                    if (g_wake_event) SetEvent(g_wake_event);
                    reply = "OK";
                } else if (cmd == "RESTORE_DISPLAY") {
                    SvcLog("Manual display topology restore requested via tray");
                    if (g_worker_restore_event) SetEvent(g_worker_restore_event);
                    reply = "OK";
                } else if (cmd == "RESTORE_AUDIO") {
                    SvcLog("Manual default audio restore requested via tray");
                    if (g_worker_restore_audio_event) SetEvent(g_worker_restore_audio_event);
                    reply = "OK";
                } else if (cmd == "STOP_SERVICE") {
                    SvcLog("Service stop requested via tray");
                    reply = "OK";
                    DWORD written = 0;
                    WriteFile(pipe, reply.data(), static_cast<DWORD>(reply.size()), &written, nullptr);
                    FlushFileBuffers(pipe);
                    DisconnectNamedPipe(pipe);
                    CloseHandle(pipe);
                    g_service_stopping = true;
                    if (g_stop_event) SetEvent(g_stop_event);
                    break;
                }

                DWORD written = 0;
                WriteFile(pipe, reply.data(), static_cast<DWORD>(reply.size()), &written, nullptr);
                FlushFileBuffers(pipe);
            }
            DisconnectNamedPipe(pipe);
        }
        CloseHandle(pipe);
    }

    if (has_sa && sa.lpSecurityDescriptor) {
        LocalFree(sa.lpSecurityDescriptor);
    }
}

DWORD WINAPI ServiceCtrlHandlerEx(DWORD ctrl, DWORD event_type, LPVOID event_data, LPVOID) {
    switch (ctrl) {
        case SERVICE_CONTROL_STOP:
        case SERVICE_CONTROL_SHUTDOWN:
            SvcLog("SCM requested service stop/shutdown.");
            ReportServiceStatus(SERVICE_STOP_PENDING, NO_ERROR, 6000);
            g_service_stopping = true;
            if (g_stop_event) SetEvent(g_stop_event);
            return NO_ERROR;

        case SERVICE_CONTROL_SESSIONCHANGE: {
            DWORD session_id = 0xFFFFFFFFu;
            if (event_data) {
                session_id = static_cast<WTSSESSION_NOTIFICATION*>(event_data)->dwSessionId;
            }
            if (event_type == WTS_CONSOLE_CONNECT || event_type == WTS_SESSION_LOGON) {
                SvcLog("Session event " + std::to_string(event_type) + " on session " + std::to_string(session_id));
                if (event_type == WTS_SESSION_LOGON) {
                    g_pending_tray_session = session_id;
                    g_launch_tray_requested = true;
                }
                if (g_wake_event) SetEvent(g_wake_event);
            }
            return NO_ERROR;
        }

        case SERVICE_CONTROL_INTERROGATE:
            return NO_ERROR;

        default:
            return ERROR_CALL_NOT_IMPLEMENTED;
    }
}

void WINAPI ServiceMain(DWORD, LPWSTR*) {
    g_service_status = {};
    g_service_status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
    g_service_status.dwCurrentState = SERVICE_START_PENDING;

    g_status_handle = RegisterServiceCtrlHandlerExW(kServiceName, ServiceCtrlHandlerEx, nullptr);
    if (!g_status_handle) {
        return;
    }

    ReportServiceStatus(SERVICE_START_PENDING, NO_ERROR, 3000);
    SvcLog("=== nnStreamService starting ===");

    g_stop_event = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_wake_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    g_service_stopping = false;

    // Create global stop & restore-display events so --worker can act on service/tray commands cleanly.
    SECURITY_ATTRIBUTES sa{};
    const bool has_sa = CreateSecurityAttributesFromSddl(L"D:(A;;GA;;;SY)(A;;GA;;;BA)", sa);
    HANDLE worker_stop_evt = CreateEventW(has_sa ? &sa : nullptr, TRUE, FALSE, kWorkerStopEventName);
    g_worker_restore_event = CreateEventW(has_sa ? &sa : nullptr, FALSE, FALSE, kWorkerRestoreDisplayEventName);
    g_worker_restore_audio_event = CreateEventW(has_sa ? &sa : nullptr, FALSE, FALSE, kWorkerRestoreAudioEventName);
    if (has_sa && sa.lpSecurityDescriptor) {
        LocalFree(sa.lpSecurityDescriptor);
    }
    if (worker_stop_evt) {
        ResetEvent(worker_stop_evt);
    }

    std::thread pipe_thread(ControlPipeThread);

    ReportServiceStatus(SERVICE_RUNNING);

    PROCESS_INFORMATION worker_pi{};
    DWORD worker_session = 0xFFFFFFFFu;
    bool launched_initial_tray = false;

    while (!g_service_stopping.load()) {
        const DWORD active_session = WTSGetActiveConsoleSessionId();

        // Launch tray once on service startup if a user is already logged in, or on new WTS_SESSION_LOGON.
        if (!launched_initial_tray && active_session != 0xFFFFFFFFu) {
            if (LaunchTrayInUserSession(active_session)) {
                launched_initial_tray = true;
            }
        }
        if (g_launch_tray_requested.exchange(false)) {
            const DWORD tray_sess = g_pending_tray_session.load();
            if (tray_sess != 0xFFFFFFFFu) {
                Sleep(1500);
                LaunchTrayInUserSession(tray_sess);
                launched_initial_tray = true;
            }
        }

        // Check if worker needs restart (requested by tray, session switched, or crashed).
        bool worker_alive = false;
        if (worker_pi.hProcess) {
            worker_alive = (WaitForSingleObject(worker_pi.hProcess, 0) == WAIT_TIMEOUT);
            if (!worker_alive) {
                DWORD exit_code = 0;
                GetExitCodeProcess(worker_pi.hProcess, &exit_code);
                CloseHandle(worker_pi.hThread);
                CloseHandle(worker_pi.hProcess);
                worker_pi = {};
                worker_session = 0xFFFFFFFFu;
                if (exit_code == 0x40010004u) {
                    SvcLog("Worker terminated by Windows session shutdown/logoff (code=0x40010004); "
                           "waiting for service stop or session change...");
                    HANDLE stop_or_wake[2] = {g_stop_event, g_wake_event};
                    WaitForMultipleObjects(2, stop_or_wake, FALSE, 15000);
                    continue;
                }
                SvcLog("Worker exited unexpectedly (code=" + std::to_string(exit_code) + "), restarting...");
                Sleep(1000);
            }
        }

        const bool session_changed = (worker_alive && active_session != 0xFFFFFFFFu && active_session != worker_session);
        const bool restart_req = g_restart_worker_requested.exchange(false);
        if (worker_alive && (session_changed || restart_req)) {
            SvcLog(session_changed ? "Console session changed; restarting worker..."
                                   : "Restarting worker on demand...");
            StopWorkerGracefully(worker_pi, worker_stop_evt);
            worker_alive = false;
            worker_session = 0xFFFFFFFFu;
        }

        if (!worker_alive && active_session != 0xFFFFFFFFu && !g_service_stopping.load()) {
            if (LaunchWorkerInSession(active_session, worker_pi)) {
                worker_session = active_session;
            } else {
                Sleep(2000);
            }
        }

        // Wait on stop event, wake event, or worker exit (poll every 2s to catch console session arrival).
        HANDLE waits[3]{};
        DWORD count = 0;
        waits[count++] = g_stop_event;
        waits[count++] = g_wake_event;
        if (worker_pi.hProcess) {
            waits[count++] = worker_pi.hProcess;
        }
        WaitForMultipleObjects(count, waits, FALSE, 2000);
    }

    SvcLog("Stopping worker and service...");
    StopWorkerGracefully(worker_pi, worker_stop_evt);
    if (worker_stop_evt) {
        CloseHandle(worker_stop_evt);
    }
    if (g_worker_restore_event) {
        CloseHandle(g_worker_restore_event);
        g_worker_restore_event = nullptr;
    }
    if (g_worker_restore_audio_event) {
        CloseHandle(g_worker_restore_audio_event);
        g_worker_restore_audio_event = nullptr;
    }
    if (pipe_thread.joinable()) {
        pipe_thread.join();
    }
    if (g_stop_event) {
        CloseHandle(g_stop_event);
        g_stop_event = nullptr;
    }
    if (g_wake_event) {
        CloseHandle(g_wake_event);
        g_wake_event = nullptr;
    }

    SvcLog("=== nnStreamService stopped ===");
    ReportServiceStatus(SERVICE_STOPPED);
}

} // namespace

int RunServiceMode() {
    SERVICE_TABLE_ENTRYW table[] = {
        {const_cast<LPWSTR>(kServiceName), ServiceMain},
        {nullptr, nullptr},
    };
    if (!StartServiceCtrlDispatcherW(table)) {
        SvcLog("StartServiceCtrlDispatcherW failed: " + std::to_string(GetLastError()));
        return 1;
    }
    return 0;
}

void RegisterStartMenuAndAppPaths() {
    const std::wstring exe_path = GetExecutablePath();
    const std::wstring exe_dir = GetExecutableDir();
    if (exe_path.empty()) return;

    // 1. Create All-Users Start Menu shortcut so Windows Search finds "nnStream".
    PWSTR common_programs = nullptr;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_CommonPrograms, 0, nullptr, &common_programs)) && common_programs) {
        const std::wstring lnk_path = std::wstring(common_programs) + L"\\nnStream.lnk";
        CoTaskMemFree(common_programs);

        HRESULT com_hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        IShellLinkW* link = nullptr;
        if (SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&link))) && link) {
            link->SetPath(exe_path.c_str());
            link->SetWorkingDirectory(exe_dir.c_str());
            link->SetDescription(L"nnStream Ultra-Low-Latency LAN Streaming Host");
            link->SetIconLocation(exe_path.c_str(), 0);

            IPersistFile* pf = nullptr;
            if (SUCCEEDED(link->QueryInterface(IID_PPV_ARGS(&pf))) && pf) {
                pf->Save(lnk_path.c_str(), TRUE);
                pf->Release();
            }
            link->Release();
        }
        if (SUCCEEDED(com_hr)) {
            CoUninitialize();
        }
    }

    // 2. Register App Paths so Win+R -> "nnstream" launches directly.
    constexpr wchar_t kAppPathsKey[] = L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\nnstream.exe";
    HKEY hkey = nullptr;
    if (RegCreateKeyExW(HKEY_LOCAL_MACHINE, kAppPathsKey, 0, nullptr, 0, KEY_WRITE, nullptr, &hkey, nullptr) ==
        ERROR_SUCCESS) {
        RegSetValueExW(hkey,
                       nullptr,
                       0,
                       REG_SZ,
                       reinterpret_cast<const BYTE*>(exe_path.c_str()),
                       static_cast<DWORD>((exe_path.size() + 1) * sizeof(wchar_t)));
        RegSetValueExW(hkey,
                       L"Path",
                       0,
                       REG_SZ,
                       reinterpret_cast<const BYTE*>(exe_dir.c_str()),
                       static_cast<DWORD>((exe_dir.size() + 1) * sizeof(wchar_t)));
        RegCloseKey(hkey);
    }

    SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nullptr, nullptr);
}

void UnregisterStartMenuAndAppPaths() {
    PWSTR common_programs = nullptr;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_CommonPrograms, 0, nullptr, &common_programs)) && common_programs) {
        const std::wstring lnk_path = std::wstring(common_programs) + L"\\nnStream.lnk";
        CoTaskMemFree(common_programs);
        DeleteFileW(lnk_path.c_str());
    }

    RegDeleteKeyW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\nnstream.exe");
    SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nullptr, nullptr);
}

bool InstallWindowsService(bool auto_start, std::string& out_error) {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_ALL_ACCESS);
    if (!scm) {
        out_error = "OpenSCManager failed (need Administrator privileges), err=" + std::to_string(GetLastError());
        return false;
    }

    const std::wstring bin_path = L"\"" + GetExecutablePath() + L"\" --service";
    const DWORD start_type = auto_start ? SERVICE_AUTO_START : SERVICE_DEMAND_START;

    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_ALL_ACCESS);
    if (svc) {
        if (!ChangeServiceConfigW(svc,
                                  SERVICE_WIN32_OWN_PROCESS,
                                  start_type,
                                  SERVICE_ERROR_NORMAL,
                                  bin_path.c_str(),
                                  nullptr,
                                  nullptr,
                                  nullptr,
                                  nullptr,
                                  nullptr,
                                  kServiceDisplayName)) {
            out_error = "ChangeServiceConfigW failed, err=" + std::to_string(GetLastError());
            CloseServiceHandle(svc);
            CloseServiceHandle(scm);
            return false;
        }
    } else {
        svc = CreateServiceW(scm,
                             kServiceName,
                             kServiceDisplayName,
                             SERVICE_ALL_ACCESS,
                             SERVICE_WIN32_OWN_PROCESS,
                             start_type,
                             SERVICE_ERROR_NORMAL,
                             bin_path.c_str(),
                             nullptr,
                             nullptr,
                             nullptr,
                             nullptr, // LocalSystem
                             nullptr);
        if (!svc) {
            out_error = "CreateServiceW failed, err=" + std::to_string(GetLastError());
            CloseServiceHandle(scm);
            return false;
        }
    }

    SERVICE_DESCRIPTIONW desc{};
    desc.lpDescription = const_cast<LPWSTR>(kServiceDescription);
    ChangeServiceConfig2W(svc, SERVICE_CONFIG_DESCRIPTION, &desc);

    // Auto-restart service on crash after 2 seconds.
    SC_ACTION actions[3] = {
        {SC_ACTION_RESTART, 2000},
        {SC_ACTION_RESTART, 5000},
        {SC_ACTION_RESTART, 10000},
    };
    SERVICE_FAILURE_ACTIONSW failure{};
    failure.dwResetPeriod = 86400;
    failure.cActions = 3;
    failure.lpsaActions = actions;
    ChangeServiceConfig2W(svc, SERVICE_CONFIG_FAILURE_ACTIONS, &failure);

    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    RegisterStartMenuAndAppPaths();
    return true;
}

bool UninstallWindowsService(std::string& out_error) {
    StopWindowsService(out_error);
    UnregisterStartMenuAndAppPaths();
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_ALL_ACCESS);
    if (!scm) {
        out_error = "OpenSCManager failed, err=" + std::to_string(GetLastError());
        return false;
    }
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, DELETE);
    if (!svc) {
        DWORD err = GetLastError();
        CloseServiceHandle(scm);
        if (err == ERROR_SERVICE_DOES_NOT_EXIST) {
            return true;
        }
        out_error = "OpenService failed, err=" + std::to_string(err);
        return false;
    }
    BOOL ok = DeleteService(svc);
    DWORD err = ok ? 0 : GetLastError();
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    if (!ok) {
        out_error = "DeleteService failed, err=" + std::to_string(err);
        return false;
    }
    return true;
}

bool StartWindowsService(std::string& out_error) {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) {
        out_error = "OpenSCManager failed, err=" + std::to_string(GetLastError());
        return false;
    }
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_START | SERVICE_QUERY_STATUS);
    if (!svc) {
        out_error = "OpenService failed, err=" + std::to_string(GetLastError());
        CloseServiceHandle(scm);
        return false;
    }
    BOOL ok = StartServiceW(svc, 0, nullptr);
    DWORD err = ok ? 0 : GetLastError();
    if (!ok && err != ERROR_SERVICE_ALREADY_RUNNING) {
        out_error = "StartServiceW failed, err=" + std::to_string(err);
        CloseServiceHandle(svc);
        CloseServiceHandle(scm);
        return false;
    }

    // Wait briefly until running.
    for (int i = 0; i < 30; ++i) {
        SERVICE_STATUS_PROCESS ssp{};
        DWORD needed = 0;
        if (QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &needed)) {
            if (ssp.dwCurrentState == SERVICE_RUNNING) {
                break;
            }
        }
        Sleep(150);
    }

    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    return true;
}

bool StopWindowsService(std::string& out_error) {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) {
        out_error = "OpenSCManager failed, err=" + std::to_string(GetLastError());
        return false;
    }
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_STOP | SERVICE_QUERY_STATUS);
    if (!svc) {
        CloseServiceHandle(scm);
        return true;
    }

    SERVICE_STATUS status{};
    ControlService(svc, SERVICE_CONTROL_STOP, &status);

    for (int i = 0; i < 40; ++i) {
        SERVICE_STATUS_PROCESS ssp{};
        DWORD needed = 0;
        if (QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &needed)) {
            if (ssp.dwCurrentState == SERVICE_STOPPED) {
                break;
            }
        }
        Sleep(150);
    }

    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    return true;
}

bool IsWindowsServiceInstalled() {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) return false;
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_QUERY_STATUS);
    const bool exists = (svc != nullptr);
    if (svc) CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    return exists;
}

bool IsWindowsServiceRunning() {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) return false;
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_QUERY_STATUS);
    if (!svc) {
        CloseServiceHandle(scm);
        return false;
    }
    SERVICE_STATUS_PROCESS ssp{};
    DWORD needed = 0;
    bool running = false;
    if (QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, reinterpret_cast<LPBYTE>(&ssp), sizeof(ssp), &needed)) {
        running = (ssp.dwCurrentState == SERVICE_RUNNING || ssp.dwCurrentState == SERVICE_START_PENDING);
    }
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    return running;
}

bool QueryWindowsServiceAutoStart(bool& out_auto_start) {
    out_auto_start = false;
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) return false;
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_QUERY_CONFIG);
    if (!svc) {
        CloseServiceHandle(scm);
        return false;
    }
    DWORD needed = 0;
    QueryServiceConfigW(svc, nullptr, 0, &needed);
    bool ok = false;
    if (needed > 0) {
        std::vector<uint8_t> buf(needed);
        auto* cfg = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(buf.data());
        if (QueryServiceConfigW(svc, cfg, needed, &needed)) {
            out_auto_start = (cfg->dwStartType == SERVICE_AUTO_START);
            ok = true;
        }
    }
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    return ok;
}

bool SetWindowsServiceAutoStart(bool auto_start, std::string& out_error) {
    SC_HANDLE scm = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!scm) {
        out_error = "OpenSCManager failed, err=" + std::to_string(GetLastError());
        return false;
    }
    SC_HANDLE svc = OpenServiceW(scm, kServiceName, SERVICE_CHANGE_CONFIG);
    if (!svc) {
        out_error = "OpenService failed, err=" + std::to_string(GetLastError());
        CloseServiceHandle(scm);
        return false;
    }
    const DWORD start_type = auto_start ? SERVICE_AUTO_START : SERVICE_DEMAND_START;
    BOOL ok = ChangeServiceConfigW(svc,
                                   SERVICE_NO_CHANGE,
                                   start_type,
                                   SERVICE_NO_CHANGE,
                                   nullptr,
                                   nullptr,
                                   nullptr,
                                   nullptr,
                                   nullptr,
                                   nullptr,
                                   nullptr);
    DWORD err = ok ? 0 : GetLastError();
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    if (!ok) {
        out_error = "ChangeServiceConfigW failed, err=" + std::to_string(err);
        return false;
    }
    return true;
}

} // namespace nn::win
