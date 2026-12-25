import UIKit

/// Hosts the engine's picture layer and keeps it the size of the view.
final class EngineVideoView: UIView {
    var videoLayer: CALayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let videoLayer { layer.addSublayer(videoLayer) }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer?.frame = bounds
        CATransaction.commit()
    }
}

extension ImageCue {
    /// Where a picture subtitle goes on screen: its canvas (usually 1920×1080) is scaled to the
    /// video's width and centred on it, so it lines up even when black bars were cropped off.
    func place(video: CGSize, screen: CGSize, fill: Bool, lift: CGFloat) -> CGRect {
        let source = video.width > 0 && video.height > 0 ? video : canvas
        guard source.width > 0, source.height > 0, canvas.width > 0, canvas.height > 0 else { return .zero }
        let fit = fill ? max(screen.width / source.width, screen.height / source.height)
                       : min(screen.width / source.width, screen.height / source.height)
        let shown = CGSize(width: source.width * fit, height: source.height * fit)
        let scale = shown.width / canvas.width
        let originY = screen.height / 2 - canvas.height * scale / 2
        let originX = (screen.width - shown.width) / 2
        var placed = CGRect(x: originX + rect.minX * scale, y: originY + rect.minY * scale,
                          width: rect.width * scale, height: rect.height * scale)
        // Keep it on screen, and above the controls when they're showing.
        let bottom = screen.height - 12 - lift
        if placed.maxY > bottom && placed.minY > screen.height / 2 { placed.origin.y = bottom - placed.height }
        placed.origin.y = max(8, placed.origin.y)
        return placed
    }
}
