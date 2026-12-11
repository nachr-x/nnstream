#include "audio_capture.hpp"

#include "nnstream/protocol.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

#include <audioclient.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <windows.h>
#include <wrl/client.h>

namespace nn::win {

namespace {

constexpr uint32_t kTargetSampleRate = 48000;
constexpr uint8_t kTargetChannels = 2;
constexpr size_t kChunkFrames = 240; // 5ms at 48kHz -> 960 bytes stereo PCM16

uint64_t NowMicros() {
    using namespace std::chrono;
    return static_cast<uint64_t>(duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
}

inline int16_t FloatToInt16(float v) {
    v = std::clamp(v, -1.0f, 1.0f);
    return static_cast<int16_t>(std::lrintf(v * 32767.0f));
}

// Downmixes 1..8+ channel interleaved PCM frame to normalized stereo [-1, 1] floats.
// Preserves center dialogue (0.707x) and surround channels (0.5x) for 5.1/7.1 virtual sinks.
inline void DownmixFloatFrame(const float* frame, uint16_t ch, float& out_l, float& out_r) {
    if (ch == 1) {
        out_l = frame[0];
        out_r = frame[0];
        return;
    }
    if (ch == 2) {
        out_l = frame[0];
        out_r = frame[1];
        return;
    }
    if (ch == 4) {
        // Quad: FL, FR, BL, BR
        out_l = frame[0] + 0.5f * frame[2];
        out_r = frame[1] + 0.5f * frame[3];
        return;
    }
    if (ch >= 8) {
        // 7.1: FL, FR, FC, LFE, BL, BR, SL, SR
        const float c = 0.70710678f * frame[2];
        out_l = frame[0] + c + 0.5f * frame[4] + 0.5f * frame[6];
        out_r = frame[1] + c + 0.5f * frame[5] + 0.5f * frame[7];
        return;
    }
    if (ch >= 6) {
        // 5.1: FL, FR, FC, LFE, BL/SL, BR/SR
        const float c = 0.70710678f * frame[2];
        out_l = frame[0] + c + 0.5f * frame[4];
        out_r = frame[1] + c + 0.5f * frame[5];
        return;
    }
    // 3ch or 5ch fallback: FL, FR, FC
    const float c = 0.70710678f * frame[2];
    out_l = frame[0] + c;
    out_r = frame[1] + c;
}

inline void DownmixInt16Frame(const int16_t* frame, uint16_t ch, float& out_l, float& out_r) {
    constexpr float kScale = 1.0f / 32768.0f;
    float tmp[8]{};
    const uint16_t n = std::min<uint16_t>(ch, 8);
    for (uint16_t i = 0; i < n; ++i) {
        tmp[i] = static_cast<float>(frame[i]) * kScale;
    }
    DownmixFloatFrame(tmp, n, out_l, out_r);
}

// Listens for default render device switches or endpoint state changes so loopback
// immediately rebinds instead of staying silent on a non-default device.
class EndpointNotificationClient final : public IMMNotificationClient {
public:
    explicit EndpointNotificationClient(std::atomic<bool>* reinit_flag) : reinit_flag_(reinit_flag) {}

    void SetWatchState(bool follow_default, const std::wstring& active_id) {
        std::lock_guard<std::mutex> lock(mu_);
        follow_default_ = follow_default;
        active_id_ = active_id;
    }

    // IUnknown
    ULONG STDMETHODCALLTYPE AddRef() override {
        return static_cast<ULONG>(++ref_count_);
    }

    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG n = static_cast<ULONG>(--ref_count_);
        if (n == 0) {
            delete this;
        }
        return n;
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMNotificationClient)) {
            *ppv = static_cast<IMMNotificationClient*>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }

