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
    case failed(String, retryable: Bool)
}

enum RFBClientError: LocalizedError {
    case invalidHost
    case invalidPort
    case connectionFailed(String)
    case unreachable
    case timedOut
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
        case .unreachable:
            return "Can’t reach this computer. Check that Tailscale is connected on both devices, and that Screen Sharing is on."
        case .timedOut:
            return "The computer didn’t answer. Check that it’s awake and that Tailscale is connected on both devices."
        case .unexpectedEndOfStream:
            return "The VNC server closed the connection."
        case .invalidProtocolVersion(let value):
            return "Unsupported RFB greeting: \(value)"
        case .serverRejected(let reason):
            return "The VNC server rejected the connection: \(reason)"
        case .authenticationUnavailable(let method, let types):
            return "This computer doesn’t offer \(method) sign-in (types: \(types)). Try the other sign-in method."
        case .authenticationFailed(let reason):
            return "The computer didn’t accept this sign-in (\(reason))."
        case .unsupportedServerMessage(let type):
            return "The server sent unsupported message type \(type)."
        case .unsupportedEncoding(let encoding):
            return "The server sent unsupported framebuffer encoding \(encoding)."
        case .malformedMessage:
            return "The VNC server sent a malformed protocol message."
        }
    }

    /// Whether trying again with the same details could reasonably succeed.
    var isRetryable: Bool {
        switch self {
        case .connectionFailed, .unreachable, .timedOut, .unexpectedEndOfStream:
            return true
        default:
            return false
        }
    }
}

struct RemoteCursor {
    /// Nil when the remote computer has hidden its pointer.
    let image: CGImage?
    let hotspot: CGPoint
    let size: CGSize
}

final class RFBClient: @unchecked Sendable {
    var onStatus: ((RFBConnectionStatus) -> Void)?
    var onFrame: ((CGImage, CGSize) -> Void)?
    var onCursor: ((RemoteCursor) -> Void)?

