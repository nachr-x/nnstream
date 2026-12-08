#include "audio_router.hpp"

#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>
#include <propidl.h>
#include <shlobj.h>
#include <wrl/client.h>

#include <algorithm>
#include <cwctype>
#include <filesystem>
#include <fstream>
#include <initializer_list>
#include <iostream>
#include <sstream>
#include <vector>

namespace nn::win {

namespace {

// Undocumented Windows Core Audio PolicyConfig COM interface (stable Windows 7 through Windows 11 24H2).
struct __declspec(uuid("870af99c-171d-4f9e-af0d-e63df40c2bc9")) CPolicyConfigClient;

struct DeviceShareMode;

struct __declspec(uuid("f8679f50-850a-41cf-9c72-430f290290c8")) IPolicyConfig : public IUnknown {
    virtual HRESULT STDMETHODCALLTYPE GetMixFormat(PCWSTR, WAVEFORMATEX**) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat(PCWSTR, INT, WAVEFORMATEX**) = 0;
    virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat(PCWSTR) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat(PCWSTR, WAVEFORMATEX*, WAVEFORMATEX*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod(PCWSTR, INT, PINT64, PINT64) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod(PCWSTR, PINT64) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetShareMode(PCWSTR, DeviceShareMode*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetShareMode(PCWSTR, DeviceShareMode*) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetPropertyValue(PCWSTR, const PROPERTYKEY&, PROPVARIANT*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetPropertyValue(PCWSTR, const PROPERTYKEY&, PROPVARIANT*) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(PCWSTR wszDeviceId, ERole eRole) = 0;
    virtual HRESULT STDMETHODCALLTYPE SetEndpointVisibility(PCWSTR, INT) = 0;
};

// Local PROPERTYKEY definitions to avoid INITGUID linker pitfalls.
constexpr PROPERTYKEY kPkeyDeviceFriendlyName = {
    {0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}},
    14};
constexpr PROPERTYKEY kPkeyDeviceInterfaceFriendlyName = {
    {0x026e516e, 0xb814, 0x414b, {0x83, 0xcd, 0x85, 0x6d, 0x6f, 0xef, 0x48, 0x22}},
    2};
constexpr PROPERTYKEY kPkeyEndpointParentDevice = {
    {0xb3f8fa53, 0x0004, 0x438e, {0x90, 0x03, 0x51, 0xa4, 0x6e, 0x13, 0x9b, 0xfc}},
    2};

class ScopedComInit {
public:
    ScopedComInit() {
        hr_ = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    }
    ~ScopedComInit() {
        if (SUCCEEDED(hr_)) {
            CoUninitialize();
        }
    }
    bool Ready() const {
        return SUCCEEDED(hr_) || hr_ == RPC_E_CHANGED_MODE;
    }

private:
    HRESULT hr_ = E_FAIL;
};

std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    if (len <= 0) return {};
    std::string out(static_cast<size_t>(len), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), out.data(), len, nullptr, nullptr);
    return out;
}

std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
    if (len <= 0) return {};
    std::wstring out(static_cast<size_t>(len), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), out.data(), len);
    return out;
}

std::wstring ToLower(std::wstring s) {
    std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) { return static_cast<wchar_t>(std::towlower(c)); });
    return s;
}

std::wstring Trim(const std::wstring& s) {
    size_t start = 0;
    while (start < s.size() && std::iswspace(s[start])) ++start;
    size_t end = s.size();
    while (end > start && std::iswspace(s[end - 1])) --end;
    return s.substr(start, end - start);
}

bool ContainsAny(const std::wstring& haystack_lower, std::initializer_list<const wchar_t*> needles) {
    for (const wchar_t* n : needles) {
        if (haystack_lower.find(n) != std::wstring::npos) {
            return true;
        }
    }
    return false;
}

std::wstring ReadDevicePropertyString(IPropertyStore* store, const PROPERTYKEY& key) {
    if (!store) return {};
    PROPVARIANT pv;
    PropVariantInit(&pv);
    std::wstring result;
    if (SUCCEEDED(store->GetValue(key, &pv))) {
        if (pv.vt == VT_LPWSTR && pv.pwszVal != nullptr) {
            result = pv.pwszVal;
        }
        PropVariantClear(&pv);
    }
    return result;
}

