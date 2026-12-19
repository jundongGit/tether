import UIKit

/// Mac 虚拟键码（ANSI 布局）。普通文字走 Unicode 直接输入，只有组合键和功能键需要键码
enum MacKey {
    static let ret = 36, tab = 48, space = 49, delete = 51, escape = 53, forwardDelete = 117
    static let left = 123, right = 124, down = 125, up = 126
    static let home = 115, end = 119, pageUp = 116, pageDown = 121

    static let chars: [Character: Int] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
        "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
        ".": 47, "`": 50, " ": 49,
    ]

    static func code(for c: Character) -> Int? { chars[Character(c.lowercased())] }

    /// 外接键盘的功能键（HID 用法码 → Mac 键码）
    static func code(for usage: UIKeyboardHIDUsage) -> Int? {
        switch usage {
        case .keyboardReturnOrEnter, .keypadEnter: return ret
        case .keyboardTab: return tab
        case .keyboardDeleteOrBackspace: return delete
        case .keyboardDeleteForward: return forwardDelete
        case .keyboardEscape: return escape
        case .keyboardLeftArrow: return left
        case .keyboardRightArrow: return right
        case .keyboardUpArrow: return up
        case .keyboardDownArrow: return down
        case .keyboardHome: return home
        case .keyboardEnd: return end
        case .keyboardPageUp: return pageUp
        case .keyboardPageDown: return pageDown
        case .keyboardF1: return 122
        case .keyboardF2: return 120
        case .keyboardF3: return 99
        case .keyboardF4: return 118
        case .keyboardF5: return 96
        case .keyboardF6: return 97
        case .keyboardF7: return 98
        case .keyboardF8: return 100
        case .keyboardF9: return 101
        case .keyboardF10: return 109
        case .keyboardF11: return 103
        case .keyboardF12: return 111
        default: return nil
        }
    }

    static func modifiers(_ f: UIKeyModifierFlags) -> [String] {
        var m: [String] = []
        if f.contains(.command) { m.append("cmd") }
        if f.contains(.alternate) { m.append("opt") }
        if f.contains(.control) { m.append("ctrl") }
        if f.contains(.shift) { m.append("shift") }
        return m
    }
}
