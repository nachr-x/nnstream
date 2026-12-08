#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>

namespace nn::win {

using AudioPacketCallback = std::function<void(const uint8_t* data, size_t len)>;
// Invoked when following system default endpoint and no active default render endpoint exists.
// May return a fallback virtual sink device ID to switch to immediately.
using NoDefaultEndpointCallback = std::function<std::wstring()>;

// Ultra-low-latency WASAPI Loopback capture outputting 5ms (240 frames = 960 bytes)
// 48kHz stereo 16-bit lossless PCM packets over UDP (~1.5 Mbps on LAN, 0 codec latency).
class AudioCapture {
public:
    AudioCapture() = default;
    ~AudioCapture();

    AudioCapture(const AudioCapture&) = delete;
    AudioCapture& operator=(const AudioCapture&) = delete;

    void Start(AudioPacketCallback on_packet,
               const std::wstring& target_device_id = L"",
               NoDefaultEndpointCallback on_no_default = {});
    void SetTargetDevice(const std::wstring& target_device_id);
    void Stop();

private:
    void CaptureLoop();

    std::atomic<bool> running_{false};
    std::atomic<bool> reinit_requested_{false};
    std::mutex target_mutex_;
    std::wstring target_device_id_;
    AudioPacketCallback on_packet_;
    NoDefaultEndpointCallback on_no_default_;
    std::thread thread_;
};

} // namespace nn::win
