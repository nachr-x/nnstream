#include "display_manager.hpp"

#include <algorithm>
#include <cwctype>
#include <iostream>
#include <set>
#include <tuple>

#include <setupapi.h>
#include <winioctl.h>

namespace nn::win {

namespace {

// ZakoVDD WDF control device interface GUID {DA9F8C2B-7E4F-49A1-9D4E-6F2B0E1A0C4D}
constexpr GUID kZakoVddControlGuid = {
    0xDA9F8C2B, 0x7E4F, 0x49A1, {0x9D, 0x4E, 0x6F, 0x2B, 0x0E, 0x1A, 0x0C, 0x4D}};

constexpr DWORD kIoctlZakoVddCommand =
    CTL_CODE(FILE_DEVICE_UNKNOWN, 0x800, METHOD_BUFFERED, FILE_WRITE_DATA);

std::wstring ToLower(std::wstring s) {
    std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) { return static_cast<wchar_t>(std::towlower(c)); });
    return s;
}

std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), -1, nullptr, 0, nullptr, nullptr);
    if (len <= 1) return {};
    std::string out(static_cast<size_t>(len - 1), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), -1, out.data(), len, nullptr, nullptr);
    return out;
}

std::wstring FindZakoVddDevicePath() {
    HDEVINFO dev_info = SetupDiGetClassDevsW(
        &kZakoVddControlGuid, nullptr, nullptr, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (dev_info == INVALID_HANDLE_VALUE) {
        return {};
    }

    std::wstring result;
    SP_DEVICE_INTERFACE_DATA if_data{};
    if_data.cbSize = sizeof(if_data);
    if (SetupDiEnumDeviceInterfaces(dev_info, nullptr, &kZakoVddControlGuid, 0, &if_data)) {
        DWORD req_size = 0;
        SetupDiGetDeviceInterfaceDetailW(dev_info, &if_data, nullptr, 0, &req_size, nullptr);
        if (req_size > 0) {
            std::vector<uint8_t> buf(req_size);
            auto* detail = reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(buf.data());
            detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);
            if (SetupDiGetDeviceInterfaceDetailW(dev_info, &if_data, detail, req_size, nullptr, nullptr)) {
                result = detail->DevicePath;
            }
        }
    }
    SetupDiDestroyDeviceInfoList(dev_info);
    return result;
}

bool QueryTargetAndAdapterInfo(const DISPLAYCONFIG_PATH_INFO& path,
                               std::wstring& out_friendly_name,
                               std::wstring& out_device_path,
                               std::wstring& out_adapter_path) {
    DISPLAYCONFIG_TARGET_DEVICE_NAME target_name{};
    target_name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
    target_name.header.size = sizeof(target_name);
    target_name.header.adapterId = path.targetInfo.adapterId;
    target_name.header.id = path.targetInfo.id;

    if (DisplayConfigGetDeviceInfo(&target_name.header) != ERROR_SUCCESS) {
        return false;
    }
    out_friendly_name = target_name.monitorFriendlyDeviceName;
    out_device_path = target_name.monitorDevicePath;

    DISPLAYCONFIG_ADAPTER_NAME adapter_name{};
    adapter_name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
    adapter_name.header.size = sizeof(adapter_name);
    adapter_name.header.adapterId = path.targetInfo.adapterId;
    if (DisplayConfigGetDeviceInfo(&adapter_name.header) == ERROR_SUCCESS) {
        out_adapter_path = adapter_name.adapterDevicePath;
    } else {
        out_adapter_path.clear();
    }
    return true;
}

std::wstring QuerySourceGdiName(const DISPLAYCONFIG_PATH_INFO& path) {
    DISPLAYCONFIG_SOURCE_DEVICE_NAME source_name{};
    source_name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
    source_name.header.size = sizeof(source_name);
    source_name.header.adapterId = path.sourceInfo.adapterId;
    source_name.header.id = path.sourceInfo.id;
    if (DisplayConfigGetDeviceInfo(&source_name.header) != ERROR_SUCCESS) {
        return L"";
    }
    return source_name.viewGdiDeviceName;
}

bool HasSupportedDisplayMode(const std::wstring& gdi_device,
                             uint32_t width,
                             uint32_t height,
                             uint32_t req_fps) {
    if (gdi_device.empty() || width == 0 || height == 0) {
        return false;
    }
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    for (DWORD i = 0; EnumDisplaySettingsW(gdi_device.c_str(), i, &mode); ++i) {
        if (mode.dmPelsWidth != width || mode.dmPelsHeight != height) continue;
        if (mode.dmBitsPerPel != 0 && mode.dmBitsPerPel < 32) continue;
        if (mode.dmDisplayFrequency == 0) continue;
        if (req_fps == 0 || mode.dmDisplayFrequency == req_fps) {
            return true;
        }
    }
    return false;
}

