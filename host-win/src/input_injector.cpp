#include "input_injector.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <iostream>
#include <mutex>
#include <unordered_map>
#include <vector>

#include <windows.h>

#if NN_HAS_VIGEM
#include <ViGEm/Client.h>
#endif

namespace nn::win {

namespace {

class DefaultInputInjector final : public IInputInjector {
public:
    ~DefaultInputInjector() override { Shutdown(); }

    bool Initialize(RumbleCallback rumble_cb) override {
        rumble_cb_ = std::move(rumble_cb);
#if NN_HAS_VIGEM
        vigem_client_ = vigem_alloc();
        if (vigem_client_ && VIGEM_SUCCESS(vigem_connect(vigem_client_))) {
            x360_pad_ = vigem_target_x360_alloc();
            if (x360_pad_ && VIGEM_SUCCESS(vigem_target_add(vigem_client_, x360_pad_))) {
                vigem_target_x360_register_notification(vigem_client_, x360_pad_, &OnX360Notification, this);
                has_vigem_ = true;
                std::cout << "[Input] ViGEmBus virtual Xbox 360 controller connected.\n";
            }
        }
#endif
        return true;
    }

    void Shutdown() override {
#if NN_HAS_VIGEM
        if (vigem_client_) {
            if (x360_pad_) {
                vigem_target_x360_unregister_notification(x360_pad_);
                vigem_target_remove(vigem_client_, x360_pad_);
                vigem_target_free(x360_pad_);
                x360_pad_ = nullptr;
            }
            vigem_disconnect(vigem_client_);
            vigem_free(vigem_client_);
            vigem_client_ = nullptr;
        }
        has_vigem_ = false;
#endif
    }

    void SetDisplayRect(int32_t left, int32_t top, int32_t right, int32_t bottom) override {
        rect_left_.store(left, std::memory_order_relaxed);
        rect_top_.store(top, std::memory_order_relaxed);
        rect_right_.store(right, std::memory_order_relaxed);
        rect_bottom_.store(bottom, std::memory_order_relaxed);
    }

    void InjectMouseAbs(const nn::proto::MouseMoveAbsPacket& pkt) override {
        const int32_t left = rect_left_.load(std::memory_order_relaxed);
        const int32_t top = rect_top_.load(std::memory_order_relaxed);
        const int32_t right = rect_right_.load(std::memory_order_relaxed);
        const int32_t bottom = rect_bottom_.load(std::memory_order_relaxed);
        const int32_t dw = right - left;
        const int32_t dh = bottom - top;

        const int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
        const int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
        const int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
        const int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);

        INPUT in{};
        in.type = INPUT_MOUSE;
        if (dw > 1 && dh > 1 && vw > 1 && vh > 1) {
            const double px = static_cast<double>(left) + (static_cast<double>(pkt.norm_x) / 65535.0) * (dw - 1);
            const double py = static_cast<double>(top) + (static_cast<double>(pkt.norm_y) / 65535.0) * (dh - 1);
            const double vnorm_x = std::clamp(((px - static_cast<double>(vx)) * 65535.0) / (vw - 1), 0.0, 65535.0);
            const double vnorm_y = std::clamp(((py - static_cast<double>(vy)) * 65535.0) / (vh - 1), 0.0, 65535.0);
            in.mi.dx = static_cast<LONG>(std::lround(vnorm_x));
            in.mi.dy = static_cast<LONG>(std::lround(vnorm_y));
            in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        } else {
            in.mi.dx = static_cast<LONG>(pkt.norm_x);
            in.mi.dy = static_cast<LONG>(pkt.norm_y);
            in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE;
        }
        SendInput(1, &in, sizeof(in));
    }

    void InjectMouseRel(const nn::proto::MouseMoveRelPacket& pkt) override {
        if (pkt.dx == 0 && pkt.dy == 0) {
            return;
        }
        INPUT in{};
        in.type = INPUT_MOUSE;
        in.mi.dx = static_cast<LONG>(pkt.dx);
        in.mi.dy = static_cast<LONG>(pkt.dy);
        in.mi.dwFlags = MOUSEEVENTF_MOVE;
        SendInput(1, &in, sizeof(in));
    }

    void InjectMouseButton(const nn::proto::MouseButtonPacket& pkt) override {
        INPUT in{};
        in.type = INPUT_MOUSE;
        switch (pkt.button) {
            case nn::proto::kMouseLeft:
                in.mi.dwFlags = pkt.pressed ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
                break;
            case nn::proto::kMouseRight:
                in.mi.dwFlags = pkt.pressed ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
                break;
            case nn::proto::kMouseMiddle:
                in.mi.dwFlags = pkt.pressed ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
                break;
            case nn::proto::kMouseX1:
                in.mi.dwFlags = pkt.pressed ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
                in.mi.mouseData = XBUTTON1;
                break;
            case nn::proto::kMouseX2:
                in.mi.dwFlags = pkt.pressed ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
                in.mi.mouseData = XBUTTON2;
                break;
            default:
                return;
        }
        SendInput(1, &in, sizeof(in));
    }

    void InjectMouseWheel(const nn::proto::MouseWheelPacket& pkt) override {
        if (pkt.delta_y != 0) {
            INPUT in{};
            in.type = INPUT_MOUSE;
            in.mi.dwFlags = MOUSEEVENTF_WHEEL;
            in.mi.mouseData = static_cast<DWORD>(pkt.delta_y);
            SendInput(1, &in, sizeof(in));
        }
        if (pkt.delta_x != 0) {
            INPUT in{};
            in.type = INPUT_MOUSE;
            in.mi.dwFlags = MOUSEEVENTF_HWHEEL;
            in.mi.mouseData = static_cast<DWORD>(pkt.delta_x);
            SendInput(1, &in, sizeof(in));
        }
    }