std::wstring GetProgramDataNnStreamDir() {
    PWSTR path = nullptr;
    std::wstring dir;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_ProgramData, 0, nullptr, &path)) && path) {
        dir = std::wstring(path) + L"\\nnStream";
        CoTaskMemFree(path);
    } else {
        dir = L"C:\\ProgramData\\nnStream";
    }
    CreateDirectoryW(dir.c_str(), nullptr);
    return dir;
}

bool FileExists(const std::wstring& path) {
    DWORD attrs = GetFileAttributesW(path.c_str());
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

int ScoreVirtualEndpoint(const std::wstring& friendly_lower,
                         const std::wstring& iface_lower,
                         const std::wstring& pnp_lower,
                         const std::wstring& preferred_lower) {
    const std::wstring combined = friendly_lower + L" | " + iface_lower + L" | " + pnp_lower;

    // Strictly exclude virtual microphone loopback endpoints and headset/chat endpoints
    // (e.g. "Steam Streaming Microphone" exposes a render endpoint alongside Speakers).
    if (ContainsAny(combined,
                    {L"steamstreamingmicrophone",
                     L"streaming microphone",
                     L"microphone",
                     L"hands-free",
                     L"headset",
                     L" - chat"})) {
        return 0;
    }

    if (!preferred_lower.empty() && combined.find(preferred_lower) != std::wstring::npos) {
        return 1000;
    }

    // Tier 1: Steam Streaming Speakers (WHQL signed, lowest latency, installed alongside Steam).
    if (ContainsAny(combined, {L"steamstreamingspeakers", L"steam streaming speakers"})) {
        return 100;
    }

    // Tier 2: VB-CABLE (WHQL signed, widely used standalone virtual audio cable).
    if (ContainsAny(combined, {L"vb-audio virtual cable", L"vb-cable", L"cable input"})) {
        return 90;
    }

    // Tier 3: Open-source / third-party virtual audio sinks.
    if (ContainsAny(combined, {L"root\\virtualaudiodriver", L"virtual audio driver"})) {
        return 85;
    }
    if (ContainsAny(combined,
                    {L"voicemeeter",
                     L"hi-fi cable",
                     L"virtual audio cable",
                     L"parsec virtual audio",
                     L"oculus virtual audio",
                     L"sunshine",
                     L"apollo",
                     L"gameviewer",
                     L"网易虚拟音频"})) {
        return 80;
    }

    return 0;
}

} // namespace

AudioRouter::~AudioRouter() {
    RestoreOriginalDefault();
}

std::wstring AudioRouter::RestoreStateFilePath() {
    return GetProgramDataNnStreamDir() + L"\\audio_restore.state";
}

bool AudioRouter::HasPersistedRestoreState() {
    return FileExists(RestoreStateFilePath());
}

AudioRouter::UserAudioOverrides AudioRouter::LoadUserOverrides() {
    UserAudioOverrides out{};
    const std::wstring ini_path = GetProgramDataNnStreamDir() + L"\\audio.ini";
    std::ifstream ifs{std::filesystem::path(ini_path)};
    if (!ifs.is_open()) {
        return out;
    }

    std::string line;
    while (std::getline(ifs, line)) {
        std::wstring wline = Trim(Utf8ToWide(line));
        if (wline.empty() || wline[0] == L'#' || wline[0] == L';') {
            continue;
        }
        const size_t eq = wline.find(L'=');
        if (eq == std::wstring::npos) {
            continue;
        }
        const std::wstring key = ToLower(Trim(wline.substr(0, eq)));
        const std::wstring val = Trim(wline.substr(eq + 1));
        if (key == L"disable_auto_routing") {
            const std::wstring vlow = ToLower(val);
            out.disable_auto_routing = (vlow == L"1" || vlow == L"true" || vlow == L"yes");
        } else if (key == L"preferred_virtual_device") {
            out.preferred_virtual_device = val;
        }
    }
    return out;
}

