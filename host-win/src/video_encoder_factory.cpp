#include "video_encoder.hpp"

#include "amf_encoder.hpp"
#include "nvenc_encoder.hpp"
#include "qsv_encoder.hpp"

#include <cstdio>
#include <dxgi.h>
#include <wrl/client.h>

namespace nn::win {

namespace {

std::string WideToUtf8(const wchar_t* wstr) {
    if (!wstr || !*wstr) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, wstr, -1, nullptr, 0, nullptr, nullptr);
    if (len <= 1) return {};
    std::string out(static_cast<size_t>(len - 1), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wstr, -1, out.data(), len, nullptr, nullptr);
    return out;
}

} // namespace

std::unique_ptr<IVideoEncoder> CreateVideoEncoderForDevice(ID3D11Device* d3d11_device, std::string& out_error) {
    if (!d3d11_device) {
        out_error = "Null D3D11 device passed to CreateVideoEncoderForDevice";
        return nullptr;
    }

    uint32_t vendor_id = 0;
    std::string adapter_name;
    Microsoft::WRL::ComPtr<IDXGIDevice> dxgi_dev;
    if (SUCCEEDED(d3d11_device->QueryInterface(IID_PPV_ARGS(&dxgi_dev))) && dxgi_dev) {
        Microsoft::WRL::ComPtr<IDXGIAdapter> adapter;
        if (SUCCEEDED(dxgi_dev->GetAdapter(&adapter)) && adapter) {
            DXGI_ADAPTER_DESC desc{};
            if (SUCCEEDED(adapter->GetDesc(&desc))) {
                vendor_id = desc.VendorId;
                adapter_name = WideToUtf8(desc.Description);
            }
        }
    }

    switch (vendor_id) {
        case 0x1002u: // AMD Radeon
            return std::make_unique<AmfEncoder>();
        case 0x8086u: // Intel Arc / UHD / Iris Xe
            return std::make_unique<QsvEncoder>();
        case 0x10DEu: // NVIDIA GeForce / Quadro / RTX
            return std::make_unique<NvencEncoder>();
        default: {
            char hex[32]{};
            std::snprintf(hex, sizeof(hex), "0x%04X", vendor_id);
            out_error = "Unsupported GPU adapter '" + adapter_name + "' (VendorId=" + hex +
                        "). Supported hardware encoders: AMD (AMF), Intel (OneVPL QSV), NVIDIA (NVENC).";
            return nullptr;
        }
    }
}

} // namespace nn::win
