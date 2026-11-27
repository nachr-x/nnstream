import Foundation

struct WinKeyMapping {
    let scancode: UInt16
    let vk: UInt16
    let extended: Bool
}

/// Maps macOS virtual keyCodes (Carbon/AppKit) to Windows PS/2 Set-1 scancodes.
enum InputKeyMap {
    static func map(macKeyCode: UInt16, swapCommandToCtrl: Bool) -> WinKeyMapping? {
        switch macKeyCode {
        // Letters
        case 0x00: return WinKeyMapping(scancode: 0x1E, vk: 0x41, extended: false) // A
        case 0x0B: return WinKeyMapping(scancode: 0x30, vk: 0x42, extended: false) // B
        case 0x08: return WinKeyMapping(scancode: 0x2E, vk: 0x43, extended: false) // C
        case 0x02: return WinKeyMapping(scancode: 0x20, vk: 0x44, extended: false) // D
        case 0x0E: return WinKeyMapping(scancode: 0x12, vk: 0x45, extended: false) // E
        case 0x03: return WinKeyMapping(scancode: 0x21, vk: 0x46, extended: false) // F
        case 0x05: return WinKeyMapping(scancode: 0x22, vk: 0x47, extended: false) // G
        case 0x04: return WinKeyMapping(scancode: 0x23, vk: 0x48, extended: false) // H
        case 0x22: return WinKeyMapping(scancode: 0x17, vk: 0x49, extended: false) // I
        case 0x26: return WinKeyMapping(scancode: 0x24, vk: 0x4A, extended: false) // J
        case 0x28: return WinKeyMapping(scancode: 0x25, vk: 0x4B, extended: false) // K
        case 0x25: return WinKeyMapping(scancode: 0x26, vk: 0x4C, extended: false) // L
        case 0x2E: return WinKeyMapping(scancode: 0x32, vk: 0x4D, extended: false) // M
        case 0x2D: return WinKeyMapping(scancode: 0x31, vk: 0x4E, extended: false) // N
        case 0x1F: return WinKeyMapping(scancode: 0x18, vk: 0x4F, extended: false) // O
        case 0x23: return WinKeyMapping(scancode: 0x19, vk: 0x50, extended: false) // P
        case 0x0C: return WinKeyMapping(scancode: 0x10, vk: 0x51, extended: false) // Q
        case 0x0F: return WinKeyMapping(scancode: 0x13, vk: 0x52, extended: false) // R
        case 0x01: return WinKeyMapping(scancode: 0x1F, vk: 0x53, extended: false) // S
        case 0x11: return WinKeyMapping(scancode: 0x14, vk: 0x54, extended: false) // T
        case 0x20: return WinKeyMapping(scancode: 0x16, vk: 0x55, extended: false) // U
        case 0x09: return WinKeyMapping(scancode: 0x2F, vk: 0x56, extended: false) // V
        case 0x0D: return WinKeyMapping(scancode: 0x11, vk: 0x57, extended: false) // W
        case 0x07: return WinKeyMapping(scancode: 0x2D, vk: 0x58, extended: false) // X
        case 0x10: return WinKeyMapping(scancode: 0x15, vk: 0x59, extended: false) // Y
        case 0x06: return WinKeyMapping(scancode: 0x2C, vk: 0x5A, extended: false) // Z

        // Top row numbers
        case 0x12: return WinKeyMapping(scancode: 0x02, vk: 0x31, extended: false) // 1
        case 0x13: return WinKeyMapping(scancode: 0x03, vk: 0x32, extended: false) // 2
        case 0x14: return WinKeyMapping(scancode: 0x04, vk: 0x33, extended: false) // 3
        case 0x15: return WinKeyMapping(scancode: 0x05, vk: 0x34, extended: false) // 4
        case 0x17: return WinKeyMapping(scancode: 0x06, vk: 0x35, extended: false) // 5
        case 0x16: return WinKeyMapping(scancode: 0x07, vk: 0x36, extended: false) // 6
        case 0x1A: return WinKeyMapping(scancode: 0x08, vk: 0x37, extended: false) // 7
        case 0x1C: return WinKeyMapping(scancode: 0x09, vk: 0x38, extended: false) // 8
        case 0x19: return WinKeyMapping(scancode: 0x0A, vk: 0x39, extended: false) // 9
        case 0x1D: return WinKeyMapping(scancode: 0x0B, vk: 0x30, extended: false) // 0

        // Control & editing keys
        case 0x35: return WinKeyMapping(scancode: 0x01, vk: 0x1B, extended: false) // Esc
        case 0x30: return WinKeyMapping(scancode: 0x0F, vk: 0x09, extended: false) // Tab
        case 0x39: return WinKeyMapping(scancode: 0x3A, vk: 0x14, extended: false) // CapsLock
        case 0x31: return WinKeyMapping(scancode: 0x39, vk: 0x20, extended: false) // Space
        case 0x24: return WinKeyMapping(scancode: 0x1C, vk: 0x0D, extended: false) // Return
        case 0x33: return WinKeyMapping(scancode: 0x0E, vk: 0x08, extended: false) // Backspace
        case 0x75: return WinKeyMapping(scancode: 0x53, vk: 0x2E, extended: true)  // Forward Delete
        case 0x1B: return WinKeyMapping(scancode: 0x0C, vk: 0xBD, extended: false) // -
        case 0x18: return WinKeyMapping(scancode: 0x0D, vk: 0xBB, extended: false) // =
        case 0x21: return WinKeyMapping(scancode: 0x1A, vk: 0xDB, extended: false) // [
        case 0x1E: return WinKeyMapping(scancode: 0x1B, vk: 0xDD, extended: false) // ]
        case 0x2A: return WinKeyMapping(scancode: 0x2B, vk: 0xDC, extended: false) // \
        case 0x29: return WinKeyMapping(scancode: 0x27, vk: 0xBA, extended: false) // ;
        case 0x27: return WinKeyMapping(scancode: 0x28, vk: 0xDE, extended: false) // '
        case 0x32: return WinKeyMapping(scancode: 0x29, vk: 0xC0, extended: false) // `
        case 0x2B: return WinKeyMapping(scancode: 0x33, vk: 0xBC, extended: false) // ,
        case 0x2F: return WinKeyMapping(scancode: 0x34, vk: 0xBE, extended: false) // .
        case 0x2C: return WinKeyMapping(scancode: 0x35, vk: 0xBF, extended: false) // /

        // Arrows
        case 0x7E: return WinKeyMapping(scancode: 0x48, vk: 0x26, extended: true) // Up
        case 0x7D: return WinKeyMapping(scancode: 0x50, vk: 0x28, extended: true) // Down
        case 0x7B: return WinKeyMapping(scancode: 0x4B, vk: 0x25, extended: true) // Left
        case 0x7C: return WinKeyMapping(scancode: 0x4D, vk: 0x27, extended: true) // Right

        // Function keys
        case 0x7A: return WinKeyMapping(scancode: 0x3B, vk: 0x70, extended: false) // F1
        case 0x78: return WinKeyMapping(scancode: 0x3C, vk: 0x71, extended: false) // F2
        case 0x63: return WinKeyMapping(scancode: 0x3D, vk: 0x72, extended: false) // F3
        case 0x76: return WinKeyMapping(scancode: 0x3E, vk: 0x73, extended: false) // F4
        case 0x60: return WinKeyMapping(scancode: 0x3F, vk: 0x74, extended: false) // F5
        case 0x61: return WinKeyMapping(scancode: 0x40, vk: 0x75, extended: false) // F6
        case 0x62: return WinKeyMapping(scancode: 0x41, vk: 0x76, extended: false) // F7
        case 0x64: return WinKeyMapping(scancode: 0x42, vk: 0x77, extended: false) // F8
        case 0x65: return WinKeyMapping(scancode: 0x43, vk: 0x78, extended: false) // F9
        case 0x6D: return WinKeyMapping(scancode: 0x44, vk: 0x79, extended: false) // F10
        case 0x67: return WinKeyMapping(scancode: 0x57, vk: 0x7A, extended: false) // F11
        case 0x6F: return WinKeyMapping(scancode: 0x58, vk: 0x7B, extended: false) // F12

        // Modifiers
        case 0x38: return WinKeyMapping(scancode: 0x2A, vk: 0xA0, extended: false) // LShift
        case 0x3C: return WinKeyMapping(scancode: 0x36, vk: 0xA1, extended: false) // RShift
        case 0x3A: return WinKeyMapping(scancode: 0x38, vk: 0xA4, extended: false) // LAlt / Option
        case 0x3D: return WinKeyMapping(scancode: 0x38, vk: 0xA5, extended: true)  // RAlt / Option
        case 0x3B: // LControl
            return swapCommandToCtrl
                ? WinKeyMapping(scancode: 0x5B, vk: 0x5B, extended: true)  // LWin
                : WinKeyMapping(scancode: 0x1D, vk: 0xA2, extended: false) // LCtrl
        case 0x3E: // RControl
            return WinKeyMapping(scancode: 0x1D, vk: 0xA3, extended: true)
        case 0x37: // LCommand
            return swapCommandToCtrl
                ? WinKeyMapping(scancode: 0x1D, vk: 0xA2, extended: false) // LCtrl
                : WinKeyMapping(scancode: 0x5B, vk: 0x5B, extended: true)  // LWin
        case 0x36: // RCommand
            return swapCommandToCtrl
                ? WinKeyMapping(scancode: 0x1D, vk: 0xA3, extended: true)
                : WinKeyMapping(scancode: 0x5C, vk: 0x5C, extended: true)
        default:
            return nil
        }
    }
}