std::wstring BuildZakoSetModesCommand(uint32_t target_w, uint32_t target_h, uint32_t target_fps) {
    // ZakoVDD SETMODES format: "SETMODES WxHxR,WxHxR,..." (index 0 = preferred mode, <= 96 modes, <= 2048 wchar_t).
    constexpr size_t kMaxModes = 96;
    constexpr size_t kMaxChars = 1800;

    std::vector<std::tuple<uint32_t, uint32_t, uint32_t>> modes;
    std::set<std::tuple<uint32_t, uint32_t, uint32_t>> seen;
    auto push_mode = [&](uint32_t w, uint32_t h, uint32_t fps) {
        if (w == 0 || h == 0 || fps == 0 || modes.size() >= kMaxModes) return;
        auto key = std::make_tuple(w, h, fps);
        if (seen.insert(key).second) {
            modes.push_back(key);
        }
    };

    const uint32_t effective_fps = target_fps > 0 ? target_fps : 60u;
    if (target_w > 0 && target_h > 0) {
        push_mode(target_w, target_h, effective_fps);
        for (uint32_t hz : {30u, 60u, 90u, 120u, 144u}) {
            push_mode(target_w, target_h, hz);
        }
    }

    const std::pair<uint32_t, uint32_t> standard_res[] = {
        {1920u, 1080u},
        {2560u, 1440u},
        {3840u, 2160u},
        {5120u, 2880u},
        {1366u, 768u},
        {800u, 600u},
    };
    for (const auto& [w, h] : standard_res) {
        for (uint32_t hz : {30u, 60u, 90u, 120u, 144u, 165u, 240u}) {
            push_mode(w, h, hz);
        }
    }

    std::wstring cmd = L"SETMODES ";
    bool first = true;
    for (const auto& [w, h, hz] : modes) {
        std::wstring token = std::to_wstring(w) + L"x" + std::to_wstring(h) + L"x" + std::to_wstring(hz);
        if (cmd.size() + token.size() + 2 > kMaxChars) {
            break;
        }
        if (!first) {
            cmd.push_back(L',');
        }
        cmd += token;
        first = false;
    }
    return cmd;
}

uint32_t SelectBestSupportedRefreshHz(const std::wstring& gdi_device,
                                      uint32_t width,
                                      uint32_t height,
                                      uint32_t req_fps) {
    uint32_t best_ge = 0;
    uint32_t best_lt = 0;
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    for (DWORD i = 0; EnumDisplaySettingsW(gdi_device.c_str(), i, &mode); ++i) {
        if (mode.dmPelsWidth != width || mode.dmPelsHeight != height) continue;
        if (mode.dmBitsPerPel != 0 && mode.dmBitsPerPel < 32) continue;
        const uint32_t hz = mode.dmDisplayFrequency;
        if (hz == 0) continue;
        if (hz == req_fps) {
            return req_fps;
        }
        if (hz > req_fps) {
            if (best_ge == 0 || hz < best_ge) {
                best_ge = hz;
            }
        } else {
            if (hz > best_lt) {
                best_lt = hz;
            }
        }
    }
    if (best_ge != 0) return best_ge;
    if (best_lt != 0) return best_lt;
    return req_fps;
}

void ApplyBestDisplayModeInMemory(const std::wstring& gdi_device,
                                  uint32_t width,
                                  uint32_t height,
                                  uint32_t req_fps,
                                  const char* phase) {
    if (gdi_device.empty() || width == 0 || height == 0 || req_fps == 0) {
        return;
    }
    const uint32_t target_hz = SelectBestSupportedRefreshHz(gdi_device, width, height, req_fps);
    if (target_hz != req_fps) {
        std::cout << "[DisplayManager] " << phase << ": requested " << width << "x" << height << "@" << req_fps
                  << "Hz not in driver mode table; using closest supported " << target_hz
                  << "Hz (host frame pacer will cap to " << req_fps << " FPS).\n";
    }

    DEVMODEW dm{};
    dm.dmSize = sizeof(dm);
    if (!EnumDisplaySettingsW(gdi_device.c_str(), ENUM_CURRENT_SETTINGS, &dm)) {
        return;
    }
    if (dm.dmPelsWidth == width && dm.dmPelsHeight == height && dm.dmDisplayFrequency == target_hz) {
        return;
    }

    // Apply in-memory ONLY (flags=0, NEVER CDS_UPDATEREGISTRY which reloads saved multi-monitor
    // profiles and re-enables the HDMI dummy plug!).
    dm.dmPelsWidth = width;
    dm.dmPelsHeight = height;
    dm.dmDisplayFrequency = target_hz;
    dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
    LONG res = ChangeDisplaySettingsExW(gdi_device.c_str(), &dm, nullptr, 0, nullptr);
    std::cout << "[DisplayManager] ChangeDisplaySettingsExW(" << phase << ", " << WideToUtf8(gdi_device) << ", "
              << width << "x" << height << "@" << target_hz << "Hz) -> " << res << "\n";
    if (res == DISP_CHANGE_SUCCESSFUL) {
        Sleep(200);
    }
}

} // namespace

