#include "video_encoder.hpp"
#include "audio_capture.hpp"
#include "audio_router.hpp"
#include "clipboard_sync.hpp"
#include "display_manager.hpp"
#include "dxgi_capture.hpp"
#include "host_ipc.hpp"
#include "input_injector.hpp"
#include "net_server.hpp"
#include "nnstream/protocol.hpp"
#include "nnstream/video_packetizer.hpp"
#include "nnstream_version.h"
#include "service_host.hpp"
#include "tray_app.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <deque>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <windows.h>
#include <reason.h>
#include <avrt.h>
#include <mmsystem.h>
#include <shellapi.h>

namespace {

constexpr uint64_t kVirtualDisplayIdleGraceMs = 5ULL * 60ULL * 1000ULL; // 5 minutes keep-warm grace period

std::atomic<bool> g_quit{false};

void SignalHandler(int) {
    g_quit = true;
}

uint64_t NowMicros() {
    using namespace std::chrono;
    return static_cast<uint64_t>(duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
}

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

// Hybrid deadline waiter for paced UDP transmission:
// Sleeps via high-resolution waitable timer (falling back to standard waitable timer on older Windows)
// for multi-millisecond gaps, then spin-waits only the short sub-millisecond tail for microsecond accuracy.
class HybridDeadlineWaiter {
public:
    HybridDeadlineWaiter() {
        timer_ = CreateWaitableTimerExW(
            nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
        if (timer_) {
            high_res_ = true;
        } else {
            timer_ = CreateWaitableTimerW(nullptr, FALSE, nullptr);
            high_res_ = false;
        }
    }

    ~HybridDeadlineWaiter() {
        if (timer_) {
            CloseHandle(timer_);
        }
    }

    HybridDeadlineWaiter(const HybridDeadlineWaiter&) = delete;
    HybridDeadlineWaiter& operator=(const HybridDeadlineWaiter&) = delete;

    void WaitUntil(std::chrono::steady_clock::time_point target, const std::atomic<bool>& running) {
        using namespace std::chrono;
        const int64_t sleep_margin_us = high_res_ ? 400 : 1200;
        const int64_t min_sleep_us = high_res_ ? 1000 : 2200;
        while (running.load(std::memory_order_relaxed)) {
            const auto now = steady_clock::now();
            if (now >= target) {
                return;
            }
            const int64_t rem_us = duration_cast<microseconds>(target - now).count();
            if (timer_ && rem_us >= min_sleep_us) {
                const int64_t wait_us = rem_us - sleep_margin_us;
                LARGE_INTEGER due{};
                due.QuadPart = -wait_us * 10LL; // Relative 100ns units
                if (SetWaitableTimer(timer_, &due, 0, nullptr, nullptr, FALSE)) {
                    WaitForSingleObject(timer_, INFINITE);
                    continue;
                }
            }
            while (running.load(std::memory_order_relaxed) && steady_clock::now() < target) {
                _mm_pause();
            }
            return;
        }
    }

private:
    HANDLE timer_ = nullptr;
    bool high_res_ = false;
};

struct SendJob {
    uint32_t frame_id = 0;
    nn::win::EncodedFrame encoded;
    nn::proto::StreamConfig cfg{};
    uint16_t host_encode_10us = 0;
};

// Boost host process CPU + WDDM GPU scheduling priority (OBS / Sunshine pattern) so capture,
// HDR conversion, encoding, and audio stay responsive even when a game saturates GPU 3D near 100%.
void BoostHostProcessPriorities() {
    const BOOL cpu_ok = SetPriorityClass(GetCurrentProcess(), HIGH_PRIORITY_CLASS);

    using D3DKMTSetProcessSchedulingPriorityClassFn = LONG(WINAPI*)(HANDLE, int);
    constexpr int kGpuPrioHigh = 4;     // D3DKMT_SCHEDULINGPRIORITYCLASS_HIGH
    constexpr int kGpuPrioRealtime = 5; // D3DKMT_SCHEDULINGPRIORITYCLASS_REALTIME
    const char* gpu_class = "default";
    if (HMODULE gdi32 = GetModuleHandleW(L"gdi32.dll")) {
        auto set_gpu_prio = reinterpret_cast<D3DKMTSetProcessSchedulingPriorityClassFn>(
            GetProcAddress(gdi32, "D3DKMTSetProcessSchedulingPriorityClass"));
        if (set_gpu_prio) {
            if (set_gpu_prio(GetCurrentProcess(), kGpuPrioRealtime) == 0) {
                gpu_class = "REALTIME";
            } else if (set_gpu_prio(GetCurrentProcess(), kGpuPrioHigh) == 0) {
                gpu_class = "HIGH";
            }
        }
    }
    std::cout << "[Host] Process priority boosted: cpu=" << (cpu_ok ? "HIGH" : "default")
              << " wddm_gpu=" << gpu_class << "\n";
}

class HostApp {
public:
    bool Start() {
        timeBeginPeriod(1);
        BoostHostProcessPriorities();
        nn::win::SyncThreadToInputDesktop();
        audio_router_.RecoverFromCrashState();

        status_writer_.Initialize();
        local_ip_ = nn::win::QueryLocalIpv4();

        injector_ = nn::win::CreateDefaultInputInjector();
        injector_->Initialize([this](const nn::proto::GamepadRumble& rumble) {
            server_.SendGamepadRumble(rumble);
        });

        const auto gpu_info = nn::win::DxgiCapture::QueryPrimaryGpuAdapter();
        std::string detected_gpu_label;
        if (!gpu_info.name.empty()) {
            if (gpu_info.vendor_id == 0x1002u) {
                detected_gpu_label = gpu_info.name + " (AMF)";
            } else if (gpu_info.vendor_id == 0x8086u) {
                detected_gpu_label = gpu_info.name + " (QSV)";
            } else if (gpu_info.vendor_id == 0x10DEu) {
                detected_gpu_label = gpu_info.name + " (NVENC)";
            } else {
                detected_gpu_label = gpu_info.name;
            }
        } else {
            detected_gpu_label = "Hardware GPU";
        }

        nn::proto::ServerHello hello{};
        hello.protocol_version = nn::proto::kProtocolVersion;
        hello.server_udp_port = nn::proto::kDefaultMediaPort;
        has_virtual_audio_ = audio_router_.HasVirtualAudioDevice();
        hello.capabilities = nn::proto::kCapClipboardText | nn::proto::kCapPowerControl |
                             (has_virtual_audio_.load() ? nn::proto::kCapVirtualAudio : 0u);
        hello.has_virtual_display_driver = display_mgr_.HasVirtualDisplayDriver() ? 1 : 0;
        hello.has_vigem_driver = injector_->HasGamepadDriver() ? 1 : 0;
        std::snprintf(hello.gpu_name, sizeof(hello.gpu_name), "%s", detected_gpu_label.c_str());
        std::cout << "[Host] Primary GPU reported to clients: " << hello.gpu_name << "\n";
        has_vdd_ = hello.has_virtual_display_driver != 0;
        has_vigem_ = hello.has_vigem_driver != 0;

        nn::win::ServerCallbacks cbs{};
        cbs.on_start_stream = [this](const nn::proto::StreamConfig& cfg) { StartStream(cfg); };
        cbs.on_stop_stream = [this](bool force_restore) {
            StopStream(force_restore ? DisplayStopAction::ImmediateRestore : DisplayStopAction::UseConfigPolicy);
        };
        cbs.on_update_config = [this](const nn::proto::StreamConfig& cfg) { UpdateConfig(cfg); };
        cbs.on_request_idr = [this](const char* source) { RequestIdrFromClient(source); };
        cbs.on_mouse_abs = [this](const auto& p) {
            ++stat_mouse_abs_;
            injector_->InjectMouseAbs(p);
        };
        cbs.on_mouse_rel = [this](const auto& p) {
            ++stat_mouse_rel_;
            injector_->InjectMouseRel(p);
        };
        cbs.on_mouse_btn = [this](const auto& p) {
            ++stat_mouse_btn_;
            injector_->InjectMouseButton(p);
        };
        cbs.on_mouse_wheel = [this](const auto& p) { injector_->InjectMouseWheel(p); };
        cbs.on_key = [this](const auto& p) {
            ++stat_keys_;
            injector_->InjectKey(p);
        };
        cbs.on_gamepad = [this](const auto& p) { injector_->InjectGamepad(p); };
        cbs.on_clipboard_text = [this](const std::string& text) { clipboard_sync_.ApplyRemoteText(text); };
        cbs.on_power_action = [this](const nn::proto::PowerActionRequest& req) { return HandlePowerAction(req); };

        if (!clipboard_sync_.Start([this](const std::string& text) { server_.SendClipboardText(text); })) {
            std::cerr << "[Host] Warning: ClipboardSync listener failed to initialize; plain-text clipboard sync disabled.\n";
        }

        std::string err;
        if (!server_.Start(nn::proto::kDefaultControlPort, nn::proto::kDefaultMediaPort, hello, std::move(cbs), err)) {
            clipboard_sync_.Stop();
            std::cerr << "[Host] Failed to start NetServer: " << err << "\n";
            return false;
        }

        PublishStatus();

        std::cout << "[nnstream-host] Listening on TCP " << nn::proto::kDefaultControlPort
                  << " / UDP " << nn::proto::kDefaultMediaPort << " (LAN IP: " << local_ip_ << ")\n"
                  << "  Virtual Display Driver detected: " << (hello.has_virtual_display_driver ? "YES" : "NO") << "\n"
                  << "  Virtual Audio Sink detected:     " << (has_virtual_audio_.load() ? "YES" : "NO") << "\n"
                  << "  ViGEmBus Xbox Gamepad Driver:    " << (hello.has_vigem_driver ? "YES" : "NO") << "\n";
        return true;
    }

    void PublishStatus() {
        nn::win::HostStatusSnapshot snap{};
        snap.worker_pid = GetCurrentProcessId();
        snap.control_port = nn::proto::kDefaultControlPort;
        snap.media_port = nn::proto::kDefaultMediaPort;
        snap.client_connected = server_.HasConnectedClient() ? 1 : 0;
        snap.streaming = streaming_.load() ? 1 : 0;
        snap.has_vdd = has_vdd_ ? 1 : 0;
        snap.has_vigem = has_vigem_ ? 1 : 0;
        snap.hdr_active = active_hdr_.load() ? 1 : 0;
        snap.vdd_warm_standby = (!streaming_.load() && display_mgr_.HasPendingVirtualDisplay()) ? 1 : 0;
        snap.has_virtual_audio = has_virtual_audio_.load() ? 1 : 0;
        snap.audio_routed = audio_router_.IsAudioRouted() ? 1 : 0;
        {
            std::lock_guard<std::mutex> lock(cfg_mutex_);
            snap.width = active_width_.load();
            snap.height = active_height_.load();
            snap.fps = active_cfg_.fps;
            snap.bitrate_kbps = active_cfg_.bitrate_kbps;
        }
        const std::string cip = server_.ConnectedClientIp();
        std::snprintf(snap.client_ip, sizeof(snap.client_ip), "%s", cip.c_str());
        std::snprintf(snap.local_ip, sizeof(snap.local_ip), "%s", local_ip_.c_str());
        status_writer_.Update(snap);
    }

    void RefreshLocalIpIfNeeded() {
        if (local_ip_.empty() || local_ip_ == "127.0.0.1") {
            local_ip_ = nn::win::QueryLocalIpv4();
        }
    }

    void RefreshVirtualAudioPresence() {
        const bool detected = audio_router_.HasVirtualAudioDevice();
        if (detected != has_virtual_audio_.exchange(detected)) {
            const uint32_t caps = nn::proto::kCapClipboardText | nn::proto::kCapPowerControl |
                                  (detected ? nn::proto::kCapVirtualAudio : 0u);
            server_.UpdateServerCapabilities(caps);
            std::cout << "[Host] Virtual Audio Sink presence changed: " << (detected ? "YES" : "NO") << "\n";
        }
    }

    void RestoreAudioNow() {
        std::cout << "[Host] Manual default audio restore requested; restoring original default audio endpoint...\n";
        audio_router_.RestoreOriginalDefault();
        if (streaming_.load()) {
            audio_capture_.SetTargetDevice(L"");
        }
        PublishStatus();
    }

    void Stop() {
        StopStream(DisplayStopAction::ImmediateRestore);
        server_.Stop();
        clipboard_sync_.Stop();
        if (injector_) {
            injector_->Shutdown();
        }
        status_writer_.Shutdown();
        timeEndPeriod(1);
    }

    void TickIdleDisplayRestore() {
        if (streaming_.load()) {
            return;
        }
        const uint64_t deadline = vdd_restore_deadline_ms_.load();
        if (deadline != 0 && GetTickCount64() >= deadline) {
            if (vdd_restore_deadline_ms_.exchange(0) != 0 && !streaming_.load()) {
                std::cout << "[Host] Virtual display 5-minute idle grace expired; restoring original display topology...\n";
                nn::win::SyncThreadToInputDesktop();
                display_mgr_.RestoreOriginalTopology();
                PublishStatus();
            }
        }
    }

    void RestoreDisplayNowIfIdle() {
        if (streaming_.load()) {
            std::cout << "[Host] Ignoring manual display restore while stream is active.\n";
            return;
        }
        vdd_restore_deadline_ms_ = 0;
        if (display_mgr_.HasPendingVirtualDisplay()) {
            std::cout << "[Host] Manual display restore requested; restoring original display topology...\n";
            nn::win::SyncThreadToInputDesktop();
            display_mgr_.RestoreOriginalTopology();
            PublishStatus();
        }
    }

private:
    void RequestIdrFromClient(const char* source) {
        const uint64_t now_us = NowMicros();
        uint64_t prev_us = last_idr_request_us_.load();
        // 80ms guard deduplicates paired UDP+TCP IDR feedback (<2ms apart) without swallowing
        // genuine new loss requests right after a fast LAN recovery.
        if (now_us < prev_us + 80000ULL) {
            return;
        }
        if (last_idr_request_us_.compare_exchange_strong(prev_us, now_us)) {
            force_idr_ = true;
            std::cout << "[Stream] IDR requested by client (source=" << (source ? source : "unknown") << ")\n";
        }
    }

    enum class DisplayStopAction {
        KeepForReconnect,
        UseConfigPolicy,
        ImmediateRestore,
    };

    void StartStream(const nn::proto::StreamConfig& cfg) {
        // Cancel any pending idle display teardown so we reuse the warm virtual display instantaneously.
        vdd_restore_deadline_ms_ = 0;
        StopStream(DisplayStopAction::KeepForReconnect);
        {
            std::lock_guard<std::mutex> lock(cfg_mutex_);
            active_cfg_ = cfg;
        }
        active_width_ = cfg.width;
        active_height_ = cfg.height;
        active_hdr_ = (cfg.flags & nn::proto::kConfigHdrEnabled) != 0;
        keep_vdd_on_disconnect_ = (cfg.flags & nn::proto::kConfigKeepVirtualDisplayOnDisconnect) != 0;
        streaming_ = true;
        last_idr_request_us_ = 0;
        force_idr_ = true;
        PublishStatus();
        const bool clip_enabled =
            ((cfg.flags & nn::proto::kConfigClipboardSyncEnabled) != 0) && server_.ClientSupportsClipboardText();
        clipboard_sync_.SetEnabled(clip_enabled);
        stream_thread_ = std::thread(&HostApp::StreamLoop, this);
    }

    void StopStream(DisplayStopAction display_action = DisplayStopAction::UseConfigPolicy) {
        streaming_ = false;
        active_hdr_ = false;
        clipboard_sync_.SetEnabled(false);
        audio_capture_.Stop();
        if (injector_) {
            nn::win::SyncThreadToInputDesktop();
            injector_->ReleaseAllKeys();
        }
        if (stream_thread_.joinable()) {
            stream_thread_.join();
        }
        // Always stop audio capture again after StreamLoop exits (guards against race during startup)
        // and immediately restore host default audio on disconnect (never wait for 5-min VDD grace).
        audio_capture_.Stop();
        if (display_action != DisplayStopAction::KeepForReconnect) {
            audio_router_.RestoreOriginalDefault();
        }
        if (display_action == DisplayStopAction::ImmediateRestore) {
            vdd_restore_deadline_ms_ = 0;
            if (display_mgr_.HasPendingVirtualDisplay()) {
                std::cout << "[Host] Immediate display restore requested; restoring original display topology...\n";
                nn::win::SyncThreadToInputDesktop();
                display_mgr_.RestoreOriginalTopology();
            }
        } else if (display_action == DisplayStopAction::UseConfigPolicy &&
                   display_mgr_.HasPendingVirtualDisplay()) {
            if (keep_vdd_on_disconnect_.load()) {
                // Optional warm standby: keep Zako HDR warm for 5 minutes so rapid reconnect skips hotplug churn.
                if (vdd_restore_deadline_ms_.load() == 0) {
                    std::cout << "[Host] Keeping virtual display warm for 5 minutes before auto-restoring original topology.\n";
                }
                vdd_restore_deadline_ms_ = GetTickCount64() + kVirtualDisplayIdleGraceMs;
            } else {
                vdd_restore_deadline_ms_ = 0;
                std::cout << "[Host] Stream ended; restoring original display topology immediately...\n";
                nn::win::SyncThreadToInputDesktop();
                display_mgr_.RestoreOriginalTopology();
            }
        }
        PublishStatus();
    }

    void UpdateConfig(const nn::proto::StreamConfig& cfg) {
        bool audio_enabled_changed = false;
        bool mute_host_changed = false;
        bool want_audio = false;
        bool want_mute_host = false;
        {
            std::lock_guard<std::mutex> lock(cfg_mutex_);
            const bool resolution_or_fps_changed =
                (cfg.width != active_cfg_.width || cfg.height != active_cfg_.height || cfg.fps != active_cfg_.fps ||
                 cfg.codec != active_cfg_.codec);
            const bool bitrate_changed = (cfg.bitrate_kbps != active_cfg_.bitrate_kbps);
            const bool prev_audio = (active_cfg_.flags & nn::proto::kConfigAudioEnabled) != 0;
            const bool prev_mute = (active_cfg_.flags & nn::proto::kConfigMuteHostAudio) != 0;
            want_audio = (cfg.flags & nn::proto::kConfigAudioEnabled) != 0;
            want_mute_host = (cfg.flags & nn::proto::kConfigMuteHostAudio) != 0;
            audio_enabled_changed = (want_audio != prev_audio);
            mute_host_changed = (want_mute_host != prev_mute);
            active_cfg_ = cfg;
            keep_vdd_on_disconnect_ = (cfg.flags & nn::proto::kConfigKeepVirtualDisplayOnDisconnect) != 0;
            if (resolution_or_fps_changed) {
                need_pipeline_reinit_ = true;
            } else if (bitrate_changed) {
                pending_bitrate_kbps_ = cfg.bitrate_kbps;
            }
        }
        if (streaming_.load() && (audio_enabled_changed || mute_host_changed)) {
            if (!want_audio) {
                audio_capture_.Stop();
                audio_router_.RestoreOriginalDefault();
            } else {
                std::wstring target_audio_id;
                audio_router_.ApplyForStream(want_mute_host, /*allow_headless_fallback=*/true, target_audio_id);
                if (audio_enabled_changed) {
                    StartAudioCapture(target_audio_id);
                } else {
                    audio_capture_.SetTargetDevice(target_audio_id);
                }
            }
            PublishStatus();
        }
        const bool clip_enabled =
            ((cfg.flags & nn::proto::kConfigClipboardSyncEnabled) != 0) && server_.ClientSupportsClipboardText();
        clipboard_sync_.SetEnabled(clip_enabled);
    }

    void StartAudioCapture(const std::wstring& target_audio_id) {
        audio_capture_.Start(
            [this](const uint8_t* data, size_t len) { server_.SendUdpToClient(data, len); },
            target_audio_id,
            [this]() -> std::wstring {
                std::wstring fallback_id;
                if (audio_router_.TryActivateHeadlessFallback(fallback_id)) {
                    PublishStatus();
                    return fallback_id;
                }
                return {};
            });
    }

    nn::proto::PowerActionResponse HandlePowerAction(const nn::proto::PowerActionRequest& req) {
        nn::proto::PowerActionResponse resp{};
        const auto action = static_cast<nn::proto::PowerActionType>(req.action);
        if (action != nn::proto::PowerActionType::Shutdown &&
            action != nn::proto::PowerActionType::Restart) {
            resp.accepted = 0;
            resp.error_code = ERROR_NOT_SUPPORTED;
            return resp;
        }

        // Restore physical display topology before initiating power action so Windows never persists a virtual-only layout.
        StopStream(DisplayStopAction::ImmediateRestore);

        HANDLE token = nullptr;
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &token)) {
            const DWORD err = GetLastError();
            std::cerr << "[Host] OpenProcessToken for SE_SHUTDOWN_NAME failed: err=" << err << "\n";
            resp.accepted = 0;
            resp.error_code = err;
            return resp;
        }

        TOKEN_PRIVILEGES tp{};
        if (!LookupPrivilegeValueW(nullptr, SE_SHUTDOWN_NAME, &tp.Privileges[0].Luid)) {
            const DWORD err = GetLastError();
            CloseHandle(token);
            std::cerr << "[Host] LookupPrivilegeValueW(SE_SHUTDOWN_NAME) failed: err=" << err << "\n";
            resp.accepted = 0;
            resp.error_code = err;
            return resp;
        }

        tp.PrivilegeCount = 1;
        tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
        const BOOL adj_ok = AdjustTokenPrivileges(token, FALSE, &tp, sizeof(tp), nullptr, nullptr);
        const DWORD adj_err = GetLastError();
        CloseHandle(token);
        if (!adj_ok || adj_err != ERROR_SUCCESS) {
            const DWORD err = (adj_err != ERROR_SUCCESS) ? adj_err : ERROR_PRIVILEGE_NOT_HELD;
            std::cerr << "[Host] AdjustTokenPrivileges(SE_SHUTDOWN_NAME) failed: err=" << err << "\n";
            resp.accepted = 0;
            resp.error_code = err;
            return resp;
        }

        const bool is_restart = (action == nn::proto::PowerActionType::Restart);
        const bool force = (req.flags & nn::proto::kPowerFlagForce) != 0;
        // Omit SHUTDOWN_HYBRID on shutdown so Wake-on-LAN remains functional on full S5 power-off.
        DWORD flags = is_restart ? SHUTDOWN_RESTART : SHUTDOWN_POWEROFF;
        if (force) {
            flags |= SHUTDOWN_FORCE_OTHERS | SHUTDOWN_FORCE_SELF;
        }

        const DWORD rc = InitiateShutdownW(nullptr,
                                           nullptr,
                                           1,
                                           flags,
                                           SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_MINOR_OTHER | SHTDN_REASON_FLAG_PLANNED);
        const char* action_name = is_restart ? "restart" : "shutdown";
        if (rc == ERROR_SUCCESS) {
            std::cout << "[Host] Remote " << action_name << " initiated (force=" << (force ? 1 : 0) << ")\n";
            resp.accepted = 1;
            resp.error_code = 0;
        } else {
            std::cerr << "[Host] InitiateShutdownW(" << action_name << ") failed: err=" << rc << "\n";
            resp.accepted = 0;
            resp.error_code = rc;
        }
        return resp;
    }

    void StreamLoop() {
        DWORD task_idx = 0;
        HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_idx);
        if (mmcss) {
            AvSetMmThreadPriority(mmcss, AVRT_PRIORITY_HIGH);
        }

        // Attach to the active input desktop (supports Default desktop, Winlogon Lock Screen, and UAC prompts).
        nn::win::SyncThreadToInputDesktop();

        nn::proto::StreamConfig cfg{};
        {
            std::lock_guard<std::mutex> lock(cfg_mutex_);
            cfg = active_cfg_;
        }

        const bool want_vdd = (cfg.flags & nn::proto::kConfigUseVirtualDisplay) != 0;
        const bool want_hdr = (cfg.flags & nn::proto::kConfigHdrEnabled) != 0 &&
                              cfg.codec == static_cast<uint8_t>(nn::proto::CodecType::Hevc10BitHdr);
        const bool local_cursor = (cfg.flags & nn::proto::kConfigLocalCursorEnabled) != 0;

        std::string err;
        if (want_vdd) {
            nn::win::DisplayModeRequest dreq{};
            dreq.width = cfg.width;
            dreq.height = cfg.height;
            dreq.fps = cfg.fps;
            dreq.exclusive_virtual_display = true;
            dreq.enable_hdr = want_hdr;
            if (!display_mgr_.ApplyStreamDisplay(dreq, err)) {
                std::cerr << "[Stream] DisplayManager warning: " << err << "\n";
            }
        } else if (display_mgr_.HasPendingVirtualDisplay()) {
            std::cout << "[Stream] Virtual display disabled for this session; restoring original display topology...\n";
            display_mgr_.RestoreOriginalTopology();
        }

        // Apply audio routing AFTER display topology switch so exclusive VDD disabling HDMI audio
        // cleanly triggers headless virtual-sink fallback without race conditions.
        {
            std::lock_guard<std::mutex> lock(cfg_mutex_);
            cfg = active_cfg_;
        }
        const bool want_audio = (cfg.flags & nn::proto::kConfigAudioEnabled) != 0;
        const bool want_mute_host = (cfg.flags & nn::proto::kConfigMuteHostAudio) != 0;
        if (streaming_.load() && want_audio) {
            std::wstring target_audio_id;
            audio_router_.ApplyForStream(want_mute_host, /*allow_headless_fallback=*/true, target_audio_id);
            PublishStatus();
            StartAudioCapture(target_audio_id);
        } else {
            audio_router_.RestoreOriginalDefault();
            PublishStatus();
        }

        nn::win::DxgiCapture capture;
        std::unique_ptr<nn::win::IVideoEncoder> encoder;
        uint32_t active_display_hz = cfg.fps;

        auto init_pipeline = [&]() -> bool {
            nn::win::SyncThreadToInputDesktop();
            if (encoder) {
                encoder->Shutdown();
                encoder.reset();
            }
            if (!capture.Initialize(display_mgr_.ActivePrimaryDeviceName(), want_hdr, err)) {
                std::cerr << "[Stream] DXGI init failed: " << err << "\n";
                return false;
            }
            if (injector_) {
                const RECT r = capture.DesktopRect();
                injector_->SetDisplayRect(r.left, r.top, r.right, r.bottom);
            }
            const uint32_t queried_hz = display_mgr_.QueryActivePrimaryRefreshHz();
            active_display_hz = queried_hz > 0 ? queried_hz : cfg.fps;
            nn::win::EncoderConfig ecfg{};
            ecfg.width = capture.Width();
            ecfg.height = capture.Height();
            ecfg.fps = cfg.fps;
            ecfg.bitrate_kbps = cfg.bitrate_kbps;
            ecfg.input_format = capture.Format();
            ecfg.hdr_10bit = want_hdr;
            ecfg.intra_refresh_frames = cfg.intra_refresh_frames;
            encoder = nn::win::CreateVideoEncoderForDevice(capture.Device(), err);
            if (!encoder) {
                std::cerr << "[Stream] Encoder selection failed: " << err << "\n";
                return false;
            }
            if (!encoder->Initialize(capture.Device(), ecfg, err)) {
                std::cerr << "[Stream] " << encoder->BackendName() << " init failed: " << err << "\n";
                return false;
            }
            active_width_ = static_cast<uint16_t>(ecfg.width);
            active_height_ = static_cast<uint16_t>(ecfg.height);
            active_hdr_ = encoder->IsHdr10();
            PublishStatus();

            std::cout << "[Stream] Pipeline active [" << encoder->BackendName() << "]: " << ecfg.width << "x"
                      << ecfg.height << "@" << ecfg.fps << "Hz (display=" << active_display_hz << "Hz"
                      << (active_display_hz > ecfg.fps + 1 ? ", pacer=ON" : ", pacer=OFF") << ") "
                      << (ecfg.bitrate_kbps / 1000) << "Mbps "
                      << (encoder->IsHdr10() ? "HEVC-10bit-HDR" : "HEVC-8bit-SDR") << "\n";

            nn::proto::DisplayColorInfo color_info{};
            color_info.sdr_white_nits = display_mgr_.QueryPrimarySdrWhiteNits();
            color_info.max_luminance_nits = 1000;
            color_info.hdr_active = encoder->IsHdr10() ? 1 : 0;
            server_.SendDisplayColorInfo(color_info);
            force_idr_ = true;
            return true;
        };

        if (!init_pipeline()) {
            streaming_ = false;
            if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
            return;
        }

        // Detect outgoing interface MTU once per stream session and combine with client MTU + bitrate policy.
        // LAN >= 60Mbps keeps full 1360B shard payload; WAN/VPN (< 60Mbps or tunnel MTU < 1500) shrinks to
        // guarantee zero IP fragmentation even behind router-hosted WireGuard / PPPoE / cellular tunnels.
        const uint32_t route_mtu = server_.QueryClientRouteMtu();
        const uint16_t initial_shard_payload =
            nn::net::ComputeEffectiveVideoShardPayload(route_mtu, cfg.client_mtu, cfg.bitrate_kbps);
        std::cout << "[Stream] Route MTU host=" << route_mtu << "B client=" << cfg.client_mtu
                  << "B -> video shard payload=" << initial_shard_payload << "B\n";

        // Dedicated async packetize + paced UDP sender thread so network pacing NEVER stalls DXGI/encoder!
        std::mutex send_mtx;
        std::condition_variable send_cv;
        std::deque<SendJob> send_queue;
        std::atomic<bool> sender_running{true};
        std::atomic<uint64_t> inflight_send_end_us{0};

        std::thread sender_thread([&, route_mtu]() {
            DWORD send_task_idx = 0;
            HANDLE send_mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &send_task_idx);
            if (send_mmcss) {
                AvSetMmThreadPriority(send_mmcss, AVRT_PRIORITY_HIGH);
            }
            nn::net::VideoPacketizer packetizer;
            HybridDeadlineWaiter deadline_waiter;

            while (sender_running.load()) {
                SendJob job;
                size_t queue_after_pop = 0;
                {
                    std::unique_lock<std::mutex> lk(send_mtx);
                    send_cv.wait(lk, [&]() { return !send_queue.empty() || !sender_running.load(); });
                    if (!sender_running.load() && send_queue.empty()) break;
                    job = std::move(send_queue.front());
                    send_queue.pop_front();
                    queue_after_pop = send_queue.size();
                }

                uint16_t flags = nn::proto::kVideoFlagNone;
                if (job.encoded.is_idr) flags |= nn::proto::kVideoFlagIdr;
                if (job.encoded.is_hdr) flags |= nn::proto::kVideoFlagHdr10;

                const uint16_t max_shard_payload = nn::net::ComputeEffectiveVideoShardPayload(
                    route_mtu, job.cfg.client_mtu, job.cfg.bitrate_kbps);

                auto packetized = packetizer.Packetize(
                    job.frame_id,
                    job.encoded.annexb_data.data(),
                    job.encoded.annexb_data.size(),
                    job.encoded.capture_ts_us,
                    flags,
                    job.encoded.is_hdr ? nn::proto::CodecType::Hevc10BitHdr : nn::proto::CodecType::Hevc8Bit,
                    job.cfg.fec_percent,
                    job.cfg.bitrate_kbps,
                    job.cfg.fps,
                    job.host_encode_10us,
                    max_shard_payload);

                const uint32_t interval_us = packetized.pacing_interval_us;
                // Anchor packet deadlines to pacing_origin so normal sends never drift, and re-anchor
                // if OS scheduling or sendto stalls by >2ms so we never fire a catch-up burst.
                const size_t batch_size = (interval_us >= 80u)
                    ? std::clamp<size_t>((1600u + interval_us - 1u) / interval_us, 1u, 5u)
                    : 1u;
                const auto frame_start = std::chrono::steady_clock::now();
                auto pacing_origin = frame_start;
                if (interval_us > 0 && packetized.datagrams.size() > 1) {
                    const uint64_t span_us = static_cast<uint64_t>(packetized.datagrams.size() - 1) * interval_us;
                    inflight_send_end_us.store(NowMicros() + span_us, std::memory_order_relaxed);
                } else {
                    inflight_send_end_us.store(0, std::memory_order_relaxed);
                }

                for (size_t i = 0; i < packetized.datagrams.size() && sender_running.load(); ++i) {
                    if (interval_us > 0 && i > 0 && (i % batch_size == 0)) {
                        const auto target_offset =
                            std::chrono::microseconds(static_cast<uint64_t>(i) * interval_us);
                        const auto deadline = pacing_origin + target_offset;
                        const auto now_tp = std::chrono::steady_clock::now();
                        if (now_tp > deadline + std::chrono::milliseconds(2)) {
                            pacing_origin = now_tp - target_offset;
                            const uint64_t rem_pkts = packetized.datagrams.size() - 1 - i;
                            inflight_send_end_us.store(NowMicros() + rem_pkts * interval_us,
                                                       std::memory_order_relaxed);
                        } else {
                            deadline_waiter.WaitUntil(deadline, sender_running);
                            if (!sender_running.load()) break;
                        }
                    }
                    server_.SendUdpToClient(packetized.datagrams[i].bytes.data(),
                                            packetized.datagrams[i].bytes.size());
                }
                inflight_send_end_us.store(0, std::memory_order_relaxed);

                if (job.encoded.is_idr) {
                    ++stat_idr_sent_;
                    const double send_ms =
                        std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - frame_start).count();
                    std::cout << "[Stream] IDR sent: frame_id=" << job.frame_id
                              << " bytes=" << job.encoded.annexb_data.size()
                              << " pkts=" << packetized.datagrams.size()
                              << " interval_us=" << interval_us
                              << " send_ms=" << send_ms
                              << " queued_behind=" << queue_after_pop << "\n";
                }
            }
            if (send_mmcss) AvRevertMmThreadCharacteristics(send_mmcss);
        });

        uint32_t frame_id = 1;
        uint64_t last_log_us = NowMicros();
        uint64_t last_vdd_reassert_us = 0;
        uint64_t next_paced_frame_us = 0;
        const uint32_t timeout_ms = std::clamp<uint32_t>(1000 / std::max<uint16_t>(cfg.fps, 30), 4, 16);

        while (streaming_ && !g_quit) {
            if (need_pipeline_reinit_.exchange(false)) {
                {
                    std::lock_guard<std::mutex> lock(cfg_mutex_);
                    cfg = active_cfg_;
                }
                next_paced_frame_us = 0;
                if (!init_pipeline()) {
                    Sleep(200);
                    continue;
                }
            }

            const uint32_t new_bps = pending_bitrate_kbps_.exchange(0);
            if (new_bps > 0 && encoder) {
                encoder->UpdateBitrate(new_bps);
            }

            nn::win::CapturedFrame frame{};
            bool need_reinit = false;
            if (!capture.AcquireFrame(timeout_ms, frame, need_reinit)) {
                if (need_reinit) {
                    std::cout << "[Stream] DXGI access lost (desktop switch / UAC / mode change), reinitializing...\n";
                    Sleep(150);
                    nn::win::SyncThreadToInputDesktop();
                    if (want_vdd) {
                        const uint64_t now_reinit_us = NowMicros();
                        if (last_vdd_reassert_us == 0 || now_reinit_us >= last_vdd_reassert_us + 1500000ULL) {
                            nn::win::DisplayModeRequest dreq{};
                            dreq.width = cfg.width;
                            dreq.height = cfg.height;
                            dreq.fps = cfg.fps;
                            dreq.exclusive_virtual_display = true;
                            dreq.enable_hdr = want_hdr;
                            std::string reassert_err;
                            if (display_mgr_.EnsureExclusiveVirtualDisplayActive(dreq, reassert_err)) {
                                last_vdd_reassert_us = NowMicros();
                            } else if (!reassert_err.empty()) {
                                last_vdd_reassert_us = NowMicros();
                                std::cerr << "[Stream] DisplayManager reassert warning: " << reassert_err << "\n";
                            }
                        }
                    }
                    // Re-verify audio routing after desktop/session switch (e.g. Lock Screen -> Desktop logon).
                    {
                        nn::proto::StreamConfig latest_cfg{};
                        {
                            std::lock_guard<std::mutex> lock(cfg_mutex_);
                            latest_cfg = active_cfg_;
                        }
                        if ((latest_cfg.flags & nn::proto::kConfigAudioEnabled) != 0) {
                            const bool latest_mute = (latest_cfg.flags & nn::proto::kConfigMuteHostAudio) != 0;
                            std::wstring target_audio_id;
                            audio_router_.ApplyForStream(latest_mute, /*allow_headless_fallback=*/true, target_audio_id);
                            audio_capture_.SetTargetDevice(target_audio_id);
                            PublishStatus();
                        }
                    }
                    next_paced_frame_us = 0;
                    init_pipeline();
                }
                continue;
            }

            const uint64_t now_us = NowMicros();
            if (now_us >= last_log_us + 5000000ULL) {
                last_log_us = now_us;
                std::cout << "[HostStats] acq_upd=" << stat_acq_updated_.exchange(0)
                          << " enc_ok=" << stat_enc_ok_.exchange(0)
                          << " enc_fail=" << stat_enc_fail_.exchange(0)
                          << " q_drop=" << stat_queue_drop_.exchange(0)
                          << " q_peak_ms=" << stat_queue_peak_ms_.exchange(0)
                          << " idr_sent=" << stat_idr_sent_.exchange(0)
                          << " mouse_abs=" << stat_mouse_abs_.exchange(0)
                          << " mouse_btn=" << stat_mouse_btn_.exchange(0)
                          << " keys=" << stat_keys_.exchange(0) << "\n";
            }

            // Send hardware cursor shape/visibility change over reliable TCP for 0ms local macOS cursor.
            if (local_cursor && frame.cursor.changed) {
                if (frame.cursor.has_position) {
                    nn::proto::CursorPositionSync cpos{};
                    cpos.norm_x = frame.cursor.norm_x;
                    cpos.norm_y = frame.cursor.norm_y;
                    server_.SendCursorPosition(cpos);
                }
                nn::proto::CursorShapeHeader chdr{};
                chdr.visible = frame.cursor.visible ? 1 : 0;
                chdr.has_bitmap = frame.cursor.has_bitmap ? 1 : 0;
                chdr.width = frame.cursor.width;
                chdr.height = frame.cursor.height;
                chdr.hotspot_x = frame.cursor.hotspot_x;
                chdr.hotspot_y = frame.cursor.hotspot_y;
                server_.SendCursorShape(chdr, frame.cursor.bgra_pixels);
            }

            if (!frame.texture || (!frame.frame_updated && !force_idr_)) {
                continue;
            }
            ++stat_acq_updated_;

            const bool want_idr = force_idr_.exchange(false);
            // Software frame pacer: active ONLY when the display's actual refresh rate exceeds the
            // requested target_fps (e.g. user chose 30Hz/90Hz while virtual display runs at 60Hz/120Hz).
            // Never delays local cursor updates or IDR keyframes, and adds 0ms latency on idle wakeups.
            if (!want_idr && cfg.fps > 0 && active_display_hz > static_cast<uint32_t>(cfg.fps) + 1u) {
                const uint64_t interval_us = 1000000ULL / static_cast<uint64_t>(cfg.fps);
                constexpr uint64_t kJitterToleranceUs = 800ULL;
                if (next_paced_frame_us > 0 && now_us + kJitterToleranceUs < next_paced_frame_us) {
                    continue;
                }
                if (next_paced_frame_us == 0 || now_us > next_paced_frame_us + interval_us * 2ULL) {
                    next_paced_frame_us = now_us + interval_us;
                } else {
                    next_paced_frame_us += interval_us;
                }
            }

            const uint64_t enc_start_us = NowMicros();
            nn::win::EncodedFrame encoded{};
            if (!encoder || !encoder->EncodeTexture(frame.texture.Get(), frame.capture_ts_us, want_idr, encoded)) {
                ++stat_enc_fail_;
                continue;
            }
            ++stat_enc_ok_;
            const uint64_t enc_end_us = NowMicros();
            const uint64_t pipeline_us = (enc_end_us >= frame.capture_ts_us)
                                             ? (enc_end_us - frame.capture_ts_us)
                                             : (enc_end_us - enc_start_us);
            const uint16_t encode_10us = static_cast<uint16_t>(std::min<uint64_t>(65535ULL, pipeline_us / 10ULL));

            {
                std::lock_guard<std::mutex> lk(send_mtx);
                // High-bitrate LAN keeps strict <= 2 frame depth for ultra-low latency.
                // Low-bitrate WAN/VPN (< 60 Mbps) accounts for BOTH the currently transmitting frame's
                // remaining pacing time and queued frames, dropping stale frames only when total
                // estimated backlog exceeds 100ms (or hard cap of 6 frames).
                const bool low_bitrate = (cfg.bitrate_kbps > 0 && cfg.bitrate_kbps < 60000u);
                bool backlog_exceeded = false;
                uint64_t total_est_ms = 0;
                if (low_bitrate) {
                    const uint64_t end_us = inflight_send_end_us.load(std::memory_order_relaxed);
                    const uint64_t cur_us = NowMicros();
                    const uint64_t inflight_rem_ms = (end_us > cur_us) ? ((end_us - cur_us) / 1000ULL) : 0ULL;

                    uint64_t est_wire_bytes = 0;
                    for (const auto& qj : send_queue) {
                        const uint64_t overhead_pct = 108ULL + static_cast<uint64_t>(qj.cfg.fec_percent);
                        est_wire_bytes += (qj.encoded.annexb_data.size() * overhead_pct) / 100ULL;
                    }
                    const uint64_t burst_kbps = std::clamp<uint64_t>(
                        static_cast<uint64_t>(cfg.bitrate_kbps) * 3ULL / 2ULL,
                        12000ULL,
                        100000ULL);
                    const uint64_t queued_ms = (est_wire_bytes * 8ULL) / burst_kbps;
                    total_est_ms = inflight_rem_ms + queued_ms;

                    const uint32_t peak_val = static_cast<uint32_t>(std::min<uint64_t>(total_est_ms, 99999ULL));
                    uint32_t prev_peak = stat_queue_peak_ms_.load(std::memory_order_relaxed);
                    while (peak_val > prev_peak &&
                           !stat_queue_peak_ms_.compare_exchange_weak(prev_peak, peak_val, std::memory_order_relaxed)) {}

                    backlog_exceeded = (!send_queue.empty() && (total_est_ms > 100ULL || send_queue.size() >= 6));
                } else {
                    backlog_exceeded = (send_queue.size() >= 3);
                }

                // If the newly encoded frame is already an IDR and the queue is backed up, flush all
                // obsolete queued frames immediately (the client will jump cleanly to this fresh IDR).
                // Otherwise flush stale queued frames in one shot and request at most ONE IDR (never
                // chain-triggering back-to-back IDRs when an IDR is already queued).
                if (backlog_exceeded) {
                    const size_t qdepth_before = send_queue.size();
                    const uint32_t first_dropped_fid = send_queue.front().frame_id;
                    size_t dropped_count = 0;
                    if (encoded.is_idr) {
                        dropped_count = send_queue.size();
                        send_queue.clear();
                    } else {
                        while (!send_queue.empty() && !send_queue.front().encoded.is_idr) {
                            send_queue.pop_front();
                            ++dropped_count;
                        }
                    }
                    if (dropped_count > 0) {
                        bool has_idr_pending = encoded.is_idr;
                        if (!has_idr_pending) {
                            for (const auto& qj : send_queue) {
                                if (qj.encoded.is_idr) {
                                    has_idr_pending = true;
                                    break;
                                }
                            }
                        }
                        if (!has_idr_pending) {
                            force_idr_ = true;
                        }
                        stat_queue_drop_.fetch_add(static_cast<uint32_t>(dropped_count));
                        std::cout << "[Stream] Send queue backlog drop: dropped_from=" << first_dropped_fid
                                  << " count=" << dropped_count
                                  << " queue_depth=" << qdepth_before
                                  << " est_ms=" << total_est_ms
                                  << (has_idr_pending ? " (IDR already pending)\n" : " -> forcing IDR\n");
                    }
                }
                send_queue.push_back(SendJob{frame_id++, std::move(encoded), cfg, encode_10us});
            }
            send_cv.notify_one();
        }

        sender_running = false;
        send_cv.notify_all();
        if (sender_thread.joinable()) {
            sender_thread.join();
        }

        if (encoder) {
            encoder->Shutdown();
            encoder.reset();
        }
        capture.Shutdown();
        if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
    }

    nn::win::DisplayManager display_mgr_;
    nn::win::AudioRouter audio_router_;
    nn::win::AudioCapture audio_capture_;
    nn::win::ClipboardSync clipboard_sync_;
    std::unique_ptr<nn::win::IInputInjector> injector_;
    nn::win::NetServer server_;
    nn::win::StatusSharedMemWriter status_writer_;

    std::string local_ip_;
    bool has_vdd_ = false;
    bool has_vigem_ = false;
    std::atomic<bool> has_virtual_audio_{false};

    std::mutex cfg_mutex_;
    nn::proto::StreamConfig active_cfg_{};
    std::atomic<uint16_t> active_width_{0};
    std::atomic<uint16_t> active_height_{0};
    std::atomic<bool> active_hdr_{false};
    std::atomic<bool> streaming_{false};
    std::atomic<bool> keep_vdd_on_disconnect_{false};
    std::atomic<uint64_t> vdd_restore_deadline_ms_{0};
    std::atomic<bool> force_idr_{false};
    std::atomic<uint64_t> last_idr_request_us_{0};
    std::atomic<bool> need_pipeline_reinit_{false};
    std::atomic<uint32_t> pending_bitrate_kbps_{0};
    std::atomic<uint32_t> stat_acq_updated_{0};
    std::atomic<uint32_t> stat_enc_ok_{0};
    std::atomic<uint32_t> stat_enc_fail_{0};
    std::atomic<uint32_t> stat_queue_drop_{0};
    std::atomic<uint32_t> stat_queue_peak_ms_{0};
    std::atomic<uint32_t> stat_idr_sent_{0};
    std::atomic<uint32_t> stat_mouse_abs_{0};
    std::atomic<uint32_t> stat_mouse_rel_{0};
    std::atomic<uint32_t> stat_mouse_btn_{0};
    std::atomic<uint32_t> stat_keys_{0};
    std::thread stream_thread_;
};

