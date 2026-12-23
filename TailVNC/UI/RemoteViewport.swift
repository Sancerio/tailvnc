import CoreGraphics

struct RemoteViewport {
    static let minimumScale: CGFloat = 1
    // The canvas already excludes the controls and keyboard. A little overscroll
    // keeps the screen's own edges clear of rounded corners and fingertips.
    static let edgeRevealPadding: CGFloat = 24

    /// Lets a large or high-resolution display zoom to two points per pixel.
    static func maximumScale(fittedWidth: CGFloat, remoteWidth: CGFloat) -> CGFloat {
        guard fittedWidth > 0 else { return 4 }
        return max(4, 2 * remoteWidth / fittedWidth)
    }

    /// The zoom at which the remote screen covers the whole canvas.
    static func fillScale(fitted: CGSize, available: CGSize) -> CGFloat {
        guard fitted.width > 0, fitted.height > 0 else { return 1 }
        return max(available.width / fitted.width, available.height / fitted.height)
    }

    /// Moves the picture just enough to bring a point inside the canvas margins.
    static func offsetRevealing(
        _ point: CGPoint,
        offset: CGSize,
        available: CGSize,
        margin: CGFloat
    ) -> CGSize {
        var result = offset
        let marginX = min(margin, available.width / 3)
        let marginY = min(margin, available.height / 3)
        if point.x < marginX { result.width += marginX - point.x }
        if point.x > available.width - marginX { result.width -= point.x - (available.width - marginX) }
        if point.y < marginY { result.height += marginY - point.y }
        if point.y > available.height - marginY { result.height -= point.y - (available.height - marginY) }
        return result
    }

    static func fittedRect(remoteSize: CGSize, in available: CGSize) -> CGRect {
        guard remoteSize.width > 0, remoteSize.height > 0 else { return .zero }
        let scale = min(available.width / remoteSize.width, available.height / remoteSize.height)
        let size = CGSize(width: remoteSize.width * scale, height: remoteSize.height * scale)
        return CGRect(
            x: (available.width - size.width) / 2,
            y: (available.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    static func transformedRect(_ displayRect: CGRect, scale: CGFloat, offset: CGSize) -> CGRect {
        let size = CGSize(width: displayRect.width * scale, height: displayRect.height * scale)
        return CGRect(
            x: displayRect.midX + offset.width - size.width / 2,
            y: displayRect.midY + offset.height - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    static func clampedOffset(
        _ proposed: CGSize,
        displayRect: CGRect,
        scale: CGFloat,
        available: CGSize
    ) -> CGSize {
        let scaledWidth = displayRect.width * scale
        let scaledHeight = displayRect.height * scale
        let maximumX = scaledWidth > available.width
            ? (scaledWidth - available.width) / 2 + edgeRevealPadding
            : 0
        let maximumY = scaledHeight > available.height
            ? (scaledHeight - available.height) / 2 + edgeRevealPadding
            : 0
        return CGSize(
            width: min(max(proposed.width, -maximumX), maximumX),
            height: min(max(proposed.height, -maximumY), maximumY)
        )
    }

    static func offsetKeepingAnchor(
        _ anchor: CGPoint,
        available: CGSize,
        startScale: CGFloat,
        targetScale: CGFloat,
        startOffset: CGSize
    ) -> CGSize {
        guard startScale > 0 else { return startOffset }
        let ratio = targetScale / startScale
        let center = CGPoint(x: available.width / 2, y: available.height / 2)
        return CGSize(
            width: anchor.x - center.x - (anchor.x - center.x - startOffset.width) * ratio,
            height: anchor.y - center.y - (anchor.y - center.y - startOffset.height) * ratio
        )
    }

    static func remotePoint(
        _ location: CGPoint,
        transformedRect: CGRect,
        remoteSize: CGSize
    ) -> CGPoint? {
        guard transformedRect.contains(location), remoteSize.width > 0, remoteSize.height > 0 else {
            return nil
        }
        return CGPoint(
            x: (location.x - transformedRect.minX) / transformedRect.width * remoteSize.width,
            y: (location.y - transformedRect.minY) / transformedRect.height * remoteSize.height
        )
    }
}
