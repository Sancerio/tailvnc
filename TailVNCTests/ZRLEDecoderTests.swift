import XCTest
@testable import TailVNC

/// Compresses like a server does: one stream for the session, flushed per rectangle.
final class ZlibFixture {
    private var stream = z_stream()

    init() throws {
        let status = deflateInit_(&stream, 6, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw RFBZlibError.initializationFailed(status) }
    }

    deinit { deflateEnd(&stream) }

    func compress(_ data: Data) throws -> Data {
        var output = [UInt8](repeating: 0, count: data.count * 2 + 1_024)
        let capacity = output.count
        var input = [UInt8](data)
        input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.baseAddress
                stream.avail_out = uInt(capacity)
                _ = deflate(&stream, Z_SYNC_FLUSH)
            }
        }
        return Data(output[0..<(capacity - Int(stream.avail_out))])
    }
}

final class ZRLEDecoderTests: XCTestCase {
    private let red: [UInt8] = [0, 0, 255] // compact pixels are B G R
    private let blue: [UInt8] = [255, 0, 0]
    private let R: [UInt8] = [255, 0, 0, 255]
    private let B: [UInt8] = [0, 0, 255, 255]

    private func decode(_ tile: [UInt8], width: Int, height: Int) throws -> [UInt8] {
        try [UInt8](ZRLEDecoder().decode(
            ZlibFixture().compress(Data(tile)),
            width: width,
            height: height,
            format: .fullColor
        ))
    }

    func testRawTile() throws {
        XCTAssertEqual(try decode([0] + red + blue, width: 2, height: 1), R + B)
    }

    func testPackedPaletteTilePadsEachRow() throws {
        XCTAssertEqual(
            try decode([2] + red + blue + [0b0100_0000, 0b1000_0000], width: 2, height: 2),
            R + B + B + R
        )
    }

    func testPlainRunsWrapAcrossRows() throws {
        XCTAssertEqual(try decode([128] + red + [2] + blue + [0], width: 2, height: 2), R + R + R + B)
    }

    func testPaletteRunsMixSinglesAndRuns() throws {
        XCTAssertEqual(try decode([130] + red + blue + [0, 0x81, 2], width: 2, height: 2), R + B + B + B)
    }

    func testLongRunFillsATile() throws {
        // 4,096 pixels = 1 + 255 × 16 + 15
        let runs = [UInt8](repeating: 255, count: 16) + [15]
        let pixels = try decode([128] + red + runs, width: 64, height: 64)
        XCTAssertEqual(pixels.count, 64 * 64 * 4)
        XCTAssertEqual(Array(pixels.suffix(4)), R)
    }

    func testStreamContinuesAcrossRectanglesAndTiles() throws {
        let decoder = try ZRLEDecoder()
        let server = try ZlibFixture()
        let first = try decoder.decode(
            server.compress(Data([1] + red + [1] + blue)), width: 65, height: 1, format: .fullColor
        )
        XCTAssertEqual([UInt8](first.prefix(4)), R)
        XCTAssertEqual([UInt8](first.suffix(4)), B)
        let second = try decoder.decode(
            server.compress(Data([1] + blue)), width: 1, height: 1, format: .fullColor
        )
        XCTAssertEqual([UInt8](second), B)
    }

    func testLargeRawRectangleSpansInflateChunks() throws {
        var tiles: [UInt8] = []
        for _ in 0..<16 { // 256 × 256 as sixteen raw tiles, about 197 KB
            tiles.append(0)
            for index in 0..<4_096 { tiles += [UInt8(index & 255), UInt8(index >> 8), 7] }
        }
        let pixels = try decode(tiles, width: 256, height: 256)
        XCTAssertEqual(pixels.count, 256 * 256 * 4)
        XCTAssertEqual(Array(pixels.suffix(4)), [7, 15, 255, 255])
    }

    func testMalformedTilesAreRejected() {
        XCTAssertThrowsError(try decode([128] + red + [9], width: 2, height: 2)) // run too long
        XCTAssertThrowsError(try decode([0] + red, width: 2, height: 1)) // truncated
        XCTAssertThrowsError(try decode([17], width: 1, height: 1)) // unused subencoding
        XCTAssertThrowsError(try decode([3] + red + blue + red + [0b1100_0000], width: 1, height: 1))
    }

    func testThousandsOfColorsExpandToFullRange() throws {
        let pixels = try RFBPixelFormat.thousands.rgbaData(from: Data([0xff, 0x7f, 0x1f, 0x00]), count: 2)
        XCTAssertEqual([UInt8](pixels), [255, 255, 255, 255, 0, 0, 255, 255])
    }
}
