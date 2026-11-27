#include "hdr_converter.hpp"

#include <d3dcompiler.h>

namespace nn::win {

namespace {

constexpr const char* kHdrHlsl = R"(
Texture2D<float4> srcTex : register(t0);
SamplerState linearSamp : register(s0);

struct VsOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

VsOut VSMain(uint vid : SV_VertexID) {
    VsOut o;
    float2 uv = float2((vid << 1) & 2, vid & 2);
    o.uv = uv;
    o.pos = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    return o;
}

static float3 scRgbToBt2020Pq(float3 scrgb) {
    // ITU-R BT.709 / scRGB linear -> BT.2020 linear primaries
    static const float3x3 k709To2020 = {
        0.6274040, 0.3292820, 0.0433136,
        0.0690970, 0.9195400, 0.0113612,
        0.0163916, 0.0880132, 0.8955950
    };
    float3 bt2020 = max(mul(k709To2020, max(scrgb, 0.0)), 0.0);
    // Windows scRGB: 1.0 = 80 nits. Normalize to ST.2084 PQ [0..10000 nits].
    float3 L = saturate(bt2020 * (80.0 / 10000.0));
    float3 Lm1 = pow(L, 0.1593017578125);
    return pow((0.8359375 + 18.8515625 * Lm1) / (1.0 + 18.6875 * Lm1), 78.84375);
}

float PSYMain(VsOut i) : SV_Target {
    float3 pq = scRgbToBt2020Pq(srcTex.SampleLevel(linearSamp, i.uv, 0).rgb);
    float y = 0.2627 * pq.r + 0.6780 * pq.g + 0.0593 * pq.b;
    // 10-bit video range [64..940] packed into upper 10 bits of R16_UNORM (P010)
    float y10 = 64.0 + y * 876.0;
    return (y10 * 64.0) / 65535.0;
}

float2 PSUVMain(VsOut i) : SV_Target {
    float3 pq = scRgbToBt2020Pq(srcTex.SampleLevel(linearSamp, i.uv, 0).rgb);
    float y  = 0.2627 * pq.r + 0.6780 * pq.g + 0.0593 * pq.b;
    float cb = (pq.b - y) / 1.8814;
    float cr = (pq.r - y) / 1.4746;
    float cb10 = 512.0 + cb * 896.0;
    float cr10 = 512.0 + cr * 896.0;
    return float2((cb10 * 64.0) / 65535.0, (cr10 * 64.0) / 65535.0);
}
)";

bool CompileShader(const char* entry, const char* target, ID3DBlob** out_blob, std::string& out_err) {
    Microsoft::WRL::ComPtr<ID3DBlob> err_blob;
    HRESULT hr = D3DCompile(kHdrHlsl,
                            strlen(kHdrHlsl),
                            "hdr_p010.hlsl",
                            nullptr,
                            nullptr,
                            entry,
                            target,
                            D3DCOMPILE_OPTIMIZATION_LEVEL3,
                            0,
                            out_blob,
                            &err_blob);
    if (FAILED(hr)) {
        out_err = std::string("D3DCompile(") + entry + ") failed: " +
                  (err_blob ? std::string(static_cast<const char*>(err_blob->GetBufferPointer()),
                                          err_blob->GetBufferSize())
                            : "unknown");
        return false;
    }
    return true;
}

} // namespace

void HdrP010Converter::Shutdown() {
    cached_srv_.Reset();
    cached_src_.Reset();
    linear_sampler_.Reset();
    ps_uv_.Reset();
    ps_y_.Reset();
    vs_.Reset();
    rtv_uv_.Reset();
    rtv_y_.Reset();
    p010_tex_.Reset();
    device_.Reset();
}

