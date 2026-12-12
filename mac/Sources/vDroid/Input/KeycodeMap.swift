import Foundation

/// Maps macOS hardware virtual key codes (Carbon kVK_*) to QEMU "qcode" names
/// used by the `input-send-event` QMP command.
enum KeycodeMap {
    private static let table: [UInt16: String] = [
        // Letters
        0x00: "a", 0x0B: "b", 0x08: "c", 0x02: "d", 0x0E: "e",
        0x03: "f", 0x05: "g", 0x04: "h", 0x22: "i", 0x26: "j",
        0x28: "k", 0x25: "l", 0x2E: "m", 0x2D: "n", 0x1F: "o",
        0x23: "p", 0x0C: "q", 0x0F: "r", 0x01: "s", 0x11: "t",
        0x20: "u", 0x09: "v", 0x0D: "w", 0x07: "x", 0x10: "y",
        0x06: "z",

        // Number row
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5",
        0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9", 0x1D: "0",
        0x1B: "minus", 0x18: "equal",

        // Punctuation
        0x21: "bracket_left", 0x1E: "bracket_right", 0x2A: "backslash",
        0x29: "semicolon", 0x27: "apostrophe", 0x32: "grave_accent",
        0x2B: "comma", 0x2F: "dot", 0x2C: "slash",

        // Whitespace / editing
        0x24: "ret", 0x30: "tab", 0x31: "spc", 0x33: "backspace",
        0x35: "esc", 0x75: "delete", 0x72: "insert",

        // Modifiers
        0x38: "shift", 0x3C: "shift_r",
        0x3B: "ctrl", 0x3E: "ctrl_r",
        0x3A: "alt", 0x3D: "alt_r",
        0x37: "meta_l", 0x36: "meta_r",
        0x39: "caps_lock",

        // Arrows / navigation
        0x7E: "up", 0x7D: "down", 0x7B: "left", 0x7C: "right",
        0x73: "home", 0x77: "end", 0x74: "pgup", 0x79: "pgdn",

        // Function keys
        0x7A: "f1", 0x78: "f2", 0x63: "f3", 0x76: "f4",
        0x60: "f5", 0x61: "f6", 0x62: "f7", 0x64: "f8",
        0x65: "f9", 0x6D: "f10", 0x67: "f11", 0x6F: "f12",

        // Keypad
        0x52: "kp_0", 0x53: "kp_1", 0x54: "kp_2", 0x55: "kp_3",
        0x56: "kp_4", 0x57: "kp_5", 0x58: "kp_6", 0x59: "kp_7",
        0x5B: "kp_8", 0x5C: "kp_9", 0x41: "kp_decimal",
        0x43: "kp_multiply", 0x45: "kp_add", 0x4B: "kp_divide",
        0x4E: "kp_subtract", 0x4C: "kp_enter", 0x51: "kp_equals",
    ]

    static func qcode(for keyCode: UInt16) -> String? {
        table[keyCode]
    }
}
