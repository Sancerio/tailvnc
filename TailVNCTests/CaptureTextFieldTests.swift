import UIKit
import XCTest
@testable import TailVNC

@MainActor
final class CaptureTextFieldTests: XCTestCase {
    func testKeyboardRequestMadeBeforeAttachmentActivatesAfterEnteringWindow() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        let field = CaptureTextField(frame: CGRect(x: 1, y: 1, width: 2, height: 2))

        field.setKeyboardActive(true)
        controller.view.addSubview(field)
        window.rootViewController = controller
        window.makeKeyAndVisible()

        let activated = expectation(description: "capture field becomes first responder")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if field.isFirstResponder {
                activated.fulfill()
            }
        }

        wait(for: [activated], timeout: 1)
        field.setKeyboardActive(false)
        window.isHidden = true
    }

    func testMirroringEditingChangeIsForwardedAndCleared() {
        let field = CaptureTextField()
        var forwarded: [String] = []
        field.onText = { forwarded.append($0) }
        field.installInputBridge()

        field.text = "abc"
        field.sendActions(for: .editingChanged)

        XCTAssertEqual(forwarded, ["abc"])
        XCTAssertEqual(field.text, "")
    }

    func testMirroringTextChangeNotificationIsForwardedAndCleared() {
        let field = CaptureTextField()
        var forwarded: [String] = []
        field.onText = { forwarded.append($0) }
        field.installInputBridge()

        field.text = "xyz"
        NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: field)

        XCTAssertEqual(forwarded, ["xyz"])
        XCTAssertEqual(field.text, "")
    }

    func testNormalKeyboardInputIsForwardedWithoutLocalText() {
        let field = CaptureTextField()
        var forwarded: [String] = []
        field.onText = { forwarded.append($0) }
        field.installInputBridge()

        field.insertText("x")

        XCTAssertEqual(forwarded, ["x"])
        XCTAssertTrue(field.text?.isEmpty ?? true)
    }

    func testDeleteIsForwarded() {
        let field = CaptureTextField()
        var deleteCount = 0
        field.onDelete = { deleteCount += 1 }
        field.installInputBridge()

        field.deleteBackward()

        XCTAssertEqual(deleteCount, 1)
    }

    func testReturnIsForwardedAsRemoteReturnKey() {
        let field = CaptureTextField()
        var returnCount = 0
        var forwarded: [String] = []
        field.onReturn = { returnCount += 1 }
        field.onText = { forwarded.append($0) }
        field.installInputBridge()

        field.insertText("\n")

        XCTAssertEqual(returnCount, 1)
        XCTAssertTrue(forwarded.isEmpty)
    }

    func testAccessoryEscapeAndTabForwardControlKeys() {
        let field = CaptureTextField()
        var escapeCount = 0
        var tabCount = 0
        field.onEscape = { escapeCount += 1 }
        field.onTab = { tabCount += 1 }
        field.installInputBridge()

        field.sendEscape()
        field.sendTab()

        XCTAssertEqual(escapeCount, 1)
        XCTAssertEqual(tabCount, 1)
    }

    func testAccessoryArrowsForwardRemoteKeysyms() {
        let field = CaptureTextField()
        var keys: [UInt32] = []
        field.onArrowKey = { keys.append($0) }
        field.installInputBridge()

        field.sendArrowLeft()
        field.sendArrowUp()
        field.sendArrowRight()
        field.sendArrowDown()

        XCTAssertEqual(keys, [0xff51, 0xff52, 0xff53, 0xff54])
    }
}
