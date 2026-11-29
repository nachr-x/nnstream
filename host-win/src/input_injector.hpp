#pragma once

#include "nnstream/protocol.hpp"

#include <functional>
#include <memory>

namespace nn::win {

using RumbleCallback = std::function<void(const nn::proto::GamepadRumble&)>;

// Pluggable input injection interface.
// Default backend uses elevated SendInput + ViGEmBus virtual Xbox 360 controller.
// Can be swapped cleanly with a hardware USB HID dongle backend if an anti-cheat blocks software input.
class IInputInjector {
public:
    virtual ~IInputInjector() = default;

    virtual bool Initialize(RumbleCallback rumble_cb) = 0;
    virtual void Shutdown() = 0;

    virtual void InjectMouseAbs(const nn::proto::MouseMoveAbsPacket& pkt) = 0;
    virtual void InjectMouseRel(const nn::proto::MouseMoveRelPacket& pkt) = 0;
    virtual void InjectMouseButton(const nn::proto::MouseButtonPacket& pkt) = 0;
    virtual void InjectMouseWheel(const nn::proto::MouseWheelPacket& pkt) = 0;
    virtual void InjectKey(const nn::proto::KeyEventPacket& pkt) = 0;
    virtual void InjectGamepad(const nn::proto::GamepadStatePacket& pkt) = 0;
    virtual void ReleaseAllKeys() = 0;
    virtual void SetDisplayRect(int32_t left, int32_t top, int32_t right, int32_t bottom) = 0;

    virtual bool HasGamepadDriver() const = 0;
};

std::unique_ptr<IInputInjector> CreateDefaultInputInjector();

} // namespace nn::win
