import CoreGraphics
import UIKit

@MainActor
final class RemoteSessionModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting(String)
        case connected
        /// The link dropped. The last picture stays up while a new link is made.
        case reconnecting
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasFrame = false
    @Published private(set) var performanceMode: RFBPerformanceMode
    @Published private(set) var modifiers = StickyModifiers()
    @Published private(set) var computer: SavedComputer?

    // Frames go straight to the canvas. Publishing them would re-evaluate every
    // SwiftUI control on each screen update.
    private(set) var frame: CGImage?
    private(set) var remoteSize: CGSize = .zero
    private(set) var cursor: RemoteCursor?
    var onFrame: (() -> Void)?
    var onCursor: (() -> Void)?

    private var client: RFBClient?
    private var authentication: RFBAuthentication?
    private var hasConnected = false
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private static let maximumReconnectAttempts = 6
    private static let modeKey = "performanceMode"

    init() {
        performanceMode = UserDefaults.standard.string(forKey: Self.modeKey)
            .flatMap(RFBPerformanceMode.init) ?? .balanced
    }

    var isSessionVisible: Bool {
        switch phase {
        case .connecting, .connected, .reconnecting: return true
        case .idle, .failed: return false
        }
    }

    // MARK: Connection

    func connect(to computer: SavedComputer, authentication: RFBAuthentication) {
        endSession()
        self.computer = computer
        self.authentication = authentication
        phase = .connecting("Connecting…")
        UIApplication.shared.isIdleTimerDisabled = true
        openClient()
    }

    func disconnect() {
        endSession()
        phase = .idle
    }

    func dismissError() {
        if case .failed = phase { phase = .idle }
    }

    private func endSession() {
        closeClient()
        reconnectTask?.cancel()
        reconnectTask = nil
        endBackgroundTask()
        hasConnected = false
        reconnectAttempt = 0
        authentication = nil
        frame = nil
        cursor = nil
        hasFrame = false
        remoteSize = .zero
        modifiers = StickyModifiers()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func closeClient() {
        client?.onStatus = nil
        client?.onFrame = nil
        client?.onCursor = nil
        client?.disconnect()
        client = nil
    }

    private func openClient() {
        guard let computer, let authentication else { return }
        closeClient()
        let client = RFBClient()
        client.onStatus = { [weak self, weak client] status in
            guard let self, let client, client === self.client else { return }
            self.handle(status)
        }
        client.onFrame = { [weak self, weak client] image, size in
            guard let self, let client, client === self.client else { return }
            self.frame = image
            self.remoteSize = size
            if !self.hasFrame { self.hasFrame = true }
            self.onFrame?()
        }
        client.onCursor = { [weak self, weak client] cursor in
            guard let self, let client, client === self.client else { return }
            self.cursor = cursor
            self.onCursor?()
        }
        self.client = client
        client.connect(
            host: computer.host,
            port: computer.port,
            authentication: authentication,
            performanceMode: performanceMode
        )
    }

    private func handle(_ status: RFBConnectionStatus) {
        switch status {
        case .idle:
            break
        case .connecting:
            if !hasConnected { phase = .connecting("Connecting…") }
        case .negotiating, .authenticating:
            if !hasConnected { phase = .connecting("Signing in…") }
        case .connected:
            hasConnected = true
            reconnectAttempt = 0
            phase = .connected
        case .disconnected:
            connectionLost(message: "The connection closed.", retryable: true)
        case .failed(let message, let retryable):
            connectionLost(message: message, retryable: retryable)
        }
    }

    private func connectionLost(message: String, retryable: Bool) {
        closeClient()
        guard hasConnected, retryable, reconnectAttempt < Self.maximumReconnectAttempts else {
            endSession()
            phase = .failed(message)
            return
        }
        phase = .reconnecting
        // In the background there is no network to use; `resume` picks this up.
        guard UIApplication.shared.applicationState != .background else { return }
        let delay = min(0.5 * pow(2, Double(reconnectAttempt)), 8)
        reconnectAttempt += 1
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.openClient()
        }
    }

    func reconnect() {
        guard isSessionVisible, authentication != nil else { return }
        reconnectTask?.cancel()
        reconnectAttempt = 0
        if hasConnected { phase = .reconnecting }
        openClient()
    }

    // MARK: App lifecycle

    /// Holds the connection for the short grace period iOS allows, so checking
    /// another app does not interrupt the session.
    func enterBackground() {
        guard isSessionVisible, authentication != nil, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
            MainActor.assumeIsolated {
                self?.suspend()
                self?.endBackgroundTask()
            }
        }
    }

    func enterForeground() {
        endBackgroundTask()
        if isSessionVisible, client == nil { reconnect() }
    }

    private func suspend() {
        reconnectTask?.cancel()
        closeClient()
        if hasConnected { phase = .reconnecting }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Input

    func movePointer(to point: CGPoint, buttons: UInt8 = 0) {
        let (x, y) = wirePoint(point)
        client?.sendPointer(x: x, y: y, buttonMask: buttons)
    }

    func click(at point: CGPoint, button: UInt8) {
        withModifiers {
            movePointer(to: point)
            movePointer(to: point, buttons: button)
            movePointer(to: point)
        }
    }

    func scroll(vertical: Int, horizontal: Int, at point: CGPoint) {
        let (x, y) = wirePoint(point)
        client?.sendScroll(vertical: vertical, horizontal: horizontal, x: x, y: y)
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n", "\r": sendKey(RemoteKey.returnKey)
            case "\t": sendKey(RemoteKey.tab)
            default: sendKey(RemoteKey.character(scalar))
            }
        }
    }

    func sendKey(_ keysym: UInt32) {
        withModifiers { client?.sendKey(keysym) }
    }

    func sendShortcut(_ held: [RemoteModifier], key: UInt32) {
        hold(held) { client?.sendKey(key) }
    }

    func tapModifier(_ modifier: RemoteModifier) {
        modifiers.tap(modifier)
    }

    private func withModifiers(_ action: () -> Void) {
        let held = modifiers.active
        hold(held, action)
        if !held.isEmpty { modifiers.consume() }
    }

    private func hold(_ held: [RemoteModifier], _ action: () -> Void) {
        for modifier in held { client?.sendKeyEvent(modifier.keysym, isDown: true) }
        action()
        for modifier in held.reversed() { client?.sendKeyEvent(modifier.keysym, isDown: false) }
    }

    private func wirePoint(_ point: CGPoint) -> (UInt16, UInt16) {
        let x = min(max(point.x, 0), max(remoteSize.width - 1, 0))
        let y = min(max(point.y, 0), max(remoteSize.height - 1, 0))
        return (UInt16(x), UInt16(y))
    }

    func setPerformanceMode(_ mode: RFBPerformanceMode) {
        guard performanceMode != mode else { return }
        performanceMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey)
        if let client, !client.setPerformanceMode(mode) { reconnect() }
    }

    func refreshScreen() {
        client?.requestFullRefresh()
    }

#if DEBUG
    func prepareUITestSession() {
        guard let image = (try? RFBFrameBuffer(width: 1_440, height: 900))?.makeImage() else { return }
        frame = image
        hasFrame = true
        remoteSize = CGSize(width: 1_440, height: 900)
        phase = .connected
    }
#endif
}
