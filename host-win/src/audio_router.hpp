#pragma once

#include <mutex>
#include <string>

namespace nn::win {

// Routes Windows default audio playback to an existing virtual audio sink
// (e.g. Steam Streaming Speakers, VB-CABLE) for host-mute or headless/exclusive-VDD fallback,
// with crash-safe persistent state recovery (%ProgramData%\nnStream\audio_restore.state).
class AudioRouter {
public:
    AudioRouter() = default;
    ~AudioRouter();

    AudioRouter(const AudioRouter&) = delete;
    AudioRouter& operator=(const AudioRouter&) = delete;

    // Restores original default audio endpoints if a previous worker exited unexpectedly
    // while routing was active. Safe to call on startup before streaming begins.
    void RecoverFromCrashState();

    // True if at least one active, non-microphone virtual render endpoint is available.
    bool HasVirtualAudioDevice() const;

    // True if this router currently holds an active override awaiting restore.
    bool IsAudioRouted() const;

    // Applies routing policy for an active stream:
    // - If mute_host == true: routes default audio to best available virtual sink (if different).
    // - If mute_host == false && allow_headless_fallback == true: only routes if Windows currently
    //   has no active default render endpoint (e.g. headless VM or exclusive VDD disabled HDMI audio).
    // Sets out_target_device_id to the chosen virtual sink ID when targeting it, or empty to follow default.
    // Returns true if routing succeeded or was not needed; false if routing was requested but unavailable/failed.
    bool ApplyForStream(bool mute_host, bool allow_headless_fallback, std::wstring& out_target_device_id);

    // Called dynamically if AudioCapture discovers there is no default render endpoint mid-stream.
    bool TryActivateHeadlessFallback(std::wstring& out_target_device_id);

    // Immediately restores original default audio endpoints captured before routing and clears state file.
    void RestoreOriginalDefault();

    // Utility: locates local Steam Streaming Speakers INF on disk (without bundling any Valve binaries).
    static std::wstring FindLocalSteamAudioInf();

    // Utility: returns true if %ProgramData%\nnStream\audio_restore.state exists on disk.
    static bool HasPersistedRestoreState();

private:
    struct SavedDefaults {
        std::wstring console_id;
        std::wstring multimedia_id;
        std::wstring communications_id;
        std::wstring routed_target_id;
    };

    struct UserAudioOverrides {
        bool disable_auto_routing = false;
        std::wstring preferred_virtual_device;
    };

    struct EndpointInfo {
        std::wstring id;
        std::wstring friendly_name;
        std::wstring interface_name;
        std::wstring parent_pnp_id;
        int virtual_score = 0;
    };

    static UserAudioOverrides LoadUserOverrides();
    static bool FindBestVirtualEndpoint(const UserAudioOverrides& overrides, EndpointInfo& out_ep);
    static bool QueryDefaultEndpointId(int role, std::wstring& out_id);
    static bool IsEndpointActive(const std::wstring& device_id);
    static bool SetDefaultEndpointAllRoles(const std::wstring& device_id);
    static bool SetDefaultEndpointForRole(const std::wstring& device_id, int role);
    static std::wstring RestoreStateFilePath();
    static bool PersistRestoreState(const SavedDefaults& saved);
    static bool LoadRestoreState(SavedDefaults& out_saved);
    static void DeleteRestoreStateFile();

    bool RouteToVirtualLocked(const EndpointInfo& target, std::wstring& out_target_device_id);
    void RestoreOriginalDefaultLocked();

    mutable std::mutex mutex_;
    bool routed_ = false;
    bool routed_for_headless_fallback_ = false;
    SavedDefaults saved_{};
};

} // namespace nn::win
