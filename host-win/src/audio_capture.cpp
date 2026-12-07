#include "audio_capture.hpp"

#include "nnstream/protocol.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <iostream>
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

} // namespace

AudioCapture::~AudioCapture() {
    Stop();
}

void AudioCapture::Start(AudioPacketCallback on_packet) {
    Stop();
    on_packet_ = std::move(on_packet);
    running_ = true;
    thread_ = std::thread(&AudioCapture::CaptureLoop, this);
}

void AudioCapture::Stop() {
    running_ = false;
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
        Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator;
        if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator),
                                    nullptr,
                                    CLSCTX_ALL,
                                    IID_PPV_ARGS(&enumerator)))) {
            Sleep(500);
            continue;
        }

        Microsoft::WRL::ComPtr<IMMDevice> device;
        if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device))) {
            if (!logged_no_endpoint) {
                std::cerr << "[Audio] No default render audio endpoint found; waiting for audio device...\n";
                logged_no_endpoint = true;
            }
            last_init_fail_hr = S_OK;
            Sleep(1000);
            continue;
        }
        logged_no_endpoint = false;

        Microsoft::WRL::ComPtr<IAudioClient> audio_client;
        if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, &audio_client))) {
            Sleep(500);
            continue;
        }

        WAVEFORMATEX* mix_fmt = nullptr;
        if (FAILED(audio_client->GetMixFormat(&mix_fmt)) || !mix_fmt) {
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
            Sleep(1000);
            continue;
        }
        last_init_fail_hr = S_OK;

        Microsoft::WRL::ComPtr<IAudioCaptureClient> capture_client;
        if (FAILED(audio_client->GetService(IID_PPV_ARGS(&capture_client)))) {
            Sleep(500);
            continue;
        }

        if (FAILED(audio_client->Start())) {
            Sleep(500);
            continue;
        }

        std::cout << "[Audio] WASAPI Loopback active: " << src_rate << "Hz " << src_ch << "ch "
                  << (is_float ? "float32" : ("int" + std::to_string(src_bits)))
                  << " -> 48000Hz 2ch PCM16 (5ms chunks)\n";

        accum_pcm.clear();
        double resample_pos = 0.0;
        const double resample_step = static_cast<double>(src_rate) / static_cast<double>(kTargetSampleRate);

        while (running_) {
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

            while (pkt_frames > 0 && running_) {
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
                                if (is_float && src_bits == 32) {
                                    const float* pf = reinterpret_cast<const float*>(data) + f * src_ch;
                                    l = FloatToInt16(pf[0]);
                                    r = FloatToInt16(src_ch >= 2 ? pf[1] : pf[0]);
                                } else if (!is_float && src_bits == 16) {
                                    const int16_t* pi = reinterpret_cast<const int16_t*>(data) + f * src_ch;
                                    l = pi[0];
                                    r = src_ch >= 2 ? pi[1] : pi[0];
                                }
                            }
                            accum_pcm.push_back(l);
                            accum_pcm.push_back(r);
                        }
                    } else {
                        // Simple linear resampler to 48kHz stereo.
                        while (resample_pos < static_cast<double>(frames)) {
                            const UINT32 f0 = static_cast<UINT32>(resample_pos);
                            const UINT32 f1 = std::min<UINT32>(f0 + 1, frames - 1);
                            const float frac = static_cast<float>(resample_pos - static_cast<double>(f0));
                            int16_t l = 0, r = 0;
                            if (!silent && is_float && src_bits == 32) {
                                const float* p0 = reinterpret_cast<const float*>(data) + f0 * src_ch;
                                const float* p1 = reinterpret_cast<const float*>(data) + f1 * src_ch;
                                const float fl = p0[0] + (p1[0] - p0[0]) * frac;
                                const float fr = (src_ch >= 2 ? (p0[1] + (p1[1] - p0[1]) * frac) : fl);
                                l = FloatToInt16(fl);
                                r = FloatToInt16(fr);
                            } else if (!silent && !is_float && src_bits == 16) {
                                const int16_t* p0 = reinterpret_cast<const int16_t*>(data) + f0 * src_ch;
                                l = p0[0];
                                r = src_ch >= 2 ? p0[1] : p0[0];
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

        audio_client->Stop();
    }

    if (mmcss) {
        AvRevertMmThreadCharacteristics(mmcss);
    }
    if (SUCCEEDED(com_hr)) {
        CoUninitialize();
    }
}

} // namespace nn::win
