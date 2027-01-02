import AppKit
import Foundation

private final class DockTileLiveView: NSView {
    var baseIcon: NSImage?
    var phase: Int = 0
    var active: Bool = false

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
        guard let icon = baseIcon else { return }

        let bounds = self.bounds
        let t = Double(phase) * (.pi / 3.0)
        let bobY: CGFloat = active ? CGFloat(sin(t) * 5.0) : 0
        let angleDeg: CGFloat = active ? CGFloat(sin(t * 0.5) * 5.5) : 0
        let scale: CGFloat = active ? CGFloat(1.0 + sin(t) * 0.03) : 1.0

        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX, yBy: bounds.midY + bobY)
        transform.rotate(byDegrees: angleDeg)
        transform.scale(by: scale)
        transform.translateX(by: -bounds.midX, yBy: -bounds.midY)
        transform.concat()

        let inset: CGFloat = active ? 8 : 2
        let drawRect = bounds.insetBy(dx: inset, dy: inset)
        icon.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        if active {
            let dotSize: CGFloat = max(20, bounds.width * 0.22)
            let dotRect = NSRect(x: bounds.width - dotSize - 10, y: 10, width: dotSize, height: dotSize)
            let halo = NSBezierPath(ovalIn: dotRect.insetBy(dx: -3, dy: -3))
            NSColor.white.withAlphaComponent(0.92).setFill()
            halo.fill()
            let dot = NSBezierPath(ovalIn: dotRect)
            let pulseAlpha: CGFloat = 0.72 + CGFloat((sin(t) + 1.0) * 0.14)
            NSColor.systemGreen.withAlphaComponent(pulseAlpha).setFill()
            dot.fill()
        }
    }
}

@MainActor
final class DockIconAnimator {
    static let shared = DockIconAnimator()

    private var timer: Timer?
    private var liveView: DockTileLiveView?
    private var isBusy: Bool = false

    func setBusy(_ busy: Bool) {
        let wasBusy = isBusy
        isBusy = busy
        if busy {
            startAnimating()
        } else {
            stopAnimating()
            if wasBusy && !NSApp.isActive {
                NSApp.requestUserAttention(.informationalRequest)
            }
        }
    }

    private func startAnimating() {
        if liveView == nil {
            let view = DockTileLiveView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
            view.baseIcon = NSApp.applicationIconImage
            liveView = view
        }
        guard let view = liveView else { return }
        view.active = true
        NSApp.dockTile.contentView = view
        NSApp.dockTile.display()

        guard timer == nil else { return }
        // 0.22초마다 다시 그리면 비서가 길게 일할 때 계속 CPU를 쓴다. 0.5초면 움직임은 보이고 그리기는 절반 아래다.
        let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let view = self.liveView, self.isBusy else { return }
                view.phase = (view.phase + 1) % 24
                view.needsDisplay = true
                NSApp.dockTile.display()
            }
        }
        tick.tolerance = 0.15
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    private func stopAnimating() {
        timer?.invalidate()
        timer = nil
        if let view = liveView {
            view.active = false
            view.phase = 0
            view.needsDisplay = true
        }
        NSApp.dockTile.contentView = nil
        NSApp.dockTile.display()
    }
}