bool AudioRouter::PersistRestoreState(const SavedDefaults& saved) {
    const std::wstring final_path = RestoreStateFilePath();
    const std::wstring tmp_path = final_path + L".tmp";

    std::ofstream ofs{std::filesystem::path(tmp_path), std::ios::binary | std::ios::trunc};
    if (!ofs.is_open()) {
        return false;
    }
    ofs << "console=" << WideToUtf8(saved.console_id) << "\n";
    ofs << "multimedia=" << WideToUtf8(saved.multimedia_id) << "\n";
    ofs << "communications=" << WideToUtf8(saved.communications_id) << "\n";
    ofs << "routed_target=" << WideToUtf8(saved.routed_target_id) << "\n";
    ofs.flush();
    const bool ok = ofs.good();
    ofs.close();
    if (!ok) {
        DeleteFileW(tmp_path.c_str());
        return false;
    }

    if (!MoveFileExW(tmp_path.c_str(), final_path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(tmp_path.c_str());
        return false;
    }
    return true;
}

bool AudioRouter::LoadRestoreState(SavedDefaults& out_saved) {
    out_saved = {};
    const std::wstring path = RestoreStateFilePath();
    std::ifstream ifs{std::filesystem::path(path)};
    if (!ifs.is_open()) {
        return false;
    }

    bool any_field = false;
    std::string line;
    while (std::getline(ifs, line)) {
        std::wstring wline = Trim(Utf8ToWide(line));
        const size_t eq = wline.find(L'=');
        if (eq == std::wstring::npos) continue;
        const std::wstring key = ToLower(Trim(wline.substr(0, eq)));
        const std::wstring val = Trim(wline.substr(eq + 1));
        if (key == L"console") {
            out_saved.console_id = val;
            any_field = true;
        } else if (key == L"multimedia") {
            out_saved.multimedia_id = val;
            any_field = true;
        } else if (key == L"communications") {
            out_saved.communications_id = val;
            any_field = true;
        } else if (key == L"routed_target") {
            out_saved.routed_target_id = val;
            any_field = true;
        }
    }
    return any_field;
}

void AudioRouter::DeleteRestoreStateFile() {
    const std::wstring path = RestoreStateFilePath();
    DeleteFileW(path.c_str());
}

bool AudioRouter::QueryDefaultEndpointId(int role, std::wstring& out_id) {
    out_id.clear();
    ScopedComInit com;
    if (!com.Ready()) return false;

    Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&enumerator)))) {
        return false;
    }

    Microsoft::WRL::ComPtr<IMMDevice> device;
    if (FAILED(enumerator->GetDefaultAudioEndpoint(eRender, static_cast<ERole>(role), &device)) || !device) {
        return false;
    }

    LPWSTR id_str = nullptr;
    if (FAILED(device->GetId(&id_str)) || !id_str) {
        return false;
    }
    out_id = id_str;
    CoTaskMemFree(id_str);
    return !out_id.empty();
}

bool AudioRouter::IsEndpointActive(const std::wstring& device_id) {
    if (device_id.empty()) return false;
    ScopedComInit com;
    if (!com.Ready()) return false;

    Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&enumerator)))) {
        return false;
    }

    Microsoft::WRL::ComPtr<IMMDevice> device;
    if (FAILED(enumerator->GetDevice(device_id.c_str(), &device)) || !device) {
        return false;
    }

    DWORD state = 0;
    if (FAILED(device->GetState(&state))) {
        return false;
    }
    return state == DEVICE_STATE_ACTIVE;
}

bool AudioRouter::SetDefaultEndpointForRole(const std::wstring& device_id, int role) {
    if (device_id.empty()) return false;
    ScopedComInit com;
    if (!com.Ready()) return false;

    Microsoft::WRL::ComPtr<IPolicyConfig> policy;
    HRESULT hr = CoCreateInstance(__uuidof(CPolicyConfigClient),
                                  nullptr,
                                  CLSCTX_ALL,
                                  __uuidof(IPolicyConfig),
                                  reinterpret_cast<void**>(policy.GetAddressOf()));
    if (FAILED(hr) || !policy) {
        std::cerr << "[AudioRouter] CoCreateInstance(CPolicyConfigClient) failed hr=0x"
                  << std::hex << hr << std::dec << "\n";
        return false;
    }

    hr = policy->SetDefaultEndpoint(device_id.c_str(), static_cast<ERole>(role));
    if (FAILED(hr)) {
        std::cerr << "[AudioRouter] SetDefaultEndpoint(role=" << role << ") failed hr=0x"
                  << std::hex << hr << std::dec << "\n";
        return false;
    }
    return true;
}

