import XCTest
@testable import TailVNC

final class RFBPerformanceModeTests: XCTestCase {
    func testModesTradeBandwidthForImageQuality() {
        XCTAssertLessThan(
            RFBPerformanceMode.responsive.jpegQualityLevel,
            RFBPerformanceMode.balanced.jpegQualityLevel
        )
        XCTAssertLessThan(
            RFBPerformanceMode.balanced.jpegQualityLevel,
            RFBPerformanceMode.sharp.jpegQualityLevel
        )
        XCTAssertEqual(
            RFBPerformanceMode.responsive.orderedEncodings(isAppleServer: false),
            [7, 16, 6, 1, 0, -239, -223, -224, -313, -255, -30]
        )
        XCTAssertEqual(RFBPerformanceMode.sharp.jpegQualityEncoding, -23)
    }

    func testAppleServerIsOfferedOnlyTheCompressionItSupports() {
        for mode in RFBPerformanceMode.allCases {
            XCTAssertEqual(mode.orderedEncodings(isAppleServer: true), [16, 6, 1, 0, -239, -223, -224])
        }
        XCTAssertEqual(RFBPerformanceMode.responsive.pixelFormat(isAppleServer: true), .thousands)
        XCTAssertEqual(RFBPerformanceMode.balanced.pixelFormat(isAppleServer: true), .fullColor)
        // The Tight decoder expects 24-bit color.
        XCTAssertEqual(RFBPerformanceMode.responsive.pixelFormat(isAppleServer: false), .fullColor)
    }
}
