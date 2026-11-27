#pragma once

#include <cstdint>
#include <string>

#include <d3d11.h>
#include <wrl/client.h>

namespace nn::win {

// Exact, zero-clamp, sub-millisecond D3D11 GPU shader converting Windows scRGB HDR
// (DXGI_FORMAT_R16G16B16A16_FLOAT, where 1.0 = 80 nits, 3.0 = 240 nits, etc.)
// directly into 10-bit BT.2020 ST.2084 PQ P010 (DXGI_FORMAT_P010) for AMD AMF / Intel QSV / NVENC.
// Avoids driver VideoConverter dark-clamping on RGBA_F16 > 1.0 and reduces encode latency by ~3-4ms.
class HdrP010Converter {
public:
    bool Initialize(ID3D11Device* device, uint32_t width, uint32_t height, std::string& out_error);
    void Shutdown();

    // Converts `src_f16` (RGBA16F scRGB) in VRAM and returns the owned P010 output texture.
    ID3D11Texture2D* Convert(ID3D11DeviceContext* ctx, ID3D11Texture2D* src_f16);

private:
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> p010_tex_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv_y_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv_uv_;
    Microsoft::WRL::ComPtr<ID3D11VertexShader> vs_;
    Microsoft::WRL::ComPtr<ID3D11PixelShader> ps_y_;
    Microsoft::WRL::ComPtr<ID3D11PixelShader> ps_uv_;
    Microsoft::WRL::ComPtr<ID3D11SamplerState> linear_sampler_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> cached_src_;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> cached_srv_;
};

// Vendor-neutral D3D11 GPU shader converting SDR desktop textures (BGRA8, or linear RGBA16F
// when falling back from HDR to SDR) directly into 8-bit BT.709 studio-range NV12 in VRAM.
class SdrNv12Converter {
public:
    bool Initialize(ID3D11Device* device,
                    uint32_t width,
                    uint32_t height,
                    bool input_is_linear_f16,
                    std::string& out_error);
    void Shutdown();

    ID3D11Texture2D* Convert(ID3D11DeviceContext* ctx, ID3D11Texture2D* src_tex);

private:
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> nv12_tex_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv_y_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv_uv_;
    Microsoft::WRL::ComPtr<ID3D11VertexShader> vs_;
    Microsoft::WRL::ComPtr<ID3D11PixelShader> ps_y_;
    Microsoft::WRL::ComPtr<ID3D11PixelShader> ps_uv_;
    Microsoft::WRL::ComPtr<ID3D11SamplerState> linear_sampler_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> cached_src_;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> cached_srv_;
};

} // namespace nn::win
