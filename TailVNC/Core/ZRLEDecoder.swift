import Foundation

/// Decodes ZRLE (RFC 6143 §7.7.6). This is the best encoding Apple's Screen
/// Sharing server offers to third-party viewers; without it a Mac sends raw pixels.
final class ZRLEDecoder {
    private static let tileSize = 64
    private let stream: RFBZlibStream

    init() throws {
        stream = try RFBZlibStream()
    }

    func decode(_ compressed: Data, width: Int, height: Int, format: RFBPixelFormat) throws -> Data {
        let area = width * height
        let tiles = ((width + 63) / 64) * ((height + 63) / 64)
        // Worst case is one run per pixel, plus a full palette per tile.
        let limit = area * (format.compactBytesPerPixel + 1) + tiles * 512 + 64
        let packed = try stream.decompressAvailable(compressed, limit: limit)
        guard area > 0 else { return Data() }

        var output = Data(count: area * 4)
        try output.withUnsafeMutableBytes { outputBytes in
            try packed.withUnsafeBytes { inputBytes in
                let pixels = outputBytes.bindMemory(to: UInt32.self)
                var reader = Reader(bytes: inputBytes.bindMemory(to: UInt8.self), format: format)
                for tileY in stride(from: 0, to: height, by: Self.tileSize) {
                    for tileX in stride(from: 0, to: width, by: Self.tileSize) {
                        try Self.decodeTile(
                            &reader,
                            into: pixels,
                            origin: tileY * width + tileX,
                            stride: width,
                            width: min(Self.tileSize, width - tileX),
                            height: min(Self.tileSize, height - tileY)
                        )
                    }
                }
            }
        }
        return output
    }

    private static func decodeTile(
        _ reader: inout Reader,
        into pixels: UnsafeMutableBufferPointer<UInt32>,
        origin: Int,
        stride: Int,
        width: Int,
        height: Int
    ) throws {
        let subencoding = Int(try reader.byte())
        let count = width * height

        switch subencoding {
        case 0:
            for row in 0..<height {
                for column in 0..<width {
                    pixels[origin + row * stride + column] = try reader.pixel()
                }
            }

        case 1:
            let color = try reader.pixel()
            for row in 0..<height {
                for column in 0..<width {
                    pixels[origin + row * stride + column] = color
                }
            }

        case 2...16:
            let palette = try reader.palette(count: subencoding)
            let bits = subencoding == 2 ? 1 : (subencoding <= 4 ? 2 : 4)
            let mask = (1 << bits) - 1
            for row in 0..<height {
                var current = 0
                var remaining = 0
                for column in 0..<width {
                    if remaining == 0 {
                        current = Int(try reader.byte())
                        remaining = 8
                    }
                    remaining -= bits
                    let index = (current >> remaining) & mask
                    guard index < palette.count else { throw RFBClientError.malformedMessage }
                    pixels[origin + row * stride + column] = palette[index]
                }
            }

        case 128:
            var position = 0
            while position < count {
                let color = try reader.pixel()
                let length = try reader.runLength()
                guard length <= count - position else { throw RFBClientError.malformedMessage }
                for offset in position..<(position + length) {
                    pixels[origin + (offset / width) * stride + offset % width] = color
                }
                position += length
            }

        case 130...255:
            let palette = try reader.palette(count: subencoding - 128)
            var position = 0
            while position < count {
                let code = Int(try reader.byte())
                let index = code & 0x7f
                guard index < palette.count else { throw RFBClientError.malformedMessage }
                let length = code & 0x80 == 0 ? 1 : try reader.runLength()
                guard length <= count - position else { throw RFBClientError.malformedMessage }
                for offset in position..<(position + length) {
                    pixels[origin + (offset / width) * stride + offset % width] = palette[index]
                }
                position += length
            }

        default:
            throw RFBClientError.malformedMessage
        }
    }

    private struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        let format: RFBPixelFormat
        var position = 0

        init(bytes: UnsafeBufferPointer<UInt8>, format: RFBPixelFormat) {
            self.bytes = bytes
            self.format = format
        }

        @inline(__always)
        mutating func byte() throws -> UInt8 {
            guard position < bytes.count else { throw RFBClientError.malformedMessage }
            defer { position += 1 }
            return bytes[position]
        }

        @inline(__always)
        mutating func pixel() throws -> UInt32 {
            let size = format.compactBytesPerPixel
            guard position + size <= bytes.count, let base = bytes.baseAddress else {
                throw RFBClientError.malformedMessage
            }
            defer { position += size }
            return format.rgba(at: base + position).littleEndian
        }

        mutating func palette(count: Int) throws -> [UInt32] {
            var colors: [UInt32] = []
            colors.reserveCapacity(count)
            for _ in 0..<count { colors.append(try pixel()) }
            return colors
        }

        mutating func runLength() throws -> Int {
            var length = 1
            while true {
                let value = Int(try byte())
                length += value
                // No tile holds more than 64×64 pixels, so stop early on garbage.
                guard length <= 4_096 else { throw RFBClientError.malformedMessage }
                if value != 255 { return length }
            }
        }
    }
}
