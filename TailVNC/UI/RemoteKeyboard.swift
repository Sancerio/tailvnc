import SwiftUI
import UIKit

/// An invisible text field that forwards every key to the remote computer.
struct KeyboardCaptureView: UIViewRepresentable {
    let session: RemoteSessionModel
    let isActive: Bool
    let onDone: () -> Void

    func makeUIView(context: Context) -> CaptureTextField {
        let field = CaptureTextField()
        field.tintColor = .clear
        field.backgroundColor = .clear
        field.keyboardAppearance = .dark
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        field.onText = { [session] in session.sendText($0) }
        field.onDelete = { [session] in session.sendKey(RemoteKey.backspace) }
        field.onReturn = { [session] in session.sendKey(RemoteKey.returnKey) }
        field.onHardwareKey = { [session] in session.sendShortcut($0, key: $1) }
        field.inputAccessoryView = KeyRowInputView(session: session, onDone: onDone)
        field.installInputBridge()
        field.setKeyboardActive(isActive)
        return field
    }

    func updateUIView(_ field: CaptureTextField, context: Context) {
        field.setKeyboardActive(isActive)
    }
}

/// Keys a phone keyboard lacks, docked above it.
private struct KeyRow: View {
    @ObservedObject var session: RemoteSessionModel
    let onDone: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(RemoteModifier.allCases) { modifierKey($0) }
                    key("esc", label: "Escape", RemoteKey.escape)
                    key("tab", label: "Tab", RemoteKey.tab)
                    symbolKey("arrow.left", "Left arrow", RemoteKey.left)
                    symbolKey("arrow.up", "Up arrow", RemoteKey.up)
                    symbolKey("arrow.down", "Down arrow", RemoteKey.down)
                    symbolKey("arrow.right", "Right arrow", RemoteKey.right)
                    symbolKey("delete.right", "Forward delete", RemoteKey.forwardDelete)
                    key("home", label: "Home", RemoteKey.home)
                    key("end", label: "End", RemoteKey.end)
                    key("pg up", label: "Page up", RemoteKey.pageUp)
                    key("pg dn", label: "Page down", RemoteKey.pageDown)
                    ForEach(1...12, id: \.self) { number in
                        key("F\(number)", label: "F\(number)", RemoteKey.function(UInt32(number)))
                    }
                }
                .padding(.leading, 8)
                .padding(.vertical, 6)
            }

            Button(action: onDone) {
                Image(systemName: "keyboard.chevron.compact.down")
                    .frame(width: 44, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.cyan)
            .padding(.trailing, 6)
            .accessibilityLabel("Hide keyboard")
            .accessibilityIdentifier("hideKeyboardButton")
        }
        .font(.system(size: 16, weight: .medium))
        .frame(height: KeyRowInputView.height)
        .background(Color(white: 0.11))
        .environment(\.colorScheme, .dark)
    }

    private func modifierKey(_ modifier: RemoteModifier) -> some View {
        let state = session.modifiers[modifier]
        return Button { session.tapModifier(modifier) } label: {
            Text(modifier.symbol)
                .underline(state == .locked)
                .modifier(KeyCap(isOn: state != .off))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(modifier.name)
        .accessibilityValue(state == .off ? "Off" : (state == .once ? "On for next key" : "Locked"))
        .accessibilityIdentifier("modifier-\(modifier.name)")
    }

    private func key(_ title: String, label: String, _ keysym: UInt32) -> some View {
        Button { session.sendKey(keysym) } label: { Text(title).modifier(KeyCap()) }
            .buttonStyle(.plain)
            .buttonRepeatBehavior(.enabled)
            .accessibilityLabel(label)
    }

    private func symbolKey(_ symbol: String, _ label: String, _ keysym: UInt32) -> some View {
        Button { session.sendKey(keysym) } label: { Image(systemName: symbol).modifier(KeyCap()) }
            .buttonStyle(.plain)
            .buttonRepeatBehavior(.enabled)
            .accessibilityLabel(label)
    }
}