bool AudioRouter::SetDefaultEndpointAllRoles(const std::wstring& device_id) {
    const bool ok_console = SetDefaultEndpointForRole(device_id, eConsole);
    const bool ok_media = SetDefaultEndpointForRole(device_id, eMultimedia);
    const bool ok_comm = SetDefaultEndpointForRole(device_id, eCommunications);
    return ok_console || ok_media || ok_comm;
}

bool AudioRouter::FindBestVirtualEndpoint(const UserAudioOverrides& overrides, EndpointInfo& out_ep) {
    out_ep = {};
    ScopedComInit com;
    if (!com.Ready()) return false;

    Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&enumerator)))) {
        return false;
    }

    Microsoft::WRL::ComPtr<IMMDeviceCollection> collection;
    if (FAILED(enumerator->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, &collection)) || !collection) {
        return false;
    }

    UINT count = 0;
    if (FAILED(collection->GetCount(&count))) {
        return false;
    }

    const std::wstring preferred_lower = ToLower(overrides.preferred_virtual_device);
    EndpointInfo best{};

    for (UINT i = 0; i < count; ++i) {
        Microsoft::WRL::ComPtr<IMMDevice> dev;
        if (FAILED(collection->Item(i, &dev)) || !dev) continue;

        LPWSTR id_str = nullptr;
        if (FAILED(dev->GetId(&id_str)) || !id_str) continue;
        EndpointInfo ep{};
        ep.id = id_str;
        CoTaskMemFree(id_str);

        Microsoft::WRL::ComPtr<IPropertyStore> store;
        if (SUCCEEDED(dev->OpenPropertyStore(STGM_READ, &store)) && store) {
            ep.friendly_name = ReadDevicePropertyString(store.Get(), kPkeyDeviceFriendlyName);
            ep.interface_name = ReadDevicePropertyString(store.Get(), kPkeyDeviceInterfaceFriendlyName);
            ep.parent_pnp_id = ReadDevicePropertyString(store.Get(), kPkeyEndpointParentDevice);
        }

        ep.virtual_score = ScoreVirtualEndpoint(ToLower(ep.friendly_name),
                                                ToLower(ep.interface_name),
                                                ToLower(ep.parent_pnp_id),
                                                preferred_lower);
        if (ep.virtual_score > best.virtual_score) {
            best = std::move(ep);
        }
    }

    if (best.virtual_score > 0 && !best.id.empty()) {
        out_ep = std::move(best);
        return true;
    }
    return false;
}

void AudioRouter::RecoverFromCrashState() {
    std::lock_guard<std::mutex> lock(mutex_);
    SavedDefaults persisted{};
    if (!LoadRestoreState(persisted)) {
        return;
    }

    std::cout << "[AudioRouter] Detected leftover audio_restore.state from unexpected exit; restoring defaults...\n";
    bool restored_any = false;
    if (!persisted.console_id.empty() && IsEndpointActive(persisted.console_id)) {
        restored_any |= SetDefaultEndpointForRole(persisted.console_id, eConsole);
    }
    if (!persisted.multimedia_id.empty() && IsEndpointActive(persisted.multimedia_id)) {
        restored_any |= SetDefaultEndpointForRole(persisted.multimedia_id, eMultimedia);
    }
    if (!persisted.communications_id.empty() && IsEndpointActive(persisted.communications_id)) {
        restored_any |= SetDefaultEndpointForRole(persisted.communications_id, eCommunications);
    }

    if (restored_any) {
        std::cout << "[AudioRouter] Successfully recovered original default audio endpoint(s).\n";
    } else {
        std::cout << "[AudioRouter] Saved audio endpoint(s) no longer active; clearing stale restore state.\n";
    }
    DeleteRestoreStateFile();
}

