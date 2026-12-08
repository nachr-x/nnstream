#pragma once

#include <cstdint>
#include <string>

#include <windows.h>

namespace nn::win {

inline constexpr wchar_t kServiceName[] = L"nnStreamService";
inline constexpr wchar_t kServiceDisplayName[] = L"nnStream Streaming Host";
inline constexpr wchar_t kServiceDescription[] =
    L"Ultra-low-latency LAN game streaming host service for nnStream (supports Lock Screen and UAC).";

inline constexpr wchar_t kControlPipeName[] = L"\\\\.\\pipe\\nnStreamService";
inline constexpr wchar_t kStatusMapName[] = L"Global\\nnStreamHostStatus";
inline constexpr wchar_t kWorkerStopEventName[] = L"Global\\nnStreamWorkerStop";
inline constexpr wchar_t kWorkerRestoreDisplayEventName[] = L"Global\\nnStreamRestoreDisplay";
inline constexpr wchar_t kWorkerRestoreAudioEventName[] = L"Global\\nnStreamRestoreAudio";
inline constexpr wchar_t kTrayMutexName[] = L"Local\\nnStreamTrayMutex";

inline constexpr uint32_t kStatusMagic = 0x53534E4Eu; // 'NNSS'
inline constexpr uint32_t kStatusVersion = 1;

struct HostStatusSnapshot {
    uint32_t magic;
    uint32_t version;
    uint32_t worker_pid;
    uint32_t bitrate_kbps;
    uint64_t heartbeat_ms;
    uint16_t width;
    uint16_t height;
    uint16_t fps;
    uint16_t control_port;
    uint16_t media_port;
    uint8_t client_connected;
    uint8_t streaming;
    uint8_t has_vdd;
    uint8_t has_vigem;
    uint8_t hdr_active;
    uint8_t vdd_warm_standby;
    uint8_t has_virtual_audio;
    uint8_t audio_routed;
    char client_ip[64];
    char local_ip[64];
};

// Path helpers
std::wstring GetExecutablePath();
std::wstring GetExecutableDir();
std::wstring GetLogFilePath(const wchar_t* filename);

// Redirects C/C++ stdout & stderr to a shared-read log file (rotates if > 4MB).
bool RedirectStandardStreamsToLog(const std::wstring& log_path, bool truncate_if_large = true);

// Appends a single timestamped line to a shared log file (safe across restarts).
void AppendLogLine(const std::wstring& log_path, const std::string& line);

// Queries primary LAN IPv4 address (e.g. "192.168.1.100").
std::string QueryLocalIpv4();

// Switches the calling thread to the active input desktop (Default or Winlogon for Lock Screen / UAC).
// Returns true if the thread is now attached to the active input desktop.
bool SyncThreadToInputDesktop();

// Creates a SECURITY_ATTRIBUTES from an SDDL string (caller must LocalFree sa.lpSecurityDescriptor).
bool CreateSecurityAttributesFromSddl(const wchar_t* sddl, SECURITY_ATTRIBUTES& out_sa);

// Shared-memory writer (owned by --worker).
class StatusSharedMemWriter {
public:
    StatusSharedMemWriter() = default;
    ~StatusSharedMemWriter();

    bool Initialize();
    void Update(const HostStatusSnapshot& snap);
    void Shutdown();

private:
    HANDLE mapping_ = nullptr;
    HostStatusSnapshot* view_ = nullptr;
};

// Shared-memory reader (used by --tray).
bool ReadHostStatusSnapshot(HostStatusSnapshot& out_snap);

// Synchronous client helper for talking to --service over kControlPipeName.
bool SendServicePipeCommand(const std::string& command, std::string& out_reply, uint32_t timeout_ms = 3000);

} // namespace nn::win