void AttachParentConsoleIfAvailable() {
    if (AttachConsole(ATTACH_PARENT_PROCESS)) {
        FILE* f_out = nullptr;
        FILE* f_err = nullptr;
        freopen_s(&f_out, "CONOUT$", "w", stdout);
        freopen_s(&f_err, "CONOUT$", "w", stderr);
        std::cout << std::unitbuf;
        std::cerr << std::unitbuf;
    }
}

int RunWorkerMode(bool redirect_to_log) {
    if (redirect_to_log) {
        nn::win::RedirectStandardStreamsToLog(nn::win::GetLogFilePath(L"host.log"), true);
    }
    std::cout << std::unitbuf;
    std::cerr << std::unitbuf;
    std::cout << "=== nnStream Host v" << NN_APP_VERSION_STR << " started ===\n";

    // Required by IDXGIOutput5::DuplicateOutput1 and accurate SendInput coordinates on scaled displays.
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    std::signal(SIGINT, SignalHandler);
    std::signal(SIGTERM, SignalHandler);

    HANDLE stop_evt = OpenEventW(SYNCHRONIZE, FALSE, nn::win::kWorkerStopEventName);
    HANDLE restore_evt = OpenEventW(SYNCHRONIZE, FALSE, nn::win::kWorkerRestoreDisplayEventName);
    HANDLE restore_audio_evt = OpenEventW(SYNCHRONIZE, FALSE, nn::win::kWorkerRestoreAudioEventName);

    HostApp app;
    if (!app.Start()) {
        if (restore_audio_evt) CloseHandle(restore_audio_evt);
        if (restore_evt) CloseHandle(restore_evt);
        if (stop_evt) CloseHandle(stop_evt);
        return 1;
    }

    uint64_t last_status_ms = GetTickCount64();
    uint64_t last_audio_probe_ms = last_status_ms;
    while (!g_quit) {
        HANDLE waits[3]{};
        DWORD wait_count = 0;
        DWORD stop_idx = 0xFFFFFFFFu;
        DWORD restore_idx = 0xFFFFFFFFu;
        DWORD restore_audio_idx = 0xFFFFFFFFu;
        if (stop_evt) {
            stop_idx = wait_count;
            waits[wait_count++] = stop_evt;
        }
        if (restore_evt) {
            restore_idx = wait_count;
            waits[wait_count++] = restore_evt;
        }
        if (restore_audio_evt) {
            restore_audio_idx = wait_count;
            waits[wait_count++] = restore_audio_evt;
        }

        if (wait_count > 0) {
            DWORD w = WaitForMultipleObjects(wait_count, waits, FALSE, 250);
            if (stop_idx != 0xFFFFFFFFu && w == WAIT_OBJECT_0 + stop_idx) {
                std::cout << "[nnstream-host] Stop event received from service, shutting down cleanly...\n";
                break;
            }
            if (restore_idx != 0xFFFFFFFFu && w == WAIT_OBJECT_0 + restore_idx) {
                app.RestoreDisplayNowIfIdle();
            }
            if (restore_audio_idx != 0xFFFFFFFFu && w == WAIT_OBJECT_0 + restore_audio_idx) {
                app.RestoreAudioNow();
            }
        } else {
            Sleep(250);
        }

        app.TickIdleDisplayRestore();

        const uint64_t now_ms = GetTickCount64();
        if (now_ms >= last_audio_probe_ms + 5000ULL) {
            last_audio_probe_ms = now_ms;
            app.RefreshVirtualAudioPresence();
        }
        if (now_ms >= last_status_ms + 1000ULL) {
            last_status_ms = now_ms;
            app.RefreshLocalIpIfNeeded();
            app.PublishStatus();
        }
    }

    app.Stop();
    if (restore_audio_evt) CloseHandle(restore_audio_evt);
    if (restore_evt) CloseHandle(restore_evt);
    if (stop_evt) CloseHandle(stop_evt);
    return 0;
}