DisplayManager::~DisplayManager() {
    RestoreOriginalTopology();
}

bool DisplayManager::HasZakoVddInterface() const {
    return !FindZakoVddDevicePath().empty();
}

bool DisplayManager::SendZakoVddCommand(const std::wstring& cmd) const {
    const std::wstring dev_path = FindZakoVddDevicePath();
    if (dev_path.empty()) {
        return false;
    }
    HANDLE h = CreateFileW(dev_path.c_str(),
                           GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE,
                           nullptr,
                           OPEN_EXISTING,
                           FILE_ATTRIBUTE_NORMAL,
                           nullptr);
    if (h == INVALID_HANDLE_VALUE) {
        std::cerr << "[DisplayManager] CreateFileW(ZakoVDD) failed, err=" << GetLastError() << "\n";
        return false;
    }

    DWORD bytes_returned = 0;
    const DWORD in_bytes = static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t));
    BOOL ok = DeviceIoControl(h,
                              kIoctlZakoVddCommand,
                              const_cast<wchar_t*>(cmd.c_str()),
                              in_bytes,
                              nullptr,
                              0,
                              &bytes_returned,
                              nullptr);
    const DWORD err = ok ? 0 : GetLastError();
    CloseHandle(h);
    const std::string cmd_utf8 = WideToUtf8(cmd);
    const std::string log_cmd = cmd_utf8.size() > 72 ? (cmd_utf8.substr(0, 72) + "...") : cmd_utf8;
    std::cout << "[DisplayManager] ZakoVDD IOCTL '" << log_cmd << "' -> "
              << (ok ? "OK" : ("FAIL err=" + std::to_string(err))) << "\n";
    return ok != FALSE;
}

int DisplayManager::VirtualDisplayPriority(const std::wstring& friendly_name,
                                           const std::wstring& device_path,
                                           const std::wstring& adapter_path) {
    const std::wstring f = ToLower(friendly_name);
    const std::wstring p = ToLower(device_path);
    const std::wstring a = ToLower(adapter_path);
    const std::wstring all = f + L"|" + p + L"|" + a;

    // Prefer ZakoVDD / MTT VDD / SudoVDA (native 4K/5K 120Hz HDR support).
    if (all.find(L"zako") != std::wstring::npos || all.find(L"zak2333") != std::wstring::npos) return 100;
    if (all.find(L"mttvdd") != std::wstring::npos || all.find(L"sudovda") != std::wstring::npos ||
        all.find(L"sudomaker") != std::wstring::npos) return 90;
    if (all.find(L"virtual") != std::wstring::npos || all.find(L"vdd") != std::wstring::npos ||
        all.find(L"idd") != std::wstring::npos) return 70;
    if (all.find(L"parsec") != std::wstring::npos) return 50;
    if (all.find(L"gameviewer") != std::wstring::npos) return 20;
    if (a.find(L"root#display") != std::wstring::npos) return 40;
    return 0;
}

bool DisplayManager::IsVirtualDisplayName(const std::wstring& friendly_name,
                                          const std::wstring& device_path,
                                          const std::wstring& adapter_path) {
    return VirtualDisplayPriority(friendly_name, device_path, adapter_path) > 0;
}

bool DisplayManager::HasVirtualDisplayDriver() const {
    if (HasZakoVddInterface()) {
        return true;
    }
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS) {
        return false;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(num_paths);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(num_modes);
    if (QueryDisplayConfig(QDC_ALL_PATHS, &num_paths, paths.data(), &num_modes, modes.data(), nullptr) !=
        ERROR_SUCCESS) {
        return false;
    }
    for (UINT32 i = 0; i < num_paths; ++i) {
        if (!paths[i].targetInfo.targetAvailable) continue;
        std::wstring friendly, dev_path, adapter_path;
        if (QueryTargetAndAdapterInfo(paths[i], friendly, dev_path, adapter_path) &&
            IsVirtualDisplayName(friendly, dev_path, adapter_path)) {
            return true;
        }
    }
    return false;
}

