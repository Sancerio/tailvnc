import Foundation

enum RFBPerformanceMode: String, CaseIterable, Identifiable, Sendable {
    case responsive
    case balanced
    case sharp

    var id: String { rawValue }

    var title: String {
        switch self {
        case .responsive: return "Low data"
        case .balanced: return "Balanced"
        case .sharp: return "Sharp"
        }
    }

    var detail: String {
        switch self {
        case .responsive: return "Fewer colors, least data"
        case .balanced: return "Full color, best for most connections"
        case .sharp: return "Full color, sharpest picture"
        }
    }

    var systemImage: String {
        switch self {
        case .responsive: return "hare.fill"
        case .balanced: return "dial.medium.fill"
        case .sharp: return "sparkles.rectangle.stack.fill"
        }
    }

    // RFB Tight JPEG levels are 0...9. Lower quality reduces bandwidth.
    var jpegQualityLevel: Int32 {
        switch self {
        case .responsive: return 2
        case .balanced: return 6
        case .sharp: return 9
        }
    }

    // Keep compression modest in responsive mode to avoid trading network delay
    // for excessive server-side CPU work.
    var compressionLevel: Int32 {
        switch self {
        case .responsive: return 1
        case .balanced: return 4
        case .sharp: return 6
        }
    }

    var jpegQualityEncoding: Int32 { -32 + jpegQualityLevel }
    var compressionEncoding: Int32 { -256 + compressionLevel }

    /// Apple's server ignores the Tight quality hints, so fewer colors is the only
    /// lever that reduces its stream.
    func pixelFormat(isAppleServer: Bool) -> RFBPixelFormat {
        isAppleServer && self == .responsive ? .thousands : .fullColor
    }

    /// Encodings in order of preference. macOS Screen Sharing has no Tight encoder
    /// and falls back to raw pixels unless ZRLE or Zlib is offered.
    func orderedEncodings(isAppleServer: Bool) -> [Int32] {
        let pixels: [Int32] = isAppleServer
            ? [16, 6, 1, 0] // ZRLE, Zlib, CopyRect, Raw
            : [7, 16, 6, 1, 0] // Tight first where it exists
        let pseudo: [Int32] = [
            -239, // Cursor shape, drawn locally so the pointer never lags
            -223, // DesktopSize
            -224 // LastRect lets a server start an update before counting every rectangle
        ]
        guard !isAppleServer else { return pixels + pseudo }
        return pixels + pseudo + [
            -313, // ContinuousUpdates; unsupported servers safely ignore it
            compressionEncoding,
            jpegQualityEncoding
        ]
    }
}