bool HdrP010Converter::Initialize(ID3D11Device* device, uint32_t width, uint32_t height, std::string& out_error) {
    Shutdown();
    if (!device || width == 0 || height == 0) {
        out_error = "Invalid HdrP010Converter arguments";
        return false;
    }
    device_ = device;
    width_ = width;
    height_ = height;

    Microsoft::WRL::ComPtr<ID3DBlob> vs_blob, ps_y_blob, ps_uv_blob;
    if (!CompileShader("VSMain", "vs_5_0", &vs_blob, out_error) ||
        !CompileShader("PSYMain", "ps_5_0", &ps_y_blob, out_error) ||
        !CompileShader("PSUVMain", "ps_5_0", &ps_uv_blob, out_error)) {
        return false;
    }

    if (FAILED(device->CreateVertexShader(vs_blob->GetBufferPointer(), vs_blob->GetBufferSize(), nullptr, &vs_)) ||
        FAILED(device->CreatePixelShader(ps_y_blob->GetBufferPointer(), ps_y_blob->GetBufferSize(), nullptr, &ps_y_)) ||
        FAILED(device->CreatePixelShader(ps_uv_blob->GetBufferPointer(), ps_uv_blob->GetBufferSize(), nullptr, &ps_uv_))) {
        out_error = "Failed to create HDR P010 shaders";
        return false;
    }

    D3D11_SAMPLER_DESC sdesc{};
    sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sdesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    if (FAILED(device->CreateSamplerState(&sdesc, &linear_sampler_))) {
        out_error = "CreateSamplerState failed";
        return false;
    }

    D3D11_TEXTURE2D_DESC pdesc{};
    pdesc.Width = width;
    pdesc.Height = height;
    pdesc.MipLevels = 1;
    pdesc.ArraySize = 1;
    pdesc.Format = DXGI_FORMAT_P010;
    pdesc.SampleDesc.Count = 1;
    pdesc.Usage = D3D11_USAGE_DEFAULT;
    pdesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(device->CreateTexture2D(&pdesc, nullptr, &p010_tex_))) {
        out_error = "CreateTexture2D(DXGI_FORMAT_P010) failed";
        return false;
    }

    D3D11_RENDER_TARGET_VIEW_DESC rtv_y_desc{};
    rtv_y_desc.Format = DXGI_FORMAT_R16_UNORM;
    rtv_y_desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
    if (FAILED(device->CreateRenderTargetView(p010_tex_.Get(), &rtv_y_desc, &rtv_y_))) {
        out_error = "CreateRenderTargetView(P010 Y) failed";
        return false;
    }

    D3D11_RENDER_TARGET_VIEW_DESC rtv_uv_desc{};
    rtv_uv_desc.Format = DXGI_FORMAT_R16G16_UNORM;
    rtv_uv_desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
    if (FAILED(device->CreateRenderTargetView(p010_tex_.Get(), &rtv_uv_desc, &rtv_uv_))) {
        out_error = "CreateRenderTargetView(P010 UV) failed";
        return false;
    }

    return true;
}

ID3D11Texture2D* HdrP010Converter::Convert(ID3D11DeviceContext* ctx, ID3D11Texture2D* src_f16) {
    if (!ctx || !src_f16 || !p010_tex_) return nullptr;

    if (cached_src_.Get() != src_f16 || !cached_srv_) {
        cached_srv_.Reset();
        cached_src_ = src_f16;
        if (FAILED(device_->CreateShaderResourceView(src_f16, nullptr, &cached_srv_))) {
            return nullptr;
        }
    }

    ID3D11ShaderResourceView* srvs[] = {cached_srv_.Get()};
    ID3D11SamplerState* samps[] = {linear_sampler_.Get()};
    ctx->IASetInputLayout(nullptr);
    ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ctx->VSSetShader(vs_.Get(), nullptr, 0);
    ctx->PSSetShaderResources(0, 1, srvs);
    ctx->PSSetSamplers(0, 1, samps);

    // Pass 1: Full-res Y plane
    D3D11_VIEWPORT vp_y{0.0f, 0.0f, static_cast<float>(width_), static_cast<float>(height_), 0.0f, 1.0f};
    ID3D11RenderTargetView* rtvs_y[] = {rtv_y_.Get()};
    ctx->RSSetViewports(1, &vp_y);
    ctx->OMSetRenderTargets(1, rtvs_y, nullptr);
    ctx->PSSetShader(ps_y_.Get(), nullptr, 0);
    ctx->Draw(3, 0);

    // Pass 2: Half-res UV plane
    D3D11_VIEWPORT vp_uv{0.0f, 0.0f, static_cast<float>(width_ / 2), static_cast<float>(height_ / 2), 0.0f, 1.0f};
    ID3D11RenderTargetView* rtvs_uv[] = {rtv_uv_.Get()};
    ctx->RSSetViewports(1, &vp_uv);
    ctx->OMSetRenderTargets(1, rtvs_uv, nullptr);
    ctx->PSSetShader(ps_uv_.Get(), nullptr, 0);
    ctx->Draw(3, 0);

    // Unbind RTVs and SRVs cleanly before encoder reads p010_tex_.
    ID3D11RenderTargetView* null_rtv[] = {nullptr};
    ID3D11ShaderResourceView* null_srv[] = {nullptr};
    ctx->OMSetRenderTargets(1, null_rtv, nullptr);
    ctx->PSSetShaderResources(0, 1, null_srv);
    return p010_tex_.Get();
}