bool AudioRouter::HasVirtualAudioDevice() const {
    const UserAudioOverrides overrides = LoadUserOverrides();
    if (overrides.disable_auto_routing) {
        return false;
    }
    EndpointInfo ep{};
    return FindBestVirtualEndpoint(overrides, ep);
}

bool AudioRouter::IsAudioRouted() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return routed_;
}

bool AudioRouter::RouteToVirtualLocked(const EndpointInfo& target, std::wstring& out_target_device_id) {
    if (routed_ && saved_.routed_target_id == target.id) {
        // Re-assert default endpoint in case Windows reset it (e.g. session logon).
        std::wstring cur_console;
        if (!QueryDefaultEndpointId(eConsole, cur_console) || cur_console != target.id) {
            SetDefaultEndpointAllRoles(target.id);
        }
        out_target_device_id = target.id;
        return true;
    }

    std::wstring cur_console;
    std::wstring cur_media;
    std::wstring cur_comm;
    const bool has_console = QueryDefaultEndpointId(eConsole, cur_console);
    QueryDefaultEndpointId(eMultimedia, cur_media);
    QueryDefaultEndpointId(eCommunications, cur_comm);

    // If Windows is already using this exact virtual endpoint as default (e.g. headless VM
    // where the virtual sink is the only audio device), lock capture to it without altering defaults.
    if (has_console && cur_console == target.id && !routed_) {
        std::cout << "[AudioRouter] Default audio endpoint is already virtual sink '"
                  << WideToUtf8(target.friendly_name) << "'; locking loopback directly.\n";
        out_target_device_id = target.id;
        return true;
    }

    if (!routed_) {
        saved_ = {};
        saved_.console_id = cur_console;
        saved_.multimedia_id = cur_media;
        saved_.communications_id = cur_comm;
        saved_.routed_target_id = target.id;
        PersistRestoreState(saved_);
    } else {
        saved_.routed_target_id = target.id;
        PersistRestoreState(saved_);
    }

    if (!SetDefaultEndpointAllRoles(target.id)) {
        if (!routed_) {
            DeleteRestoreStateFile();
            saved_ = {};
        }
        out_target_device_id.clear();
        return false;
    }

    routed_ = true;
    out_target_device_id = target.id;
    std::cout << "[AudioRouter] Routed host default audio to virtual sink '"
              << WideToUtf8(target.friendly_name) << "' (score=" << target.virtual_score << ").\n";
    return true;
}

bool AudioRouter::ApplyForStream(bool mute_host, bool allow_headless_fallback, std::wstring& out_target_device_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    out_target_device_id.clear();

    const UserAudioOverrides overrides = LoadUserOverrides();
    if (overrides.disable_auto_routing) {
        if (routed_) {
            RestoreOriginalDefaultLocked();
        }
        return true;
    }

    if (!mute_host) {
        // If previously routed only for mute_host (not headless fallback), restore now.
        if (routed_ && !routed_for_headless_fallback_) {
            RestoreOriginalDefaultLocked();
        }

        // Check if Windows currently has an active default render endpoint.
        std::wstring cur_console;
        if (QueryDefaultEndpointId(eConsole, cur_console) && IsEndpointActive(cur_console)) {
            if (routed_ && routed_for_headless_fallback_) {
                out_target_device_id = saved_.routed_target_id;
            }
            return true;
        }

        if (!allow_headless_fallback) {
            return true;
        }

        EndpointInfo best{};
        if (!FindBestVirtualEndpoint(overrides, best)) {
            std::cout << "[AudioRouter] No default render endpoint and no virtual audio sink found.\n";
            return false;
        }

        std::cout << "[AudioRouter] No default render endpoint (headless / exclusive VDD); activating virtual audio fallback.\n";
        const bool ok = RouteToVirtualLocked(best, out_target_device_id);
        if (ok && routed_) {
            routed_for_headless_fallback_ = true;
        }
        return ok;
    }

    // mute_host == true
    EndpointInfo best{};
    if (!FindBestVirtualEndpoint(overrides, best)) {
        std::cerr << "[AudioRouter] Host mute requested, but no virtual audio device is active on host.\n";
        return false;
    }

    const bool ok = RouteToVirtualLocked(best, out_target_device_id);
    if (ok) {
        routed_for_headless_fallback_ = false;
    }
    return ok;
}

