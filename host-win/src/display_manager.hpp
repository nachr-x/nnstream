#pragma once

#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

#include <windows.h>

namespace nn::win {

struct DisplayModeRequest {
    uint32_t width = 3840;
    uint32_t height = 2160;
    uint32_t fps = 120;
    bool exclusive_virtual_display = true;
    bool enable_hdr = false;
};

// Manages Windows display topology via CCD API (QueryDisplayConfig / SetDisplayConfig).
// Solves the HDMI dummy plug + virtual display conflict by disabling non-virtual outputs
// and promoting the virtual display to (0, 0) primary so Windows migrates all open windows.
class DisplayManager {
public:
    DisplayManager() = default;
    ~DisplayManager();

    DisplayManager(const DisplayManager&) = delete;
    DisplayManager& operator=(const DisplayManager&) = delete;

    bool HasVirtualDisplayDriver() const;

    // Saves current topology, activates exclusive virtual display (if requested and available),
    // and applies width x height @ fps.
    bool ApplyStreamDisplay(const DisplayModeRequest& req, std::string& out_error);

    // Checks whether the virtual display is still the sole (0,0) primary display.
    // If Windows reset topology (e.g. on WTS_SESSION_LOGON from Lock Screen), re-applies
    // exclusive virtual display without overwriting the saved original physical topology.
    // Returns true if a topology re-switch was performed.
    bool EnsureExclusiveVirtualDisplayActive(const DisplayModeRequest& req, std::string& out_error);

    // Restores the saved display topology captured before ApplyStreamDisplay.
    void RestoreOriginalTopology();

    // True when a virtual display topology change is currently active and awaiting eventual restore.
    bool HasPendingVirtualDisplay() const;

    // Returns the active GDI device name (e.g. L"\\\\.\\DISPLAY1") of the primary display.
    std::wstring ActivePrimaryDeviceName() const;

    // Queries Windows SDR content brightness level on the active primary display (in nits, e.g. 80..480).
    uint16_t QueryPrimarySdrWhiteNits() const;

    // Queries the active primary display's actual refresh rate in Hz (e.g. 60, 120, 144). Returns 0 if unknown.
    uint32_t QueryActivePrimaryRefreshHz() const;

private:
    bool ApplyStreamDisplayLocked(const DisplayModeRequest& req, bool is_reassert, std::string& out_error);
    bool SaveCurrentTopology();
    bool HasAvailableZakoTarget() const;
    bool IsVirtualDisplaySolePrimary(std::wstring& out_gdi_name, std::string& out_friendly_name) const;
    bool SendZakoVddCommand(const std::wstring& cmd) const;
    bool HasZakoVddInterface() const;
    static bool IsVirtualDisplayName(const std::wstring& friendly_name,
                                     const std::wstring& device_path,
                                     const std::wstring& adapter_path);
    static int VirtualDisplayPriority(const std::wstring& friendly_name,
                                      const std::wstring& device_path,
                                      const std::wstring& adapter_path);
    static void TrySetHdrOnPrimary(bool enable_hdr);

    mutable std::mutex mutex_;
    bool has_saved_topology_ = false;
    bool created_zako_monitor_ = false;
    uint64_t last_destroy_ms_ = 0;
    std::vector<DISPLAYCONFIG_PATH_INFO> saved_paths_;
    std::vector<DISPLAYCONFIG_MODE_INFO> saved_modes_;
    std::wstring active_primary_device_;
};

} // namespace nn::win
