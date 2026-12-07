#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include <d3d11.h>
#include <dxgi1_2.h>
#include <wrl/client.h>

namespace nn::win {

struct CursorUpdate {
    bool changed = false;
    bool visible = true;
    bool has_bitmap = false;
    bool has_position = false;
    uint16_t width = 0;
    uint16_t height = 0;
    int16_t hotspot_x = 0;
    int16_t hotspot_y = 0;
    uint16_t norm_x = 0;
    uint16_t norm_y = 0;
    std::vector<uint8_t> bgra_pixels;
};

struct CapturedFrame {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    uint64_t capture_ts_us = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    bool is_hdr = false;
    bool frame_updated = false;
    CursorUpdate cursor;
};

struct GpuAdapterInfo {
    std::string name;
    uint32_t vendor_id = 0;
    uint32_t device_id = 0;
    uint64_t dedicated_vram_mb = 0;
    bool has_active_output = false;
};

// Zero-copy DXGI Desktop Duplication capture with hardware cursor shape extraction.
class DxgiCapture {
public:
    DxgiCapture() = default;
    ~DxgiCapture();

    // Enumerates local hardware DXGI adapters and returns the primary GPU (preferring active AMD GPU).
    static GpuAdapterInfo QueryPrimaryGpuAdapter();

    bool Initialize(const std::wstring& target_gdi_device, bool prefer_hdr, std::string& out_error);
    void Shutdown();

    // Acquires next frame into an owned GPU texture (stays 100% in VRAM for AMF zero-copy).
    // Returns false only on fatal error; returns true with frame_updated=false on timeout.
    bool AcquireFrame(uint32_t timeout_ms, CapturedFrame& out_frame, bool& out_need_reinit);

    ID3D11Device* Device() const { return device_.Get(); }
    ID3D11DeviceContext* Context() const { return context_.Get(); }
    std::string AdapterName() const { return adapter_name_; }
    uint32_t Width() const { return width_; }
    uint32_t Height() const { return height_; }
    DXGI_FORMAT Format() const { return format_; }
    RECT DesktopRect() const { return desktop_rect_; }

private:
    bool InitDuplication(const std::wstring& target_gdi_device, bool prefer_hdr, std::string& out_error);
    void ExtractCursor(const DXGI_OUTDUPL_FRAME_INFO& info, CursorUpdate& out_cursor);

    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
    Microsoft::WRL::ComPtr<IDXGIOutputDuplication> duplication_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> gpu_copy_tex_;

    std::string adapter_name_;
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    RECT desktop_rect_{};
    DXGI_FORMAT format_ = DXGI_FORMAT_B8G8R8A8_UNORM;
    bool last_cursor_visible_ = true;
    bool cursor_state_synced_ = false;
    uint64_t last_cursor_poll_us_ = 0;
    std::vector<uint8_t> cursor_raw_buf_;
};

} // namespace nn::win
