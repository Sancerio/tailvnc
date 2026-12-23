import Foundation

/// The two client pixel formats TailVNC negotiates. Both are little-endian.
enum RFBPixelFormat: Equatable, Sendable {
    /// 32 bits per pixel, 8 bits per channel, laid out in memory as B G R X.
    case fullColor
    /// 16 bits per pixel, 5 bits per channel. Roughly halves the compressed stream.
    case thousands

    var bytesPerPixel: Int { self == .fullColor ? 4 : 2 }

    /// ZRLE drops the unused byte of a 32-bit pixel.
    var compactBytesPerPixel: Int { self == .fullColor ? 3 : 2 }

    var setPixelFormatMessage: Data {
        var message = Data([0, 0, 0, 0])
        switch self {
        case .fullColor:
            message.append(contentsOf: [32, 24, 0, 1])
            for _ in 0..<3 { message.appendUInt16BE(255) }
            message.append(contentsOf: [16, 8, 0, 0, 0, 0])
        case .thousands:
            message.append(contentsOf: [16, 15, 0, 1])
            for _ in 0..<3 { message.appendUInt16BE(31) }
            message.append(contentsOf: [10, 5, 0, 0, 0, 0])
        }
        return message
    }

    /// Reads one pixel as an RGBA value stored little-endian (R in the lowest byte).
    @inline(__always)
    func rgba(at source: UnsafePointer<UInt8>) -> UInt32 {
        switch self {
        case .fullColor:
            return UInt32(source[2]) | UInt32(source[1]) << 8 | UInt32(source[0]) << 16 | 0xff00_0000
        case .thousands:
            let value = UInt32(source[0]) | UInt32(source[1]) << 8
            let red = (value >> 10) & 31, green = (value >> 5) & 31, blue = value & 31
            return (red << 3 | red >> 2)
                | (green << 3 | green >> 2) << 8
                | (blue << 3 | blue >> 2) << 16
                | 0xff00_0000
        }
    }

    /// Converts full-size (not compact) pixels to RGBA.
    func rgbaData(from pixels: Data, count: Int) throws -> Data {
        guard count >= 0, pixels.count == count * bytesPerPixel else {
            throw RFBFrameBufferError.invalidPixelData
        }
        guard count > 0 else { return Data() }
        var output = Data(count: count * 4)
        let stride = bytesPerPixel
        output.withUnsafeMutableBytes { destinationBytes in
            pixels.withUnsafeBytes { sourceBytes in
                let destination = destinationBytes.bindMemory(to: UInt32.self)
                guard let source = sourceBytes.bindMemory(to: UInt8.self).baseAddress else { return }
                for index in 0..<count {
                    destination[index] = rgba(at: source + index * stride).littleEndian
                }
            }
        }
        return output
    }
}
