#pragma once

#include "video_encoder.hpp"

namespace nn::win {

// Zero-copy Intel OneVPL / Quick Sync Video (QSV) HEVC hardware encoder
// (8-bit NV12 SDR & 10-bit P010 HDR on Intel Arc Alchemist/Battlemage & Core iGPU).
// Dynamically loads libvpl.dll at runtime (zero static dependency on non-Intel systems).
class QsvEncoder final : public IVideoEncoder {
public:
    QsvEncoder();
    ~QsvEncoder() override;

    bool Initialize(ID3D11Device* d3d11_device, const EncoderConfig& cfg, std::string& out_error) override;
    void Shutdown() override;

    bool EncodeTexture(ID3D11Texture2D* src_texture,
                       uint64_t capture_ts_us,
                       bool force_idr,
                       EncodedFrame& out_frame) override;

    void UpdateBitrate(uint32_t bitrate_kbps) override;
    void RequestIdr() override { pending_idr_ = true; }
    bool IsHdr10() const override { return cfg_.hdr_10bit; }
    const char* BackendName() const override { return "QSV"; }

private:
    struct Impl;
    Impl* impl_ = nullptr;
    EncoderConfig cfg_{};
    bool pending_idr_ = true;
};

} // namespace nn::win
