#pragma once

#include "video_encoder.hpp"

#include <atomic>
#include <string>

namespace nn::win {

// NVIDIA NVENC hardware HEVC encoder (8-bit NV12 SDR + 10-bit P010 HDR) using
// zero-copy D3D11 textures and runtime-loaded nvEncodeAPI64.dll.
class NvencEncoder final : public IVideoEncoder {
public:
    NvencEncoder();
    ~NvencEncoder() override;

    bool Initialize(ID3D11Device* d3d11_device, const EncoderConfig& cfg, std::string& out_error) override;
    void Shutdown() override;

    bool EncodeTexture(ID3D11Texture2D* src_texture,
                       uint64_t capture_ts_us,
                       bool force_idr,
                       EncodedFrame& out_frame) override;

    void UpdateBitrate(uint32_t bitrate_kbps) override;
    void RequestIdr() override { pending_idr_ = true; }
    bool IsHdr10() const override { return active_hdr10_; }
    const char* BackendName() const override { return "NVIDIA NVENC"; }

private:
    struct Impl;
    Impl* impl_ = nullptr;
    EncoderConfig cfg_{};
    bool active_hdr10_ = false;
    std::atomic<bool> pending_idr_{true};
};

} // namespace nn::win
