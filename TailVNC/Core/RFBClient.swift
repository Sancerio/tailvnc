import CoreGraphics
import Foundation
import Network

enum RFBConnectionStatus: Equatable {
    case idle
    case connecting
    case negotiating
    case authenticating
    case connected(name: String, width: Int, height: Int)
    case disconnected
    case failed(String)
}

enum RFBClientError: LocalizedError {
    case invalidHost
    case invalidPort
    case connectionFailed(String)
    case unexpectedEndOfStream
    case invalidProtocolVersion(String)
    case serverRejected(String)
    case authenticationUnavailable(String, [UInt8])
    case authenticationFailed(String)
    case unsupportedServerMessage(UInt8)
    case unsupportedEncoding(Int32)
    case malformedMessage

    var errorDescription: String? {
        switch self {
        case .invalidHost:
            return "Enter a valid host or IP address."
        case .invalidPort:
            return "Enter a TCP port between 1 and 65535."
        case .connectionFailed(let message):
            return "Connection failed: \(message)"
        case .unexpectedEndOfStream:
            return "The VNC server closed the connection."
        case .invalidProtocolVersion(let value):
            return "Unsupported RFB greeting: \(value)"
        case .serverRejected(let reason):
            return "The VNC server rejected the connection: \(reason)"
        case .authenticationUnavailable(let method, let types):
            return "The server does not offer \(method) authentication (types: \(types))."
        case .authenticationFailed(let reason):
            return "VNC authentication failed: \(reason)"
        case .unsupportedServerMessage(let type):
            return "The server sent unsupported message type \(type)."
        case .unsupportedEncoding(let encoding):
            return "The server sent unsupported framebuffer encoding \(encoding)."
        case .malformedMessage:
            return "The VNC server sent a malformed protocol message."
        }
    }
}

final class RFBClient: @unchecked Sendable {
    var onStatus: ((RFBConnectionStatus) -> Void)?
    var onFrame: ((CGImage, CGSize) -> Void)?

    private let networkQueue = DispatchQueue(label: "com.sancerio.tailvnc.rfb")
    private var connection: NWConnection?
    private var sessionTask: Task<Void, Never>?
    private var framebuffer: RFBFrameBuffer?
    private var tightDecoder: TightDecoder?
    private var performanceMode: RFBPerformanceMode = .responsive
    private var continuousUpdatesSupported = false
    private var continuousUpdatesEnabled = false
    private var remoteWidth: UInt16 = 0
    private var remoteHeight: UInt16 = 0
    private var lastPointerX: UInt16 = 0
    private var lastPointerY: UInt16 = 0