namespace {

constexpr const char* kSdrNv12Hlsl = R"(
Texture2D<float4> srcTex : register(t0);
SamplerState linearSamp : register(s0);

struct VsOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

VsOut VSMain(uint vid : SV_VertexID) {
    VsOut o;
    float2 uv = float2((vid << 1) & 2, vid & 2);
    o.uv = uv;
    o.pos = float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    return o;
}

static float3 linearToSrgb(float3 c) {
    c = saturate(c);
    return pow(c, 1.0 / 2.2);
}

static float3 rgbToBt709Yuv(float3 rgb) {
    float y  = 0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b;
    float cb = (rgb.b - y) / 1.8556;
    float cr = (rgb.r - y) / 1.5748;
    return float3(
        (16.0  + y  * 219.0) / 255.0,
        (128.0 + cb * 224.0) / 255.0,
        (128.0 + cr * 224.0) / 255.0
    );
}

float PSY_Srgb(VsOut i) : SV_Target {
    return rgbToBt709Yuv(saturate(srcTex.SampleLevel(linearSamp, i.uv, 0).rgb)).x;
}

float2 PSUV_Srgb(VsOut i) : SV_Target {
    return rgbToBt709Yuv(saturate(srcTex.SampleLevel(linearSamp, i.uv, 0).rgb)).yz;
}

float PSY_Linear(VsOut i) : SV_Target {
    return rgbToBt709Yuv(linearToSrgb(srcTex.SampleLevel(linearSamp, i.uv, 0).rgb)).x;
}

float2 PSUV_Linear(VsOut i) : SV_Target {
    return rgbToBt709Yuv(linearToSrgb(srcTex.SampleLevel(linearSamp, i.uv, 0).rgb)).yz;
}
)";

bool CompileSdrShader(const char* entry, const char* target, ID3DBlob** out_blob, std::string& out_err) {
    Microsoft::WRL::ComPtr<ID3DBlob> err_blob;
    HRESULT hr = D3DCompile(kSdrNv12Hlsl,
                            strlen(kSdrNv12Hlsl),
                            "sdr_nv12.hlsl",
                            nullptr,
                            nullptr,
                            entry,
                            target,
                            D3DCOMPILE_OPTIMIZATION_LEVEL3,
                            0,
                            out_blob,
                            &err_blob);
    if (FAILED(hr)) {
        out_err = std::string("D3DCompile(") + entry + ") failed: " +
                  (err_blob ? std::string(static_cast<const char*>(err_blob->GetBufferPointer()),
                                          err_blob->GetBufferSize())
                            : "unknown");
        return false;
    }
    return true;
}

} // namespace

void SdrNv12Converter::Shutdown() {
    cached_srv_.Reset();
    cached_src_.Reset();
    linear_sampler_.Reset();
    ps_uv_.Reset();
    ps_y_.Reset();
    vs_.Reset();
    rtv_uv_.Reset();
    rtv_y_.Reset();
    nv12_tex_.Reset();
    device_.Reset();
}

