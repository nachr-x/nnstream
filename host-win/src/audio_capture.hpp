#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <thread>

namespace nn::win {

using AudioPacketCallback = std::function<void(const uint8_t* data, size_t len)>;

// Ultra-low-latency WASAPI Loopback capture outputting 5ms (240 frames = 960 bytes)
// 48kHz stereo 16-bit lossless PCM packets over UDP (~1.5 Mbps on LAN, 0 codec latency).
class AudioCapture {
public:
    AudioCapture() = default;
    ~AudioCapture();

    AudioCapture(const AudioCapture&) = delete;
    AudioCapture& operator=(const AudioCapture&) = delete;

    void Start(AudioPacketCallback on_packet);
    void Stop();

private:
    void CaptureLoop();

    std::atomic<bool> running_{false};
    AudioPacketCallback on_packet_;
    std::thread thread_;
};

} // namespace nn::win