bool DisplayManager::SaveCurrentTopology() {
    if (has_saved_topology_) {
        return true;
    }
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS) {
        return false;
    }
    saved_paths_.resize(num_paths);
    saved_modes_.resize(num_modes);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS,
                           &num_paths,
                           saved_paths_.data(),
                           &num_modes,
                           saved_modes_.data(),
                           nullptr) != ERROR_SUCCESS) {
        saved_paths_.clear();
        saved_modes_.clear();
        return false;
    }
    saved_paths_.resize(num_paths);
    saved_modes_.resize(num_modes);
    has_saved_topology_ = true;
    return true;
}

void DisplayManager::TrySetHdrOnPrimary(bool enable_hdr) {
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS || num_paths == 0) {
        return;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(num_paths);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(num_modes);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &num_paths, paths.data(), &num_modes, modes.data(), nullptr) !=
        ERROR_SUCCESS) {
        return;
    }

    DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO get_hdr{};
    get_hdr.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO;
    get_hdr.header.size = sizeof(get_hdr);
    get_hdr.header.adapterId = paths[0].targetInfo.adapterId;
    get_hdr.header.id = paths[0].targetInfo.id;
    if (DisplayConfigGetDeviceInfo(&get_hdr.header) != ERROR_SUCCESS) {
        return;
    }
    if (!get_hdr.advancedColorSupported) {
        std::cout << "[DisplayManager] Active display does not report HDR support.\n";
        return;
    }
    const bool already_on = (get_hdr.advancedColorEnabled != 0);
    if (already_on == enable_hdr) {
        std::cout << "[DisplayManager] Windows HDR already " << (enable_hdr ? "ON" : "OFF") << ".\n";
        return;
    }

    DISPLAYCONFIG_SET_ADVANCED_COLOR_STATE set_hdr{};
    set_hdr.header.type = DISPLAYCONFIG_DEVICE_INFO_SET_ADVANCED_COLOR_STATE;
    set_hdr.header.size = sizeof(set_hdr);
    set_hdr.header.adapterId = paths[0].targetInfo.adapterId;
    set_hdr.header.id = paths[0].targetInfo.id;
    set_hdr.enableAdvancedColor = enable_hdr ? 1 : 0;
    LONG st = DisplayConfigSetDeviceInfo(&set_hdr.header);
    std::cout << "[DisplayManager] Set Windows HDR=" << (enable_hdr ? "ON" : "OFF") << " status=" << st << "\n";
}

bool DisplayManager::HasPendingVirtualDisplay() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return has_saved_topology_ || created_zako_monitor_;
}

std::wstring DisplayManager::ActivePrimaryDeviceName() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return active_primary_device_;
}

bool DisplayManager::HasAvailableZakoTarget() const {
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS || num_paths == 0) {
        return false;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(num_paths);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(num_modes);
    if (QueryDisplayConfig(QDC_ALL_PATHS, &num_paths, paths.data(), &num_modes, modes.data(), nullptr) !=
        ERROR_SUCCESS) {
        return false;
    }
    for (UINT32 i = 0; i < num_paths; ++i) {
        if (!paths[i].targetInfo.targetAvailable) continue;
        std::wstring friendly, dev_path, adapter_path;
        if (QueryTargetAndAdapterInfo(paths[i], friendly, dev_path, adapter_path) &&
            VirtualDisplayPriority(friendly, dev_path, adapter_path) >= 70) {
            return true;
        }
    }
    return false;
}

bool DisplayManager::IsVirtualDisplaySolePrimary(std::wstring& out_gdi_name, std::string& out_friendly_name) const {
    out_gdi_name.clear();
    out_friendly_name.clear();
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS || num_paths != 1) {
        return false;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(num_paths);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(num_modes);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &num_paths, paths.data(), &num_modes, modes.data(), nullptr) !=
            ERROR_SUCCESS ||
        num_paths != 1) {
        return false;
    }
    std::wstring friendly, dev_path, adapter_path;
    if (!QueryTargetAndAdapterInfo(paths[0], friendly, dev_path, adapter_path)) {
        return false;
    }
    if (VirtualDisplayPriority(friendly, dev_path, adapter_path) < 70) {
        return false;
    }
    if (paths[0].sourceInfo.modeInfoIdx < num_modes &&
        modes[paths[0].sourceInfo.modeInfoIdx].infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) {
        const auto& pos = modes[paths[0].sourceInfo.modeInfoIdx].sourceMode.position;
        if (pos.x != 0 || pos.y != 0) {
            return false;
        }
    }
    out_gdi_name = QuerySourceGdiName(paths[0]);
    out_friendly_name = WideToUtf8(friendly);
    return !out_gdi_name.empty();
}