    func connect(
        host: String,
        port: UInt16,
        authentication: RFBAuthentication,
        performanceMode: RFBPerformanceMode = .responsive
    ) {
        disconnect(notify: false)
        self.performanceMode = performanceMode
        publish(.connecting)
        sessionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.run(host: host, port: port, authentication: authentication)
            } catch is CancellationError {
                self.publish(.disconnected)
            } catch {
                self.publish(.failed(error.localizedDescription))
                self.connection?.cancel()
            }
        }
    }

    func disconnect() {
        disconnect(notify: true)
    }

    private func disconnect(notify: Bool) {
        sessionTask?.cancel()
        sessionTask = nil
        connection?.cancel()
        connection = nil
        framebuffer = nil
        tightDecoder = nil
        continuousUpdatesSupported = false
        continuousUpdatesEnabled = false
        if notify {
            publish(.disconnected)
        }
    }

    func sendPointer(x: UInt16, y: UInt16, buttonMask: UInt8) {
        lastPointerX = x
        lastPointerY = y
        var message = Data([5, buttonMask])
        message.appendUInt16BE(x)
        message.appendUInt16BE(y)
        enqueueInputMessage(message)
    }

    func sendScroll(up: Bool, steps: Int = 2) {
        let mask: UInt8 = up ? 8 : 16
        for _ in 0..<max(1, steps) {
            sendPointer(x: lastPointerX, y: lastPointerY, buttonMask: mask)
            sendPointer(x: lastPointerX, y: lastPointerY, buttonMask: 0)
        }
    }

    func sendKey(_ keysym: UInt32) {
        sendKeyEvent(keysym, isDown: true)
        sendKeyEvent(keysym, isDown: false)
    }

    func sendText(_ text: String) {
        for scalar in text.unicodeScalars {
            let value = scalar.value <= 0xff ? scalar.value : 0x0100_0000 | scalar.value
            sendKey(value)
        }
    }

    private func sendKeyEvent(_ keysym: UInt32, isDown: Bool) {
        var message = Data([4, isDown ? 1 : 0, 0, 0])
        message.appendUInt32BE(keysym)
        enqueueInputMessage(message)
    }

    func requestFullRefresh() {
        guard remoteWidth > 0, remoteHeight > 0 else { return }
        var message = Data([3, 0])
        message.appendUInt16BE(0)
        message.appendUInt16BE(0)
        message.appendUInt16BE(remoteWidth)
        message.appendUInt16BE(remoteHeight)
        enqueueInputMessage(message)
    }

    func setPerformanceMode(_ mode: RFBPerformanceMode) {
        performanceMode = mode
        guard remoteWidth > 0, remoteHeight > 0 else { return }

        var messages = Self.encodingsMessage(for: mode)
        messages.append(Self.framebufferRequest(
            incremental: false,
            width: remoteWidth,
            height: remoteHeight
        ))
        enqueueInputMessage(messages)
    }

    private func enqueueInputMessage(_ message: Data) {
        networkQueue.async { [weak self] in
            guard let connection = self?.connection else { return }
            connection.send(content: message, completion: .contentProcessed { _ in })
        }
    }

    private func run(host: String, port: UInt16, authentication: RFBAuthentication) async throws {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RFBClientError.invalidHost
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RFBClientError.invalidPort
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: nwPort,
            using: parameters
        )
        self.connection = connection
        try await start(connection)
        publish(.negotiating)

        let greetingData = try await receiveExactly(12)
        guard let greeting = String(data: greetingData, encoding: .ascii),
              greeting.hasPrefix("RFB ") else {
            throw RFBClientError.invalidProtocolVersion(String(decoding: greetingData, as: UTF8.self))
        }
        let isAppleServer = greeting == "RFB 003.889\n"
        let useAppleAccount: Bool
        if case .macAccount = authentication {
            useAppleAccount = isAppleServer
        } else {
            useAppleAccount = false
        }
        let clientGreeting = useAppleAccount ? "RFB 003.889\n" : "RFB 003.008\n"
        try await send(Data(clientGreeting.utf8))

        let securityCount = Int(try await receiveExactly(1)[0])
        if securityCount == 0 {
            let reason = try await readLengthPrefixedString()
            throw RFBClientError.serverRejected(reason)
        }
        let securityTypes = Array(try await receiveExactly(securityCount))
        publish(.authenticating)
        switch authentication {
        case .macAccount(let username, let password):
            guard useAppleAccount, securityTypes.contains(AppleRSAAuthentication.securityType) else {
                throw RFBClientError.authenticationUnavailable("Mac account", securityTypes)
            }
            var selectionAndRequest = Data([AppleRSAAuthentication.securityType])
            selectionAndRequest.append(AppleRSAAuthentication.keyRequest)
            try await send(selectionAndRequest)
            try await performAppleRSAAuthentication(username: username, password: password)

        case .vncPassword(let password):
            guard securityTypes.contains(2) else {
                throw RFBClientError.authenticationUnavailable("VNC password", securityTypes)
            }
            try await send(Data([2]))
            let challenge = try await receiveExactly(16)
            let response = try VNCAuthentication.response(challenge: challenge, password: password)
            try await send(response)
        }

        let securityResult = try await receiveExactly(4).uint32BE(at: 0)
        guard securityResult == 0 else {
            let reason = (try? await readLengthPrefixedString()) ?? "password rejected"
            throw RFBClientError.authenticationFailed(reason)
        }

        try await send(Data([1]))
        let serverHeader = try await receiveExactly(24)
        let width = Int(try serverHeader.uint16BE(at: 0))
        let height = Int(try serverHeader.uint16BE(at: 2))
        let nameLength = Int(try serverHeader.uint32BE(at: 20))
        guard nameLength >= 0, nameLength <= 1_048_576 else {
            throw RFBClientError.malformedMessage
        }
        let nameData = try await receiveExactly(nameLength)
        let name = String(data: nameData, encoding: .utf8) ?? "Remote computer"

        remoteWidth = UInt16(width)
        remoteHeight = UInt16(height)
        lastPointerX = UInt16(width / 2)
        lastPointerY = UInt16(height / 2)
        framebuffer = try RFBFrameBuffer(width: width, height: height)
        tightDecoder = try TightDecoder()

        try await sendPixelFormat()
        try await sendEncodings()
        try await requestFramebufferUpdate(incremental: false)
        publish(.connected(name: name, width: width, height: height))

        while !Task.isCancelled {
            try await receiveServerMessage()
        }
    }

    private func performAppleRSAAuthentication(username: String, password: String) async throws {
        let packetLength = Int(try await receiveExactly(4).uint32BE(at: 0))
        guard packetLength >= 7, packetLength <= 1_048_576 else {
            throw RFBClientError.malformedMessage
        }
        let packet = try await receiveExactly(packetLength)
        let keyLength = Int(try packet.uint32BE(at: 2))
        guard keyLength > 0, 6 + keyLength < packet.count else {
            throw RFBClientError.malformedMessage
        }
        let publicKey = packet.subdata(in: 6..<(6 + keyLength))
        let response = try AppleRSAAuthentication.response(
            publicKeyDER: publicKey,
            username: username,
            password: password
        )
        try await send(response)

        let acknowledgement = try await receiveExactly(4)
        guard acknowledgement == Data(repeating: 0, count: 4) else {
            throw RFBClientError.malformedMessage
        }
    }

    private func start(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard gate.claim() else { return }
                    continuation.resume()
                case .failed(let error):
                    guard gate.claim() else { return }
                    continuation.resume(throwing: RFBClientError.connectionFailed(error.localizedDescription))
                case .cancelled:
                    guard gate.claim() else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: networkQueue)
        }
    }

    private func receiveExactly(_ count: Int) async throws -> Data {
        guard count >= 0 else { throw RFBClientError.malformedMessage }
        if count == 0 { return Data() }

        var result = Data()
        while result.count < count {
            try Task.checkCancellation()
            let remaining = count - result.count
            let chunk: Data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                guard let connection else {
                    continuation.resume(throwing: RFBClientError.unexpectedEndOfStream)
                    return
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, complete, error in
                    if let error {
                        continuation.resume(throwing: RFBClientError.connectionFailed(error.localizedDescription))
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if complete {
                        continuation.resume(throwing: RFBClientError.unexpectedEndOfStream)
                    } else {
                        continuation.resume(throwing: RFBClientError.unexpectedEndOfStream)
                    }
                }
            }
            result.append(chunk)
        }
        return result
    }

    private func send(_ data: Data) async throws {
        try Task.checkCancellation()
        guard let connection else {
            throw RFBClientError.unexpectedEndOfStream
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: RFBClientError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func readLengthPrefixedString() async throws -> String {
        let length = Int(try await receiveExactly(4).uint32BE(at: 0))
        guard length >= 0, length <= 1_048_576 else {
            throw RFBClientError.malformedMessage
        }
        let data = try await receiveExactly(length)
        return String(data: data, encoding: .utf8) ?? "unknown reason"
    }

    private func sendPixelFormat() async throws {
        var message = Data([0, 0, 0, 0])
        message.append(contentsOf: [32, 24, 0, 1])
        message.appendUInt16BE(255)
        message.appendUInt16BE(255)
        message.appendUInt16BE(255)
        message.append(contentsOf: [16, 8, 0, 0, 0, 0])
        try await send(message)
    }

    private func sendEncodings() async throws {
        try await send(Self.encodingsMessage(for: performanceMode))
    }

    private func requestFramebufferUpdate(incremental: Bool) async throws {
        try await send(Self.framebufferRequest(
            incremental: incremental,
            width: remoteWidth,
            height: remoteHeight
        ))
    }

    private func receiveServerMessage() async throws {
        let type = try await receiveExactly(1)[0]
        switch type {
        case 0:
            try await receiveFramebufferUpdate()
        case 1:
            try await discardColorMap()
        case 2:
            break
        case 3:
            let header = try await receiveExactly(7)
            let length = Int(try header.uint32BE(at: 3))
            guard length >= 0, length <= 16_777_216 else {
                throw RFBClientError.malformedMessage
            }
            _ = try await receiveExactly(length)
        case 150:
            try await handleEndOfContinuousUpdates()
        default:
            throw RFBClientError.unsupportedServerMessage(type)
        }
    }

    private func receiveFramebufferUpdate() async throws {
        let header = try await receiveExactly(3)
        let rectangleCount = Int(try header.uint16BE(at: 1))

        // Keep the next pull request in flight while this update is decoded. This
        // hides one client/server turn behind JPEG/zlib work on high-latency links.
        if !continuousUpdatesEnabled {
            try await requestFramebufferUpdate(incremental: true)
        }

        var rectanglesRemaining = rectangleCount
        while rectanglesRemaining > 0 {
            rectanglesRemaining -= 1
            let rectangle = try await receiveExactly(12)
            let x = Int(try rectangle.uint16BE(at: 0))
            let y = Int(try rectangle.uint16BE(at: 2))
            let width = Int(try rectangle.uint16BE(at: 4))
            let height = Int(try rectangle.uint16BE(at: 6))
            let encoding = Int32(bitPattern: try rectangle.uint32BE(at: 8))

            switch encoding {
            case 0:
                let byteCount = width * height * 4
                guard byteCount >= 0, byteCount <= 1_073_741_824 else {
                    throw RFBClientError.malformedMessage
                }
                let pixels = try await receiveExactly(byteCount)
                try framebuffer?.applyRawBGRA(
                    x: x,
                    y: y,
                    width: width,
                    height: height,
                    pixels: pixels
                )
            case 1:
                let source = try await receiveExactly(4)
                try framebuffer?.applyCopyRect(
                    sourceX: Int(try source.uint16BE(at: 0)),
                    sourceY: Int(try source.uint16BE(at: 2)),
                    destinationX: x,
                    destinationY: y,
                    width: width,
                    height: height
                )
            case 7:
                guard let tightDecoder else {
                    throw RFBClientError.malformedMessage
                }
                let pixels = try await tightDecoder.decodeRectangle(
                    width: width,
                    height: height,
                    readExactly: { [weak self] count in
                        guard let self else {
                            throw RFBClientError.unexpectedEndOfStream
                        }
                        return try await self.receiveExactly(count)
                    }
                )
                try framebuffer?.applyRGBA(
                    x: x,
                    y: y,
                    width: width,
                    height: height,
                    pixels: pixels
                )
            case -223:
                remoteWidth = UInt16(width)
                remoteHeight = UInt16(height)
                try framebuffer?.resize(width: width, height: height)
            case -224:
                rectanglesRemaining = 0
            default:
                throw RFBClientError.unsupportedEncoding(encoding)
            }
        }

        if let framebuffer, let image = framebuffer.makeImage() {
            let size = CGSize(width: framebuffer.width, height: framebuffer.height)
            DispatchQueue.main.async { [weak self] in
                self?.onFrame?(image, size)
            }
        }
    }

    private func handleEndOfContinuousUpdates() async throws {
        if !continuousUpdatesSupported {
            continuousUpdatesSupported = true
            try await send(Self.continuousUpdatesMessage(
                enabled: true,
                width: remoteWidth,
                height: remoteHeight
            ))
            continuousUpdatesEnabled = true
        } else if continuousUpdatesEnabled {
            // Some servers acknowledge the capability but decline streaming.
            // Fall back to the pipelined pull loop without dropping the session.
            continuousUpdatesEnabled = false
            try await requestFramebufferUpdate(incremental: true)
        }
    }

    private static func encodingsMessage(for mode: RFBPerformanceMode) -> Data {
        var message = Data([2, 0])
        message.appendUInt16BE(UInt16(mode.orderedEncodings.count))
        for encoding in mode.orderedEncodings {
            message.appendInt32BE(encoding)
        }
        return message
    }

    private static func framebufferRequest(
        incremental: Bool,
        width: UInt16,
        height: UInt16
    ) -> Data {
        var message = Data([3, incremental ? 1 : 0])
        message.appendUInt16BE(0)
        message.appendUInt16BE(0)
        message.appendUInt16BE(width)
        message.appendUInt16BE(height)
        return message
    }

    private static func continuousUpdatesMessage(
        enabled: Bool,
        width: UInt16,
        height: UInt16
    ) -> Data {
        var message = Data([150, enabled ? 1 : 0])
        message.appendUInt16BE(0)
        message.appendUInt16BE(0)
        message.appendUInt16BE(width)
        message.appendUInt16BE(height)
        return message
    }

    private func discardColorMap() async throws {
        let header = try await receiveExactly(5)
        let colorCount = Int(try header.uint16BE(at: 3))
        _ = try await receiveExactly(colorCount * 6)
    }

    private func publish(_ status: RFBConnectionStatus) {
        DispatchQueue.main.async { [weak self] in
            self?.onStatus?(status)
        }
    }
}

private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isClaimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isClaimed else { return false }
        isClaimed = true
        return true
    }
}