    private let networkQueue = DispatchQueue(label: "com.sancerio.tailvnc.rfb")
    private var connection: NWConnection?
    private var sessionTask: Task<Void, Never>?
    private var framebuffer: RFBFrameBuffer?
    private var tightDecoder: TightDecoder?
    private var zrleDecoder: ZRLEDecoder?
    private var zlibStream: RFBZlibStream?
    private var isAppleServer = false
    private var pixelFormat: RFBPixelFormat = .fullColor
    private var handshakeTimedOut = false
    private var performanceMode: RFBPerformanceMode = .responsive
    private var continuousUpdatesSupported = false
    private var continuousUpdatesEnabled = false
    private var remoteWidth: UInt16 = 0
    private var remoteHeight: UInt16 = 0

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
                guard !Task.isCancelled else { return }
                let reported = self.handshakeTimedOut ? RFBClientError.timedOut : error
                self.publish(.failed(
                    reported.localizedDescription,
                    retryable: (reported as? RFBClientError)?.isRetryable ?? false
                ))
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
        zrleDecoder = nil
        zlibStream = nil
        continuousUpdatesSupported = false
        continuousUpdatesEnabled = false
        if notify {
            publish(.disconnected)
        }
    }

    func sendPointer(x: UInt16, y: UInt16, buttonMask: UInt8) {
        var message = Data([5, buttonMask])
        message.appendUInt16BE(x)
        message.appendUInt16BE(y)
        enqueueInputMessage(message)
    }

    /// Presses and releases wheel buttons at a position. Positive `vertical`
    /// scrolls towards the top, positive `horizontal` towards the left.
    func sendScroll(vertical: Int, horizontal: Int, x: UInt16, y: UInt16) {
        for (steps, positive, negative) in [(vertical, UInt8(8), UInt8(16)), (horizontal, 32, 64)] {
            for _ in 0..<abs(steps) {
                sendPointer(x: x, y: y, buttonMask: steps > 0 ? positive : negative)
                sendPointer(x: x, y: y, buttonMask: 0)
            }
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

    func sendKeyEvent(_ keysym: UInt32, isDown: Bool) {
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

    /// Returns false when the change needs a new connection. Updates already in
    /// flight use the old pixel format and cannot be told apart from new ones.
    func setPerformanceMode(_ mode: RFBPerformanceMode) -> Bool {
        guard remoteWidth > 0, remoteHeight > 0 else {
            return false
        }
        guard mode.pixelFormat(isAppleServer: isAppleServer) == pixelFormat else { return false }
        performanceMode = mode

        var messages = encodingsMessage()
        messages.append(Self.framebufferRequest(
            incremental: false,
            width: remoteWidth,
            height: remoteHeight
        ))
        enqueueInputMessage(messages)
        return true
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
        // Notice a dropped network in seconds, so the session can reconnect.
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: nwPort,
            using: parameters
        )
        self.connection = connection
        try await start(connection)
        publish(.negotiating)
        let handshakeDeadline = DispatchWorkItem { [weak self, weak connection] in
            self?.handshakeTimedOut = true
            connection?.cancel()
        }
        networkQueue.asyncAfter(deadline: .now() + 20, execute: handshakeDeadline)
        defer { handshakeDeadline.cancel() }

        let greetingData = try await receiveExactly(12)
        guard let greeting = String(data: greetingData, encoding: .ascii),
              greeting.hasPrefix("RFB ") else {
            throw RFBClientError.invalidProtocolVersion(String(decoding: greetingData, as: UTF8.self))
        }
        isAppleServer = greeting == "RFB 003.889\n"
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
        framebuffer = try RFBFrameBuffer(width: width, height: height)
        tightDecoder = try TightDecoder()
        zrleDecoder = try ZRLEDecoder()
        zlibStream = try RFBZlibStream()
        pixelFormat = performanceMode.pixelFormat(isAppleServer: isAppleServer)
        handshakeDeadline.cancel()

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
                case .waiting(let error):
                    // Refused means the computer is up but nothing is listening.
                    // Other waits may resolve once the tunnel comes up.
                    guard case .posix(.ECONNREFUSED) = error, gate.claim() else { return }
                    connection.cancel()
                    continuation.resume(throwing: RFBClientError.unreachable)
                case .cancelled:
                    guard gate.claim() else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            connection.start(queue: networkQueue)
            networkQueue.asyncAfter(deadline: .now() + 15) {
                guard gate.claim() else { return }
                connection.cancel()
                continuation.resume(throwing: RFBClientError.unreachable)
            }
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
        try await send(pixelFormat.setPixelFormatMessage)
    }

    private func sendEncodings() async throws {
        try await send(encodingsMessage())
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

        var changedPixels = false
        var rectanglesRemaining = rectangleCount
        while rectanglesRemaining > 0 {
            rectanglesRemaining -= 1
            let rectangle = try await receiveExactly(12)
            let x = Int(try rectangle.uint16BE(at: 0))
            let y = Int(try rectangle.uint16BE(at: 2))
            let width = Int(try rectangle.uint16BE(at: 4))
            let height = Int(try rectangle.uint16BE(at: 6))
            let encoding = Int32(bitPattern: try rectangle.uint32BE(at: 8))

            if encoding != -239, encoding != -224 { changedPixels = true }
            switch encoding {
            case 0:
                let byteCount = width * height * pixelFormat.bytesPerPixel
                guard byteCount >= 0, byteCount <= 1_073_741_824 else {
                    throw RFBClientError.malformedMessage
                }
                let pixels = try await receiveExactly(byteCount)
                try framebuffer?.applyRGBA(
                    x: x,
                    y: y,
                    width: width,
                    height: height,
                    pixels: try pixelFormat.rgbaData(from: pixels, count: width * height)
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
            case 6, 16:
                let pixels = try await receiveZlibRectangle(encoding: encoding, width: width, height: height)
                try framebuffer?.applyRGBA(x: x, y: y, width: width, height: height, pixels: pixels)
            case -239:
                try await receiveCursor(hotspotX: x, hotspotY: y, width: width, height: height)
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

        if changedPixels, let framebuffer, let image = framebuffer.makeImage() {
            let size = CGSize(width: framebuffer.width, height: framebuffer.height)
            DispatchQueue.main.async { [weak self] in
                self?.onFrame?(image, size)
            }
        }
    }

    private func receiveZlibRectangle(encoding: Int32, width: Int, height: Int) async throws -> Data {
        // Check the size before decoding: the server chooses it, and it sets how
        // much memory the decoder is allowed to use.
        guard let framebuffer, width <= framebuffer.width, height <= framebuffer.height else {
            throw RFBClientError.malformedMessage
        }
        let length = Int(try await receiveExactly(4).uint32BE(at: 0))
        guard length <= 268_435_456 else { throw RFBClientError.malformedMessage }
        let compressed = try await receiveExactly(length)
        guard let zrleDecoder, let zlibStream else { throw CancellationError() }
        if encoding == 16 {
            return try zrleDecoder.decode(compressed, width: width, height: height, format: pixelFormat)
        }
        let pixels = try zlibStream.decompress(
            compressed,
            expectedSize: width * height * pixelFormat.bytesPerPixel
        )
        return try pixelFormat.rgbaData(from: pixels, count: width * height)
    }

    private func receiveCursor(hotspotX: Int, hotspotY: Int, width: Int, height: Int) async throws {
        guard width <= 1_024, height <= 1_024 else { throw RFBClientError.malformedMessage }
        let pixels = try await receiveExactly(width * height * pixelFormat.bytesPerPixel)
        let maskStride = (width + 7) / 8
        let mask = try await receiveExactly(maskStride * height)

        var image: CGImage?
        if width > 0, height > 0 {
            var rgba = try pixelFormat.rgbaData(from: pixels, count: width * height)
            for row in 0..<height {
                for column in 0..<width
                where mask[row * maskStride + column / 8] & (0x80 >> UInt8(column % 8)) == 0 {
                    let offset = (row * width + column) * 4
                    rgba.replaceSubrange(offset..<(offset + 4), with: [0, 0, 0, 0])
                }
            }
            image = RFBFrameBuffer.makeImage(rgba: rgba, width: width, height: height, hasAlpha: true)
        }
        let cursor = RemoteCursor(
            image: image,
            hotspot: CGPoint(x: hotspotX, y: hotspotY),
            size: CGSize(width: width, height: height)
        )
        DispatchQueue.main.async { [weak self] in
            self?.onCursor?(cursor)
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

    private func encodingsMessage() -> Data {
        let encodings = performanceMode.orderedEncodings(isAppleServer: isAppleServer)
        var message = Data([2, 0])
        message.appendUInt16BE(UInt16(encodings.count))
        for encoding in encodings {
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