bool SdrNv12Converter::Initialize(ID3D11Device* device,
                                  uint32_t width,
                                  uint32_t height,
                                  bool input_is_linear_f16,
                                  std::string& out_error) {
    Shutdown();
    if (!device || width == 0 || height == 0) {
        out_error = "Invalid SdrNv12Converter arguments";
        return false;
    }
    device_ = device;
    width_ = width;
    height_ = height;

    Microsoft::WRL::ComPtr<ID3DBlob> vs_blob, ps_y_blob, ps_uv_blob;
    const char* y_entry = input_is_linear_f16 ? "PSY_Linear" : "PSY_Srgb";
    const char* uv_entry = input_is_linear_f16 ? "PSUV_Linear" : "PSUV_Srgb";
    if (!CompileSdrShader("VSMain", "vs_5_0", &vs_blob, out_error) ||
        !CompileSdrShader(y_entry, "ps_5_0", &ps_y_blob, out_error) ||
        !CompileSdrShader(uv_entry, "ps_5_0", &ps_uv_blob, out_error)) {
        return false;
    }

    if (FAILED(device->CreateVertexShader(vs_blob->GetBufferPointer(), vs_blob->GetBufferSize(), nullptr, &vs_)) ||
        FAILED(device->CreatePixelShader(ps_y_blob->GetBufferPointer(), ps_y_blob->GetBufferSize(), nullptr, &ps_y_)) ||
        FAILED(device->CreatePixelShader(ps_uv_blob->GetBufferPointer(), ps_uv_blob->GetBufferSize(), nullptr, &ps_uv_))) {
        out_error = "Failed to create SDR NV12 shaders";
        return false;
    }

    D3D11_SAMPLER_DESC sdesc{};
    sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sdesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    sdesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    if (FAILED(device->CreateSamplerState(&sdesc, &linear_sampler_))) {
        out_error = "CreateSamplerState failed";
        return false;
    }

    D3D11_TEXTURE2D_DESC ndesc{};
    ndesc.Width = width;
    ndesc.Height = height;
    ndesc.MipLevels = 1;
    ndesc.ArraySize = 1;
    ndesc.Format = DXGI_FORMAT_NV12;
    ndesc.SampleDesc.Count = 1;
    ndesc.Usage = D3D11_USAGE_DEFAULT;
    ndesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(device->CreateTexture2D(&ndesc, nullptr, &nv12_tex_))) {
        out_error = "CreateTexture2D(DXGI_FORMAT_NV12) failed";
        return false;
    }

    D3D11_RENDER_TARGET_VIEW_DESC rtv_y_desc{};
    rtv_y_desc.Format = DXGI_FORMAT_R8_UNORM;
    rtv_y_desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
    if (FAILED(device->CreateRenderTargetView(nv12_tex_.Get(), &rtv_y_desc, &rtv_y_))) {
        out_error = "CreateRenderTargetView(NV12 Y) failed";
        return false;
    }

    D3D11_RENDER_TARGET_VIEW_DESC rtv_uv_desc{};
    rtv_uv_desc.Format = DXGI_FORMAT_R8G8_UNORM;
    rtv_uv_desc.ViewDimension = D3D11_RTV_DIMENSION_TEXTURE2D;
    if (FAILED(device->CreateRenderTargetView(nv12_tex_.Get(), &rtv_uv_desc, &rtv_uv_))) {
        out_error = "CreateRenderTargetView(NV12 UV) failed";
        return false;
    }

    return true;
}

ID3D11Texture2D* SdrNv12Converter::Convert(ID3D11DeviceContext* ctx, ID3D11Texture2D* src_tex) {
    if (!ctx || !src_tex || !nv12_tex_) return nullptr;

    if (cached_src_.Get() != src_tex || !cached_srv_) {
        cached_srv_.Reset();
        cached_src_ = src_tex;
        if (FAILED(device_->CreateShaderResourceView(src_tex, nullptr, &cached_srv_))) {
            return nullptr;
        }
    }

    ID3D11ShaderResourceView* srvs[] = {cached_srv_.Get()};
    ID3D11SamplerState* samps[] = {linear_sampler_.Get()};
    ctx->IASetInputLayout(nullptr);
    ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    ctx->VSSetShader(vs_.Get(), nullptr, 0);
    ctx->PSSetShaderResources(0, 1, srvs);
    ctx->PSSetSamplers(0, 1, samps);

    // Pass 1: Full-res Y plane
    D3D11_VIEWPORT vp_y{0.0f, 0.0f, static_cast<float>(width_), static_cast<float>(height_), 0.0f, 1.0f};
    ID3D11RenderTargetView* rtvs_y[] = {rtv_y_.Get()};
    ctx->RSSetViewports(1, &vp_y);
    ctx->OMSetRenderTargets(1, rtvs_y, nullptr);
    ctx->PSSetShader(ps_y_.Get(), nullptr, 0);
    ctx->Draw(3, 0);

    // Pass 2: Half-res UV plane
    D3D11_VIEWPORT vp_uv{0.0f, 0.0f, static_cast<float>(width_ / 2), static_cast<float>(height_ / 2), 0.0f, 1.0f};
    ID3D11RenderTargetView* rtvs_uv[] = {rtv_uv_.Get()};
    ctx->RSSetViewports(1, &vp_uv);
    ctx->OMSetRenderTargets(1, rtvs_uv, nullptr);
    ctx->PSSetShader(ps_uv_.Get(), nullptr, 0);
    ctx->Draw(3, 0);

    ID3D11RenderTargetView* null_rtv[] = {nullptr};
    ID3D11ShaderResourceView* null_srv[] = {nullptr};
    ctx->OMSetRenderTargets(1, null_rtv, nullptr);
    ctx->PSSetShaderResources(0, 1, null_srv);
    return nv12_tex_.Get();
}

} // namespace nn::win