bool DisplayManager::ApplyStreamDisplay(const DisplayModeRequest& req, std::string& out_error) {
    std::lock_guard<std::mutex> lock(mutex_);
    return ApplyStreamDisplayLocked(req, false, out_error);
}

bool DisplayManager::EnsureExclusiveVirtualDisplayActive(const DisplayModeRequest& req, std::string& out_error) {
    out_error.clear();
    if (!req.exclusive_virtual_display) {
        return false;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    if (!has_saved_topology_ && !created_zako_monitor_) {
        return false;
    }
    std::wstring sole_gdi;
    std::string sole_name;
    if (IsVirtualDisplaySolePrimary(sole_gdi, sole_name)) {
        active_primary_device_ = sole_gdi;
        return false;
    }
    std::cout << "[DisplayManager] Virtual display is no longer the sole primary display "
                 "(e.g. post-logon topology reset); re-applying exclusive virtual display...\n";
    return ApplyStreamDisplayLocked(req, true, out_error);
}

bool DisplayManager::ApplyStreamDisplayLocked(const DisplayModeRequest& req,
                                            bool is_reassert,
                                            std::string& out_error) {
    // Align custom dimensions down to even numbers for 4:2:0 (NV12 / P010) hardware encoders.
    uint32_t target_w = req.width;
    uint32_t target_h = req.height;
    if (target_w > 0 && (target_w & 1u) != 0) {
        target_w -= 1u;
    }
    if (target_h > 0 && (target_h & 1u) != 0) {
        target_h -= 1u;
    }
    if ((target_w != req.width || target_h != req.height) && req.width > 0 && req.height > 0) {
        std::cout << "[DisplayManager] Aligned odd requested resolution " << req.width << "x" << req.height
                  << " -> " << target_w << "x" << target_h << " for 4:2:0/P010 hardware encoding.\n";
    }
    const uint32_t target_fps = req.fps;
    bool sent_zako_setmodes = false;

    // Fast path: if the virtual display is already kept warm as the sole (0,0) primary display,
    // reuse it directly with ZERO CREATEMONITOR and ZERO SetDisplayConfig topology churn!
    // This avoids Windows 11 Explorer auto-hide taskbar AppBar race conditions and cuts reconnect time to <200ms.
    if (!is_reassert && req.exclusive_virtual_display) {
        std::wstring warm_gdi;
        std::string warm_name;
        if (IsVirtualDisplaySolePrimary(warm_gdi, warm_name)) {
            if (target_w > 0 && target_h > 0 &&
                !HasSupportedDisplayMode(warm_gdi, target_w, target_h, target_fps) &&
                HasZakoVddInterface()) {
                std::cout << "[DisplayManager] Warm virtual display lacks " << target_w << "x" << target_h << "@"
                          << target_fps << "Hz; updating ZakoVDD live modes via SETMODES...\n";
                if (SendZakoVddCommand(BuildZakoSetModesCommand(target_w, target_h, target_fps))) {
                    sent_zako_setmodes = true;
                    Sleep(700);
                }
            }

            if (IsVirtualDisplaySolePrimary(warm_gdi, warm_name)) {
                active_primary_device_ = warm_gdi;
                std::cout << "[DisplayManager] Reusing warm virtual display '" << warm_name
                          << "' (" << WideToUtf8(warm_gdi) << ") - zero topology switch!\n";

                TrySetHdrOnPrimary(req.enable_hdr);
                ApplyBestDisplayModeInMemory(active_primary_device_, target_w, target_h, target_fps, "warm reuse");
                return true;
            }
        }
    }

    if (!is_reassert) {
        SaveCurrentTopology();
    }

    // If ZakoVDD is present and no virtual monitor target is currently attached, create one now.
    // Wait a full 900ms after CREATEMONITOR so Windows PnP & Explorer finish the transient arrival
    // before we switch topology exclusively (prevents Explorer auto-hide taskbar AppBar race).
    bool created_here = false;
    if (!is_reassert && req.exclusive_virtual_display && HasZakoVddInterface()) {
        if (!HasAvailableZakoTarget()) {
            if (last_destroy_ms_ != 0) {
                const uint64_t now_ms = GetTickCount64();
                if (now_ms >= last_destroy_ms_ && (now_ms - last_destroy_ms_) < 800ULL) {
                    const DWORD wait_ms = static_cast<DWORD>(800ULL - (now_ms - last_destroy_ms_));
                    std::cout << "[DisplayManager] Waiting " << wait_ms
                              << "ms for previous ZakoVDD teardown before CREATEMONITOR...\n";
                    Sleep(wait_ms);
                }
            }
            if (target_w > 0 && target_h > 0 && !sent_zako_setmodes) {
                SendZakoVddCommand(BuildZakoSetModesCommand(target_w, target_h, target_fps));
                sent_zako_setmodes = true;
            }
            if (SendZakoVddCommand(L"CREATEMONITOR")) {
                created_zako_monitor_ = true;
                created_here = true;
                Sleep(900);
            }
        } else if (target_w > 0 && target_h > 0 && !sent_zako_setmodes) {
            if (SendZakoVddCommand(BuildZakoSetModesCommand(target_w, target_h, target_fps))) {
                sent_zako_setmodes = true;
                Sleep(600);
            }
        }
    }

    int best_vdd_idx = -1;
    int best_priority = 0;
    bool best_is_active = false;
    std::string best_vdd_name;
    std::vector<DISPLAYCONFIG_PATH_INFO> paths;
    std::vector<DISPLAYCONFIG_MODE_INFO> modes;

    // Retry briefly in case ZakoVDD monitor takes an extra moment to report targetAvailable=true.
    for (int attempt = 0; attempt < 6; ++attempt) {
        UINT32 num_paths = 0;
        UINT32 num_modes = 0;
        if (GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS) {
            out_error = "GetDisplayConfigBufferSizes failed";
            return false;
        }
        paths.resize(num_paths);
        modes.resize(num_modes);
        if (QueryDisplayConfig(QDC_ALL_PATHS, &num_paths, paths.data(), &num_modes, modes.data(), nullptr) !=
            ERROR_SUCCESS) {
            out_error = "QueryDisplayConfig(QDC_ALL_PATHS) failed";
            return false;
        }
        paths.resize(num_paths);
        modes.resize(num_modes);

        best_vdd_idx = -1;
        best_priority = 0;
        best_is_active = false;
        best_vdd_name.clear();

        for (size_t i = 0; i < paths.size(); ++i) {
            std::wstring friendly, dev_path, adapter_path;
            if (!QueryTargetAndAdapterInfo(paths[i], friendly, dev_path, adapter_path)) {
                continue;
            }
            const int prio = VirtualDisplayPriority(friendly, dev_path, adapter_path);
            const bool is_active = (paths[i].flags & DISPLAYCONFIG_PATH_ACTIVE) != 0;
            if (paths[i].targetInfo.targetAvailable) {
                std::cout << "[DisplayManager] Path[" << i << "] avail=1"
                          << " active=" << (is_active ? 1 : 0)
                          << " prio=" << prio
                          << " name='" << WideToUtf8(friendly) << "' dev='" << WideToUtf8(dev_path) << "'\n";
            }
            if (req.exclusive_virtual_display && paths[i].targetInfo.targetAvailable &&
                (prio > best_priority || (prio == best_priority && prio > 0 && is_active && !best_is_active))) {
                best_priority = prio;
                best_is_active = is_active;
                best_vdd_idx = static_cast<int>(i);
                best_vdd_name = WideToUtf8(friendly);
            }
        }

        if (best_vdd_idx >= 0 || !created_zako_monitor_) {
            break;
        }
        Sleep(250);
    }

    auto refresh_active_primary = [&]() {
        active_primary_device_.clear();
        DISPLAY_DEVICEW dd{};
        dd.cb = sizeof(dd);
        for (DWORD dev = 0; EnumDisplayDevicesW(nullptr, dev, &dd, 0); ++dev) {
            if ((dd.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0) {
                active_primary_device_ = dd.DeviceName;
                break;
            }
        }
        if (active_primary_device_.empty()) {
            UINT32 act_paths = 0;
            UINT32 act_modes = 0;
            if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &act_paths, &act_modes) == ERROR_SUCCESS &&
                act_paths > 0) {
                std::vector<DISPLAYCONFIG_PATH_INFO> ap(act_paths);
                std::vector<DISPLAYCONFIG_MODE_INFO> am(act_modes);
                if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &act_paths, ap.data(), &act_modes, am.data(), nullptr) ==
                    ERROR_SUCCESS) {
                    active_primary_device_ = QuerySourceGdiName(ap[0]);
                }
            }
        }
    };

    if (best_vdd_idx >= 0) {
        std::cout << "[DisplayManager] Switching exclusively to virtual display '" << best_vdd_name
                  << "' (prio=" << best_priority << ")...\n";
        DISPLAYCONFIG_PATH_INFO vdd_path = paths[static_cast<size_t>(best_vdd_idx)];
        vdd_path.flags = DISPLAYCONFIG_PATH_ACTIVE;

        // Build an explicit (0,0) primary source mode with target refresh rate so Windows
        // disables HDP-V105 (HDMI dummy plug), makes Zako HDR the SOLE active display at (0,0),
        // and migrates all open windows + taskbar onto Zako HDR atomically.
        DISPLAYCONFIG_MODE_INFO src_mode{};
        src_mode.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
        src_mode.id = vdd_path.sourceInfo.id;
        src_mode.adapterId = vdd_path.sourceInfo.adapterId;
        src_mode.sourceMode.width = target_w > 0 ? target_w : 3840;
        src_mode.sourceMode.height = target_h > 0 ? target_h : 2160;
        src_mode.sourceMode.pixelFormat = DISPLAYCONFIG_PIXELFORMAT_32BPP;
        src_mode.sourceMode.position = {0, 0};

        vdd_path.sourceInfo.modeInfoIdx = 0;
        vdd_path.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        if (target_fps > 0) {
            vdd_path.targetInfo.refreshRate.Numerator = target_fps;
            vdd_path.targetInfo.refreshRate.Denominator = 1;
        }

        LONG status = SetDisplayConfig(1,
                                       &vdd_path,
                                       1,
                                       &src_mode,
                                       SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
        if (status != ERROR_SUCCESS) {
            std::cerr << "[DisplayManager] Explicit source-mode SetDisplayConfig returned " << status
                      << ", retrying auto-mode SDC_USE_SUPPLIED_DISPLAY_CONFIG...\n";
            vdd_path.sourceInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            vdd_path.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            vdd_path.targetInfo.refreshRate.Numerator = 0;
            vdd_path.targetInfo.refreshRate.Denominator = 0;
            status = SetDisplayConfig(1,
                                      &vdd_path,
                                      0,
                                      nullptr,
                                      SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
        }
        if (status != ERROR_SUCCESS) {
            std::cerr << "[DisplayManager] Auto-mode SetDisplayConfig returned " << status
                      << ", retrying SDC_TOPOLOGY_SUPPLIED...\n";
            status = SetDisplayConfig(1,
                                      &vdd_path,
                                      0,
                                      nullptr,
                                      SDC_APPLY | SDC_TOPOLOGY_SUPPLIED | SDC_ALLOW_PATH_ORDER_CHANGES);
        }
        if (status != ERROR_SUCCESS) {
            if (created_here) {
                std::cout << "[DisplayManager] Destroying newly created ZakoVDD monitor after exclusive switch failure.\n";
                SendZakoVddCommand(L"DESTROYMONITOR");
                created_zako_monitor_ = false;
                Sleep(300);
            }
            if (!is_reassert) {
                has_saved_topology_ = false;
                saved_paths_.clear();
                saved_modes_.clear();
            }
            // Always refresh active_primary_device_ so DXGI captures the real active display instead of a stale GDI name.
            refresh_active_primary();
            out_error = "SetDisplayConfig (exclusive virtual display) failed with code " + std::to_string(status);
            return false;
        }
        Sleep(700); // Allow DWM / AMD driver / Explorer auto-hide taskbar migration to settle cleanly
    } else if (req.exclusive_virtual_display) {
        if (is_reassert) {
            std::cerr << "[DisplayManager] No available virtual display path found during reassert; "
                         "leaving current display unchanged.\n";
            refresh_active_primary();
            return false;
        }
        std::cerr << "[DisplayManager] No available virtual display path found; staying on current display.\n";
    }

    refresh_active_primary();

    TrySetHdrOnPrimary(req.enable_hdr);
    Sleep(250);
    ApplyBestDisplayModeInMemory(active_primary_device_, target_w, target_h, target_fps, "in-memory");

    // Log final active display topology for verification.
    UINT32 final_paths = 0, final_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &final_paths, &final_modes) == ERROR_SUCCESS &&
        final_paths > 0) {
        std::vector<DISPLAYCONFIG_PATH_INFO> fp(final_paths);
        std::vector<DISPLAYCONFIG_MODE_INFO> fm(final_modes);
        if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &final_paths, fp.data(), &final_modes, fm.data(), nullptr) ==
            ERROR_SUCCESS) {
            std::cout << "[DisplayManager] Active display count after switch: " << final_paths << "\n";
            for (UINT32 i = 0; i < final_paths; ++i) {
                std::wstring fn, dp, ap;
                QueryTargetAndAdapterInfo(fp[i], fn, dp, ap);
                std::wstring gdi = QuerySourceGdiName(fp[i]);
                LONG px = 0, py = 0;
                UINT32 pw = 0, ph = 0;
                if (fp[i].sourceInfo.modeInfoIdx < final_modes &&
                    fm[fp[i].sourceInfo.modeInfoIdx].infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) {
                    const auto& sm = fm[fp[i].sourceInfo.modeInfoIdx].sourceMode;
                    px = sm.position.x;
                    py = sm.position.y;
                    pw = sm.width;
                    ph = sm.height;
                }
                double hz = fp[i].targetInfo.refreshRate.Denominator > 0
                                ? static_cast<double>(fp[i].targetInfo.refreshRate.Numerator) /
                                      static_cast<double>(fp[i].targetInfo.refreshRate.Denominator)
                                : 0.0;
                std::cout << "[DisplayManager] Active[" << i << "] gdi='" << WideToUtf8(gdi) << "' name='"
                          << WideToUtf8(fn) << "' pos=(" << px << "," << py << ") " << pw << "x" << ph << "@" << hz
                          << "Hz\n";
            }
        }
    }
    return true;
}