bool AudioRouter::TryActivateHeadlessFallback(std::wstring& out_target_device_id) {
    std::lock_guard<std::mutex> lock(mutex_);
    out_target_device_id.clear();

    const UserAudioOverrides overrides = LoadUserOverrides();
    if (overrides.disable_auto_routing) {
        return false;
    }

    std::wstring cur_console;
    if (QueryDefaultEndpointId(eConsole, cur_console) && IsEndpointActive(cur_console)) {
        return false;
    }

    EndpointInfo best{};
    if (!FindBestVirtualEndpoint(overrides, best)) {
        return false;
    }

    std::cout << "[AudioRouter] Mid-stream default audio disappeared; switching to virtual audio fallback.\n";
    const bool ok = RouteToVirtualLocked(best, out_target_device_id);
    if (ok && routed_) {
        routed_for_headless_fallback_ = true;
    }
    return ok;
}

void AudioRouter::RestoreOriginalDefaultLocked() {
    SavedDefaults to_restore = saved_;
    const bool had_active_route = routed_;
    routed_ = false;
    routed_for_headless_fallback_ = false;
    saved_ = {};

    if (!had_active_route) {
        if (!LoadRestoreState(to_restore)) {
            return;
        }
    }

    bool restored_any = false;
    if (!to_restore.console_id.empty() && IsEndpointActive(to_restore.console_id)) {
        restored_any |= SetDefaultEndpointForRole(to_restore.console_id, eConsole);
    }
    if (!to_restore.multimedia_id.empty() && IsEndpointActive(to_restore.multimedia_id)) {
        restored_any |= SetDefaultEndpointForRole(to_restore.multimedia_id, eMultimedia);
    }
    if (!to_restore.communications_id.empty() && IsEndpointActive(to_restore.communications_id)) {
        restored_any |= SetDefaultEndpointForRole(to_restore.communications_id, eCommunications);
    }

    DeleteRestoreStateFile();

    if (restored_any) {
        std::cout << "[AudioRouter] Restored original host default audio endpoint(s).\n";
    } else if (had_active_route) {
        std::cout << "[AudioRouter] Cleared virtual audio route (original endpoint unavailable or none).\n";
    }
}

void AudioRouter::RestoreOriginalDefault() {
    std::lock_guard<std::mutex> lock(mutex_);
    RestoreOriginalDefaultLocked();
}

std::wstring AudioRouter::FindLocalSteamAudioInf() {
    std::vector<std::wstring> candidates;

    // Standard Steam Common Files paths on x64 Windows.
    candidates.push_back(L"C:\\Program Files (x86)\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingSpeakers.inf");
    candidates.push_back(L"C:\\Program Files\\Common Files\\Steam\\drivers\\Windows10\\x64\\SteamStreamingSpeakers.inf");

    // Check CommonProgramFiles(x86) environment variable if customized.
    wchar_t env_buf[MAX_PATH]{};
    DWORD n = GetEnvironmentVariableW(L"CommonProgramFiles(x86)", env_buf, MAX_PATH);
    if (n > 0 && n < MAX_PATH) {
        candidates.push_back(std::wstring(env_buf) + L"\\Steam\\drivers\\Windows10\\x64\\SteamStreamingSpeakers.inf");
    }

    // Also inspect Steam registry InstallPath just in case drivers exist underneath it.
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\WOW6432Node\\Valve\\Steam", 0, KEY_READ, &key) == ERROR_SUCCESS) {
        wchar_t reg_buf[MAX_PATH]{};
        DWORD bytes = sizeof(reg_buf);
        DWORD type = 0;
        if (RegQueryValueExW(key, L"InstallPath", nullptr, &type, reinterpret_cast<LPBYTE>(reg_buf), &bytes) == ERROR_SUCCESS &&
            type == REG_SZ) {
            candidates.push_back(std::wstring(reg_buf) + L"\\drivers\\Windows10\\x64\\SteamStreamingSpeakers.inf");
        }
        RegCloseKey(key);
    }

    for (const auto& path : candidates) {
        if (FileExists(path)) {
            return path;
        }
    }
    return {};
}

} // namespace nn::win