private struct KeyCap: ViewModifier {
    var isOn = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .frame(minWidth: 40, minHeight: 38)
            .foregroundStyle(isOn ? .black : .white)
            .background(isOn ? Color.cyan : Color(white: 0.27), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

private final class KeyRowInputView: UIInputView {
    static let height: CGFloat = 50
    private let host: UIHostingController<KeyRow>

    init(session: RemoteSessionModel, onDone: @escaping () -> Void) {
        host = UIHostingController(rootView: KeyRow(session: session, onDone: onDone))
        super.init(
            frame: CGRect(x: 0, y: 0, width: 320, height: Self.height),
            inputViewStyle: .keyboard
        )
        // Without this the row shifts up by the home indicator's safe area.
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.frame = bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Keys from an attached keyboard that do not arrive as plain text.
enum HardwareKey {
    static func translate(_ key: UIKey) -> ([RemoteModifier], UInt32)? {
        translate(
            code: key.keyCode,
            flags: key.modifierFlags,
            characters: key.charactersIgnoringModifiers
        )
    }

    static func translate(
        code: UIKeyboardHIDUsage,
        flags: UIKeyModifierFlags,
        characters: String
    ) -> ([RemoteModifier], UInt32)? {
        var held: [RemoteModifier] = []
        if flags.contains(.command) { held.append(.command) }
        if flags.contains(.alternate) { held.append(.option) }
        if flags.contains(.control) { held.append(.control) }
        if flags.contains(.shift) { held.append(.shift) }

        if let special = special[code] { return (held, special) }
        // Option alone types accented characters, which arrive as text.
        guard flags.contains(.command) || flags.contains(.control),
              let scalar = characters.lowercased().unicodeScalars.first,
              characters.unicodeScalars.count == 1 else { return nil }
        return (held, RemoteKey.character(scalar))
    }

    private static let special: [UIKeyboardHIDUsage: UInt32] = {
        var keys: [UIKeyboardHIDUsage: UInt32] = [
            .keyboardEscape: RemoteKey.escape,
            .keyboardTab: RemoteKey.tab,
            .keyboardLeftArrow: RemoteKey.left,
            .keyboardRightArrow: RemoteKey.right,
            .keyboardUpArrow: RemoteKey.up,
            .keyboardDownArrow: RemoteKey.down,
            .keyboardHome: RemoteKey.home,
            .keyboardEnd: RemoteKey.end,
            .keyboardPageUp: RemoteKey.pageUp,
            .keyboardPageDown: RemoteKey.pageDown,
            .keyboardDeleteForward: RemoteKey.forwardDelete
        ]
        for number in 1...12 {
            if let code = UIKeyboardHIDUsage(rawValue: UIKeyboardHIDUsage.keyboardF1.rawValue + number - 1) {
                keys[code] = RemoteKey.function(UInt32(number))
            }
        }
        return keys
    }()
}

final class CaptureTextField: UITextField {
    var onText: ((String) -> Void)?
    var onDelete: (() -> Void)?
    var onReturn: (() -> Void)?
    var onHardwareKey: (([RemoteModifier], UInt32) -> Void)?
    private var isFlushingBufferedText = false
    private var keyboardRequested = false
    private var activationAttempt = 0

    func setKeyboardActive(_ active: Bool) {
        keyboardRequested = active

        guard active else {
            activationAttempt += 1
            if isFirstResponder {
                resignFirstResponder()
            }
            return
        }

        requestKeyboardWhenReady()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if keyboardRequested {
            requestKeyboardWhenReady()
        }
    }

    private func requestKeyboardWhenReady() {
        guard keyboardRequested, !isFirstResponder else { return }

        activationAttempt += 1
        let attempt = activationAttempt
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.keyboardRequested,
                  self.activationAttempt == attempt else { return }

            guard self.window != nil else { return }
            if !self.becomeFirstResponder() {
                // A button action and SwiftUI's representable update can land in
                // the same UIKit transaction. One short retry handles that race
                // without leaving a polling loop behind.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self,
                          self.keyboardRequested,
                          !self.isFirstResponder,
                          self.activationAttempt == attempt else { return }
                    self.becomeFirstResponder()
                }
            }
        }
    }

    func installInputBridge() {
        addTarget(self, action: #selector(flushBufferedText), for: .editingChanged)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(textDidChange(_:)),
            name: UITextField.textDidChangeNotification,
            object: self
        )
    }

    /// Reporting text keeps the delete key repeating while it is held, even though
    /// this field never stores anything.
    override var hasText: Bool { true }

    // Nothing here is worth selecting, and the menu would cover the remote screen.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = presses
        for press in presses {
            guard let key = press.key, let (modifiers, keysym) = HardwareKey.translate(key) else { continue }
            onHardwareKey?(modifiers, keysym)
            unhandled.remove(press)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func insertText(_ text: String) {
        if text == "\n" || text == "\r" {
            onReturn?()
            return
        }
        onText?(text)
    }

    override func deleteBackward() {
        onDelete?()
    }

    @objc private func textDidChange(_ notification: Notification) {
        flushBufferedText()
    }

    @objc private func flushBufferedText() {
        guard !isFlushingBufferedText, let value = text, !value.isEmpty else { return }
        isFlushingBufferedText = true
        text = ""
        isFlushingBufferedText = false
        onText?(value)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