void DisplayManager::RestoreOriginalTopology() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (has_saved_topology_ && !saved_paths_.empty()) {
        LONG st = SetDisplayConfig(static_cast<UINT32>(saved_paths_.size()),
                                   saved_paths_.data(),
                                   static_cast<UINT32>(saved_modes_.size()),
                                   saved_modes_.data(),
                                   SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES);
        std::cout << "[DisplayManager] Restored original display topology (status=" << st << ")\n";
        has_saved_topology_ = false;
        saved_paths_.clear();
        saved_modes_.clear();
        // Give Explorer ample time (900ms) to cleanly rebind the auto-hide taskbar AppBar to HDP-V105
        // BEFORE hot-unplugging Zako HDR, preventing the IDS_ALREADYAUTOHIDE taskbar race.
        Sleep(900);
    }
    if (created_zako_monitor_) {
        SendZakoVddCommand(L"DESTROYMONITOR");
        created_zako_monitor_ = false;
        last_destroy_ms_ = GetTickCount64();
    }
    active_primary_device_.clear();
}

uint16_t DisplayManager::QueryPrimarySdrWhiteNits() const {
    UINT32 num_paths = 0;
    UINT32 num_modes = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &num_paths, &num_modes) != ERROR_SUCCESS || num_paths == 0) {
        return 80;
    }
    std::vector<DISPLAYCONFIG_PATH_INFO> paths(num_paths);
    std::vector<DISPLAYCONFIG_MODE_INFO> modes(num_modes);
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &num_paths, paths.data(), &num_modes, modes.data(), nullptr) !=
        ERROR_SUCCESS) {
        return 80;
    }

    DISPLAYCONFIG_SDR_WHITE_LEVEL white_lvl{};
    white_lvl.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
    white_lvl.header.size = sizeof(white_lvl);
    white_lvl.header.adapterId = paths[0].targetInfo.adapterId;
    white_lvl.header.id = paths[0].targetInfo.id;

    if (DisplayConfigGetDeviceInfo(&white_lvl.header) != ERROR_SUCCESS || white_lvl.SDRWhiteLevel == 0) {
        return 80;
    }

    // Windows reports SDRWhiteLevel in units of (1/1000) * 80 nits (1000 = 80 nits, 3000 = 240 nits).
    uint32_t nits = static_cast<uint32_t>((static_cast<uint64_t>(white_lvl.SDRWhiteLevel) * 80ULL + 500ULL) / 1000ULL);
    nits = std::clamp<uint32_t>(nits, 80u, 480u);
    std::cout << "[DisplayManager] Primary SDR white level = " << nits
              << " nits (raw=" << white_lvl.SDRWhiteLevel << ")\n";
    return static_cast<uint16_t>(nits);
}

uint32_t DisplayManager::QueryActivePrimaryRefreshHz() const {
    std::wstring gdi_name;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        gdi_name = active_primary_device_;
    }
    DEVMODEW dm{};
    dm.dmSize = sizeof(dm);
    const wchar_t* dev = gdi_name.empty() ? nullptr : gdi_name.c_str();
    if (EnumDisplaySettingsW(dev, ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 0) {
        return dm.dmDisplayFrequency;
    }
    return 0;
}

} // namespace nn::win