    void InjectKey(const nn::proto::KeyEventPacket& pkt) override {
        // Track non-mask keys so we can cleanly release any stuck keys on client disconnect.
        if (!(pkt.scancode == 0 && pkt.vk_code == 0xFF)) {
            const uint32_t id = MakeKeyId(pkt.scancode, pkt.vk_code, pkt.extended);
            std::lock_guard<std::mutex> lock(keys_mutex_);
            if (pkt.pressed) {
                pressed_keys_[id] = TrackedKey{pkt.scancode, pkt.vk_code, pkt.extended};
            } else {
                pressed_keys_.erase(id);
            }
        }
        SendKeyEvent(pkt.scancode, pkt.vk_code, pkt.extended != 0, pkt.pressed != 0);
    }

    void ReleaseAllKeys() override {
        std::vector<TrackedKey> held;
        {
            std::lock_guard<std::mutex> lock(keys_mutex_);
            if (pressed_keys_.empty()) {
                return;
            }
            held.reserve(pressed_keys_.size());
            for (const auto& kv : pressed_keys_) {
                held.push_back(kv.second);
            }
            pressed_keys_.clear();
        }

        bool has_win_key = false;
        for (const auto& k : held) {
            if (k.vk_code == VK_LWIN || k.vk_code == VK_RWIN) {
                has_win_key = true;
                break;
            }
        }
        if (has_win_key) {
            // Suppress Windows Start Menu when canceling a held Win key on disconnect.
            SendKeyEvent(0, 0xFF, false, true);
            SendKeyEvent(0, 0xFF, false, false);
        }

        for (const auto& k : held) {
            if (!IsModifierVk(k.vk_code)) {
                SendKeyEvent(k.scancode, k.vk_code, k.extended != 0, false);
            }
        }
        for (const auto& k : held) {
            if (IsModifierVk(k.vk_code)) {
                SendKeyEvent(k.scancode, k.vk_code, k.extended != 0, false);
            }
        }
        std::cout << "[Input] Released " << held.size() << " held key(s) on disconnect.\n";
    }

    void InjectGamepad(const nn::proto::GamepadStatePacket& pkt) override {
#if NN_HAS_VIGEM
        if (!has_vigem_ || !vigem_client_ || !x360_pad_) {
            return;
        }
        XUSB_REPORT report{};
        report.wButtons = pkt.buttons;
        report.bLeftTrigger = pkt.left_trigger;
        report.bRightTrigger = pkt.right_trigger;
        report.sThumbLX = pkt.thumb_lx;
        report.sThumbLY = pkt.thumb_ly;
        report.sThumbRX = pkt.thumb_rx;
        report.sThumbRY = pkt.thumb_ry;
        vigem_target_x360_update(vigem_client_, x360_pad_, report);
#else
        (void)pkt;
#endif
    }

    bool HasGamepadDriver() const override { return has_vigem_; }

private:
    struct TrackedKey {
        uint16_t scancode = 0;
        uint16_t vk_code = 0;
        uint8_t extended = 0;
    };

    static uint32_t MakeKeyId(uint16_t scancode, uint16_t vk_code, uint8_t extended) {
        return (static_cast<uint32_t>(scancode) << 17) |
               (static_cast<uint32_t>(vk_code) << 1) |
               (extended ? 1u : 0u);
    }

    static bool IsModifierVk(uint16_t vk) {
        return vk == VK_LWIN || vk == VK_RWIN ||
               vk == VK_LCONTROL || vk == VK_RCONTROL || vk == VK_CONTROL ||
               vk == VK_LMENU || vk == VK_RMENU || vk == VK_MENU ||
               vk == VK_LSHIFT || vk == VK_RSHIFT || vk == VK_SHIFT;
    }

    static void SendKeyEvent(uint16_t scancode, uint16_t vk_code, bool extended, bool pressed) {
        INPUT in{};
        in.type = INPUT_KEYBOARD;
        if (scancode != 0) {
            in.ki.wScan = scancode;
            in.ki.dwFlags = KEYEVENTF_SCANCODE;
        } else {
            in.ki.wVk = vk_code;
        }
        if (extended) {
            in.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
        }
        if (!pressed) {
            in.ki.dwFlags |= KEYEVENTF_KEYUP;
        }
        SendInput(1, &in, sizeof(in));
    }

    std::mutex keys_mutex_;
    std::unordered_map<uint32_t, TrackedKey> pressed_keys_;

#if NN_HAS_VIGEM
    static VOID CALLBACK OnX360Notification(PVIGEM_CLIENT,
                                            PVIGEM_TARGET,
                                            UCHAR large_motor,
                                            UCHAR small_motor,
                                            UCHAR,
                                            LPVOID user_data) {
        auto* self = static_cast<DefaultInputInjector*>(user_data);
        if (self && self->rumble_cb_) {
            nn::proto::GamepadRumble rumble{};
            rumble.controller_index = 0;
            rumble.large_motor = large_motor;
            rumble.small_motor = small_motor;
            self->rumble_cb_(rumble);
        }
    }

    PVIGEM_CLIENT vigem_client_ = nullptr;
    PVIGEM_TARGET x360_pad_ = nullptr;
#endif
    std::atomic<int32_t> rect_left_{0};
    std::atomic<int32_t> rect_top_{0};
    std::atomic<int32_t> rect_right_{0};
    std::atomic<int32_t> rect_bottom_{0};
    bool has_vigem_ = false;
    RumbleCallback rumble_cb_;
};

} // namespace

std::unique_ptr<IInputInjector> CreateDefaultInputInjector() {
    return std::make_unique<DefaultInputInjector>();
}

} // namespace nn::win