    // IMMNotificationClient
    HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR pwstrDeviceId, DWORD dwNewState) override {
        if (!pwstrDeviceId || !reinit_flag_) return S_OK;
        std::lock_guard<std::mutex> lock(mu_);
        if (!active_id_.empty() && active_id_ == pwstrDeviceId && dwNewState != DEVICE_STATE_ACTIVE) {
            reinit_flag_->store(true);
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override {
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR pwstrDeviceId) override {
        if (!pwstrDeviceId || !reinit_flag_) return S_OK;
        std::lock_guard<std::mutex> lock(mu_);
        if (!active_id_.empty() && active_id_ == pwstrDeviceId) {
            reinit_flag_->store(true);
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow flow, ERole role, LPCWSTR pwstrDefaultDeviceId) override {
        if (flow != eRender || role != eConsole || !reinit_flag_) return S_OK;
        std::lock_guard<std::mutex> lock(mu_);
        if (follow_default_) {
            const std::wstring next_id = pwstrDefaultDeviceId ? pwstrDefaultDeviceId : L"";
            if (next_id != active_id_) {
                reinit_flag_->store(true);
            }
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override {
        return S_OK;
    }

private:
    std::atomic<long> ref_count_{1};
    std::atomic<bool>* reinit_flag_ = nullptr;
    std::mutex mu_;
    bool follow_default_ = true;
    std::wstring active_id_;
};

// Best-effort silent shared-mode render client for virtual sinks so WASAPI loopback
// clock stays active even when games/apps briefly pause audio output.
struct SilentRenderKeepAlive {
    Microsoft::WRL::ComPtr<IAudioClient> client;

    void Start(IMMDevice* device) {
        if (!device) return;
        if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, &client)) || !client) {
            client.Reset();
            return;
        }
        WAVEFORMATEX* fmt = nullptr;
        if (FAILED(client->GetMixFormat(&fmt)) || !fmt) {
            client.Reset();
            return;
        }
        const HRESULT hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, 200000, 0, fmt, nullptr);
        CoTaskMemFree(fmt);
        if (FAILED(hr)) {
            client.Reset();
            return;
        }
        Microsoft::WRL::ComPtr<IAudioRenderClient> render;
        UINT32 buf_frames = 0;
        if (SUCCEEDED(client->GetBufferSize(&buf_frames)) && buf_frames > 0 &&
            SUCCEEDED(client->GetService(IID_PPV_ARGS(&render))) && render) {
            BYTE* data = nullptr;
            if (SUCCEEDED(render->GetBuffer(buf_frames, &data))) {
                render->ReleaseBuffer(buf_frames, AUDCLNT_BUFFERFLAGS_SILENT);
            }
        }
        if (FAILED(client->Start())) {
            client.Reset();
        }
    }

    void Stop() {
        if (client) {
            client->Stop();
            client.Reset();
        }
    }

    ~SilentRenderKeepAlive() {
        Stop();
    }
};

} // namespace

AudioCapture::~AudioCapture() {
    Stop();
}

void AudioCapture::Start(AudioPacketCallback on_packet,
                         const std::wstring& target_device_id,
                         NoDefaultEndpointCallback on_no_default) {
    Stop();
    on_packet_ = std::move(on_packet);
    on_no_default_ = std::move(on_no_default);
    {
        std::lock_guard<std::mutex> lock(target_mutex_);
        target_device_id_ = target_device_id;
    }
    reinit_requested_ = false;
    running_ = true;
    thread_ = std::thread(&AudioCapture::CaptureLoop, this);
}

void AudioCapture::SetTargetDevice(const std::wstring& target_device_id) {
    bool changed = false;
    {
        std::lock_guard<std::mutex> lock(target_mutex_);
        if (target_device_id_ != target_device_id) {
            target_device_id_ = target_device_id;
            changed = true;
        }
    }
    if (changed) {
        reinit_requested_ = true;
    }
}

void AudioCapture::Stop() {
    running_ = false;
    reinit_requested_ = true;
    if (thread_.joinable()) {
        thread_.join();
    }
}

