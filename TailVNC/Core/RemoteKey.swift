import Foundation

/// X11 keysyms, checked against the key table in macOS Screen Sharing.
enum RemoteKey {
    static let backspace: UInt32 = 0xff08
    static let tab: UInt32 = 0xff09
    static let returnKey: UInt32 = 0xff0d
    static let escape: UInt32 = 0xff1b
    static let home: UInt32 = 0xff50
    static let left: UInt32 = 0xff51
    static let up: UInt32 = 0xff52
    static let right: UInt32 = 0xff53
    static let down: UInt32 = 0xff54
    static let pageUp: UInt32 = 0xff55
    static let pageDown: UInt32 = 0xff56
    static let end: UInt32 = 0xff57
    static let forwardDelete: UInt32 = 0xffff

    static func function(_ number: UInt32) -> UInt32 { 0xffbd + number }

    static func character(_ scalar: Unicode.Scalar) -> UInt32 {
        scalar.value <= 0xff ? scalar.value : 0x0100_0000 | scalar.value
    }
}

enum RemoteModifier: CaseIterable, Identifiable {
    case command, option, control, shift

    var id: Self { self }

    var symbol: String {
        switch self {
        case .command: return "⌘"
        case .option: return "⌥"
        case .control: return "⌃"
        case .shift: return "⇧"
        }
    }

    var name: String {
        switch self {
        case .command: return "Command"
        case .option: return "Option"
        case .control: return "Control"
        case .shift: return "Shift"
        }
    }

    /// macOS maps Super to Command and Meta (not Alt) to Option.
    var keysym: UInt32 {
        switch self {
        case .command: return 0xffeb
        case .option: return 0xffe7
        case .control: return 0xffe3
        case .shift: return 0xffe1
        }
    }
}

/// On-screen modifier keys: one tap applies to the next key or click, a second
/// tap keeps the key held until it is tapped again.
struct StickyModifiers: Equatable {
    enum State { case off, once, locked }

    private var states: [RemoteModifier: State] = [:]

    subscript(modifier: RemoteModifier) -> State { states[modifier] ?? .off }

    var active: [RemoteModifier] { RemoteModifier.allCases.filter { self[$0] != .off } }

    mutating func tap(_ modifier: RemoteModifier) {
        switch self[modifier] {
        case .off: states[modifier] = .once
        case .once: states[modifier] = .locked
        case .locked: states[modifier] = .off
        }
    }

    mutating func consume() {
        states = states.filter { $0.value == .locked }
    }
}