bool ElevateSelfAndWait(const wchar_t* params) {
    const std::wstring exe = nn::win::GetExecutablePath();
    SHELLEXECUTEINFOW sei{};
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = L"runas";
    sei.lpFile = exe.c_str();
    sei.lpParameters = params;
    sei.nShow = SW_HIDE;
    if (!ShellExecuteExW(&sei)) {
        return false;
    }
    if (sei.hProcess) {
        WaitForSingleObject(sei.hProcess, 10000);
        CloseHandle(sei.hProcess);
    }
    return true;
}

} // namespace

int WINAPI wWinMain(HINSTANCE, HINSTANCE, LPWSTR, int) {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    std::vector<std::wstring> args;
    if (argv) {
        for (int i = 1; i < argc; ++i) {
            args.emplace_back(argv[i]);
        }
        LocalFree(argv);
    }

    if (!args.empty()) {
        const std::wstring& mode = args[0];
        if (mode == L"--service") {
            return nn::win::RunServiceMode();
        }
        if (mode == L"--worker") {
            return RunWorkerMode(/*redirect_to_log=*/true);
        }
        if (mode == L"--tray") {
            SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            return nn::win::RunTrayMode();
        }
        if (mode == L"--console") {
            AttachParentConsoleIfAvailable();
            return RunWorkerMode(/*redirect_to_log=*/false);
        }
        if (mode == L"--install-service" || mode == L"--install-service-manual") {
            AttachParentConsoleIfAvailable();
            const bool auto_start = (mode == L"--install-service");
            std::string err;
            if (!nn::win::InstallWindowsService(auto_start, err)) {
                std::cerr << "[Service] Install failed: " << err << "\n";
                return 1;
            }
            if (!nn::win::StartWindowsService(err)) {
                std::cerr << "[Service] Installed, but Start failed: " << err << "\n";
                return 1;
            }
            std::cout << "[Service] nnStreamService installed and started (autostart="
                      << (auto_start ? "ON" : "OFF") << ").\n";
            return 0;
        }
        if (mode == L"--uninstall-service") {
            AttachParentConsoleIfAvailable();
            std::string err;
            if (!nn::win::UninstallWindowsService(err)) {
                std::cerr << "[Service] Uninstall failed: " << err << "\n";
                return 1;
            }
            std::cout << "[Service] nnStreamService uninstalled.\n";
            return 0;
        }
        if (mode == L"--start-service") {
            AttachParentConsoleIfAvailable();
            std::string err;
            if (!nn::win::StartWindowsService(err)) {
                std::cerr << "[Service] Start failed: " << err << "\n";
                return 1;
            }
            return 0;
        }
        if (mode == L"--stop-service") {
            AttachParentConsoleIfAvailable();
            std::string err;
            if (!nn::win::StopWindowsService(err)) {
                std::cerr << "[Service] Stop failed: " << err << "\n";
                return 1;
            }
            return 0;
        }
        if (mode == L"--set-autostart" && args.size() >= 2) {
            AttachParentConsoleIfAvailable();
            const bool enable = (args[1] == L"1" || args[1] == L"true" || args[1] == L"on");
            std::string err;
            if (!nn::win::SetWindowsServiceAutoStart(enable, err)) {
                std::cerr << "[Service] SetAutoStart failed: " << err << "\n";
                return 1;
            }
            return 0;
        }
    }

    // Default interactive launch (double-clicked nnstream-host.exe):
    // Ensure Windows Service is installed & running, then show the minimal system tray icon.
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (!nn::win::IsWindowsServiceInstalled()) {
        ElevateSelfAndWait(L"--install-service");
    } else if (!nn::win::IsWindowsServiceRunning()) {
        std::string err;
        if (!nn::win::StartWindowsService(err)) {
            ElevateSelfAndWait(L"--start-service");
        }
    }
    return nn::win::RunTrayMode();
}