void AudioCapture::CaptureLoop() {
    HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    DWORD task_idx = 0;
    HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_idx);

    uint32_t seq = 1;
    bool logged_no_endpoint = false;
    HRESULT last_init_fail_hr = S_OK;
    std::vector<int16_t> accum_pcm;
    accum_pcm.reserve(kChunkFrames * kTargetChannels * 4);
    std::vector<uint8_t> udp_pkt(sizeof(nn::proto::UdpHeader) + sizeof(nn::proto::AudioPacketHeader) +
                                 kChunkFrames * kTargetChannels * sizeof(int16_t));

    while (running_) {
        reinit_requested_ = false;

        Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator;
        if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator),
                                    nullptr,
                                    CLSCTX_ALL,
                                    IID_PPV_ARGS(&enumerator)))) {
            Sleep(500);
            continue;
        }

        Microsoft::WRL::ComPtr<EndpointNotificationClient> notifier;
        notifier.Attach(new EndpointNotificationClient(&reinit_requested_));
        const bool notifier_registered =
            SUCCEEDED(enumerator->RegisterEndpointNotificationCallback(notifier.Get()));

        auto unregister_notifier = [&]() {
            if (notifier_registered) {
                enumerator->UnregisterEndpointNotificationCallback(notifier.Get());
            }
        };

        std::wstring desired_id;
        {
            std::lock_guard<std::mutex> lock(target_mutex_);
            desired_id = target_device_id_;
        }

        Microsoft::WRL::ComPtr<IMMDevice> device;
        bool using_virtual_target = false;
        // Always prefer Windows' active default render endpoint so if a third-party app,
        // PnP display switch, or the user changes the default output mid-stream, loopback
        // immediately follows the audible endpoint instead of recording silence on a stale sink.
        if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)) || !device) {
            if (!desired_id.empty()) {
                HRESULT hr_dev = enumerator->GetDevice(desired_id.c_str(), &device);
                DWORD state = 0;
                if (SUCCEEDED(hr_dev) && device && SUCCEEDED(device->GetState(&state)) && state == DEVICE_STATE_ACTIVE) {
                    using_virtual_target = true;
                } else {
                    device.Reset();
                }
            }
        }

        if (!device) {
            if (on_no_default_) {
                const std::wstring fallback_id = on_no_default_();
                if (!fallback_id.empty()) {
                    {
                        std::lock_guard<std::mutex> lock(target_mutex_);
                        target_device_id_ = fallback_id;
                    }
                    unregister_notifier();
                    continue;
                }
            }
            if (!logged_no_endpoint) {
                std::cerr << "[Audio] No default render audio endpoint found; waiting for audio device...\n";
                logged_no_endpoint = true;
            }
            last_init_fail_hr = S_OK;
            unregister_notifier();
            Sleep(1000);
            continue;
        }
        logged_no_endpoint = false;

        std::wstring active_id;
        LPWSTR id_str = nullptr;
        if (SUCCEEDED(device->GetId(&id_str)) && id_str) {
            active_id = id_str;
            CoTaskMemFree(id_str);
        }
        if (!desired_id.empty() && active_id == desired_id) {
            using_virtual_target = true;
        }
        // Always observe default playback endpoint changes so audio never goes silent if
        // another app/service or the user switches Windows' default audio device mid-stream.
        notifier->SetWatchState(true, active_id);

        SilentRenderKeepAlive keep_alive;
        if (using_virtual_target || !desired_id.empty()) {
            keep_alive.Start(device.Get());
        }

        Microsoft::WRL::ComPtr<IAudioClient> audio_client;
        if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, &audio_client))) {
            unregister_notifier();
            Sleep(500);
            continue;
        }

        WAVEFORMATEX* mix_fmt = nullptr;
        if (FAILED(audio_client->GetMixFormat(&mix_fmt)) || !mix_fmt) {
            unregister_notifier();
            Sleep(500);
            continue;
        }

        const uint32_t src_rate = mix_fmt->nSamplesPerSec;
        const uint16_t src_ch = mix_fmt->nChannels;
        const uint16_t src_bits = mix_fmt->wBitsPerSample;
        bool is_float = (mix_fmt->wFormatTag == WAVE_FORMAT_IEEE_FLOAT);
        if (mix_fmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE && mix_fmt->cbSize >= 22) {
            const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(mix_fmt);
            is_float = (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) != FALSE);
        }

        // Request a 20ms WASAPI loopback buffer.
        const REFERENCE_TIME buf_duration = 200000; // 20ms in 100ns units
        HRESULT hr = audio_client->Initialize(
            AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_LOOPBACK, buf_duration, 0, mix_fmt, nullptr);
        CoTaskMemFree(mix_fmt);
        if (FAILED(hr)) {
            if (hr != last_init_fail_hr) {
                std::cerr << "[Audio] IAudioClient::Initialize(LOOPBACK) failed hr=0x" << std::hex << hr << std::dec
                          << "\n";
                last_init_fail_hr = hr;
            }
            unregister_notifier();
            Sleep(1000);
            continue;
        }
        last_init_fail_hr = S_OK;

        Microsoft::WRL::ComPtr<IAudioCaptureClient> capture_client;
        if (FAILED(audio_client->GetService(IID_PPV_ARGS(&capture_client)))) {
            unregister_notifier();
            Sleep(500);
            continue;
        }

        if (FAILED(audio_client->Start())) {
            unregister_notifier();
            Sleep(500);
            continue;
        }

        std::cout << "[Audio] WASAPI Loopback active (" << (using_virtual_target ? "virtual-sink" : "default")
                  << "): " << src_rate << "Hz " << src_ch << "ch "
                  << (is_float ? "float32" : ("int" + std::to_string(src_bits)))
                  << " -> 48000Hz 2ch PCM16 (5ms chunks)\n";

        accum_pcm.clear();
        double resample_pos = 0.0;
        const double resample_step = static_cast<double>(src_rate) / static_cast<double>(kTargetSampleRate);

        while (running_ && !reinit_requested_.load()) {
            UINT32 pkt_frames = 0;
            hr = capture_client->GetNextPacketSize(&pkt_frames);
            if (hr == AUDCLNT_E_DEVICE_INVALIDATED || FAILED(hr)) {
                std::cerr << "[Audio] Audio endpoint invalidated, reinitializing...\n";
                break;
            }
            if (pkt_frames == 0) {
                Sleep(2);
                continue;
            }

            while (pkt_frames > 0 && running_ && !reinit_requested_.load()) {
                BYTE* data = nullptr;
                UINT32 frames = 0;
                DWORD flags = 0;
                hr = capture_client->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
                if (FAILED(hr)) {
                    break;
                }

                const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || data == nullptr;
                if (frames > 0 && src_ch >= 1) {
                    if (src_rate == kTargetSampleRate) {
                        for (UINT32 f = 0; f < frames; ++f) {
                            int16_t l = 0, r = 0;
                            if (!silent) {
                                float fl = 0.0f, fr = 0.0f;
                                if (is_float && src_bits == 32) {
                                    const float* pf = reinterpret_cast<const float*>(data) + f * src_ch;
                                    DownmixFloatFrame(pf, src_ch, fl, fr);
                                    l = FloatToInt16(fl);
                                    r = FloatToInt16(fr);
                                } else if (!is_float && src_bits == 16) {
                                    const int16_t* pi = reinterpret_cast<const int16_t*>(data) + f * src_ch;
                                    if (src_ch <= 2) {
                                        l = pi[0];
                                        r = src_ch >= 2 ? pi[1] : pi[0];
                                    } else {
                                        DownmixInt16Frame(pi, src_ch, fl, fr);
                                        l = FloatToInt16(fl);
                                        r = FloatToInt16(fr);
                                    }
                                }
                            }
                            accum_pcm.push_back(l);
                            accum_pcm.push_back(r);
                        }
                    } else {
                        // Simple linear resampler to 48kHz stereo (with multichannel downmix).
                        while (resample_pos < static_cast<double>(frames)) {
                            const UINT32 f0 = static_cast<UINT32>(resample_pos);
                            const UINT32 f1 = std::min<UINT32>(f0 + 1, frames - 1);
                            const float frac = static_cast<float>(resample_pos - static_cast<double>(f0));
                            int16_t l = 0, r = 0;
                            if (!silent && is_float && src_bits == 32) {
                                const float* p0 = reinterpret_cast<const float*>(data) + f0 * src_ch;
                                const float* p1 = reinterpret_cast<const float*>(data) + f1 * src_ch;
                                float l0 = 0.0f, r0 = 0.0f, l1 = 0.0f, r1 = 0.0f;
                                DownmixFloatFrame(p0, src_ch, l0, r0);
                                DownmixFloatFrame(p1, src_ch, l1, r1);
                                l = FloatToInt16(l0 + (l1 - l0) * frac);
                                r = FloatToInt16(r0 + (r1 - r0) * frac);
                            } else if (!silent && !is_float && src_bits == 16) {
                                const int16_t* p0 = reinterpret_cast<const int16_t*>(data) + f0 * src_ch;
                                const int16_t* p1 = reinterpret_cast<const int16_t*>(data) + f1 * src_ch;
                                float l0 = 0.0f, r0 = 0.0f, l1 = 0.0f, r1 = 0.0f;
                                DownmixInt16Frame(p0, src_ch, l0, r0);
                                DownmixInt16Frame(p1, src_ch, l1, r1);
                                l = FloatToInt16(l0 + (l1 - l0) * frac);
                                r = FloatToInt16(r0 + (r1 - r0) * frac);
                            }
                            accum_pcm.push_back(l);
                            accum_pcm.push_back(r);
                            resample_pos += resample_step;
                        }
                        resample_pos -= static_cast<double>(frames);
                    }
                }

                capture_client->ReleaseBuffer(frames);

                const size_t chunk_samples = kChunkFrames * kTargetChannels;
                size_t consumed = 0;
                while (accum_pcm.size() - consumed >= chunk_samples) {
                    const size_t pcm_bytes = chunk_samples * sizeof(int16_t);
                    nn::proto::UdpHeader uh{};
                    uh.magic = nn::proto::kMagic;
                    uh.packet_type = static_cast<uint8_t>(nn::proto::UdpPacketType::AudioFrame);
                    uh.payload_len = static_cast<uint16_t>(sizeof(nn::proto::AudioPacketHeader) + pcm_bytes);

                    nn::proto::AudioPacketHeader ah{};
                    ah.seq = seq++;
                    ah.timestamp_us = NowMicros();
                    ah.sample_rate = static_cast<uint16_t>(kTargetSampleRate);
                    ah.channels = kTargetChannels;
                    ah.format = 2; // Lossless PCM16

                    std::memcpy(udp_pkt.data(), &uh, sizeof(uh));
                    std::memcpy(udp_pkt.data() + sizeof(uh), &ah, sizeof(ah));
                    std::memcpy(udp_pkt.data() + sizeof(uh) + sizeof(ah),
                                accum_pcm.data() + consumed,
                                pcm_bytes);

                    if (on_packet_) {
                        on_packet_(udp_pkt.data(), udp_pkt.size());
                    }
                    consumed += chunk_samples;
                }
                if (consumed > 0) {
                    accum_pcm.erase(accum_pcm.begin(), accum_pcm.begin() + static_cast<std::ptrdiff_t>(consumed));
                }

                if (FAILED(capture_client->GetNextPacketSize(&pkt_frames))) {
                    pkt_frames = 0;
                }
            }
        }

        if (reinit_requested_.load() && running_) {
            std::cout << "[Audio] Endpoint switch requested; rebinding WASAPI Loopback...\n";
        }

        audio_client->Stop();
        keep_alive.Stop();
        unregister_notifier();
    }

    if (mmcss) {
        AvRevertMmThreadCharacteristics(mmcss);
    }
    if (SUCCEEDED(com_hr)) {
        CoUninitialize();
    }
}

} // namespace nn::win
