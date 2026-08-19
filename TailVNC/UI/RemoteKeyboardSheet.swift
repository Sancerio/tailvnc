import SwiftUI
import UIKit

struct KeyboardCaptureView: UIViewRepresentable {
    let isActive: Bool
    let onText: (String) -> Void
    let onDelete: () -> Void
    let onReturn: () -> Void
    let onEscape: () -> Void
    let onTab: () -> Void
    let onArrowKey: (UInt32) -> Void
    let onDone: () -> Void

    func makeUIView(context: Context) -> CaptureTextField {
        let field = CaptureTextField()
        field.placeholder = "Tap here, then type"
        field.textColor = .label
        field.tintColor = .systemCyan
        field.backgroundColor = .clear
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.returnKeyType = .default
        field.onText = onText
        field.onDelete = onDelete
        field.onReturn = onReturn
        field.onEscape = onEscape
        field.onTab = onTab
        field.onArrowKey = onArrowKey
        field.onDone = onDone
        field.installInputBridge()
        field.setKeyboardActive(isActive)
        return field
    }

    func updateUIView(_ uiView: CaptureTextField, context: Context) {
        uiView.onText = onText
        uiView.onDelete = onDelete
        uiView.onReturn = onReturn
        uiView.onEscape = onEscape
        uiView.onTab = onTab
        uiView.onArrowKey = onArrowKey
        uiView.onDone = onDone
        uiView.setKeyboardActive(isActive)
    }
}

final class CaptureTextField: UITextField {
    var onText: ((String) -> Void)?
    var onDelete: (() -> Void)?
    var onReturn: (() -> Void)?
    var onEscape: (() -> Void)?
    var onTab: (() -> Void)?
    var onArrowKey: ((UInt32) -> Void)?
    var onDone: (() -> Void)?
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
        installAccessoryToolbar()
    }

    private func installAccessoryToolbar() {
        let toolbar = UIToolbar()
        toolbar.sizeToFit()
        toolbar.items = [
            UIBarButtonItem(title: "Esc", style: .plain, target: self, action: #selector(sendEscape)),
            UIBarButtonItem(title: "Tab", style: .plain, target: self, action: #selector(sendTab)),
            UIBarButtonItem(systemItem: .flexibleSpace),
            arrowItem("chevron.left", label: "Left arrow", action: #selector(sendArrowLeft)),
            arrowItem("chevron.up", label: "Up arrow", action: #selector(sendArrowUp)),
            arrowItem("chevron.down", label: "Down arrow", action: #selector(sendArrowDown)),
            arrowItem("chevron.right", label: "Right arrow", action: #selector(sendArrowRight)),
            UIBarButtonItem(systemItem: .flexibleSpace),
            UIBarButtonItem(title: "Done", style: .done, target: self, action: #selector(finishTyping))
        ]
        inputAccessoryView = toolbar
    }

    private func arrowItem(_ symbol: String, label: String, action: Selector) -> UIBarButtonItem {
        let item = UIBarButtonItem(
            image: UIImage(systemName: symbol),
            style: .plain,
            target: self,
            action: action
        )
        item.accessibilityLabel = label
        return item
    }

    @objc func sendEscape() {
        onEscape?()
    }

    @objc func sendTab() {
        onTab?()
    }

    // X11 keysyms for the arrow cluster (Left/Up/Right/Down).
    @objc func sendArrowLeft() {
        onArrowKey?(0xff51)
    }

    @objc func sendArrowUp() {
        onArrowKey?(0xff52)
    }

    @objc func sendArrowRight() {
        onArrowKey?(0xff53)
    }

    @objc func sendArrowDown() {
        onArrowKey?(0xff54)
    }

    @objc func finishTyping() {
        onDone?()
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
