import AppKit

/// Small on-screen volume overlay shown when the volume keys are used.
final class VolumeHUD {
    private let panel: NSPanel
    private let icon = NSImageView()
    private let bar = SegmentBar()
    private let caption = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?

    init() {
        let size = NSSize(width: 300, height: 74)
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        blur.material = .hudWindow
        blur.state = .active
        blur.blendingMode = .behindWindow
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true
        panel.contentView = blur

        icon.frame = NSRect(x: 16, y: 21, width: 32, height: 32)
        icon.symbolConfiguration = .init(pointSize: 22, weight: .medium)
        icon.contentTintColor = .labelColor
        bar.frame = NSRect(x: 60, y: 22, width: 224, height: 12)
        caption.frame = NSRect(x: 60, y: 40, width: 224, height: 18)
        caption.font = .systemFont(ofSize: 12, weight: .medium)
        caption.textColor = .secondaryLabelColor
        [icon, bar, caption].forEach(blur.addSubview)
    }

    func show(level: Double, muted: Bool) {
        icon.image = NSImage(systemSymbolName: Self.symbol(level: level, muted: muted), accessibilityDescription: "Volume")
        bar.level = muted ? 0 : level
        caption.stringValue = "Scarlett Solo · " + VolumeCurve.describe(level: level, muted: muted)

        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.minY + 120))
        }
        hideWork?.cancel()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                self?.panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                if self?.panel.alphaValue == 0 { self?.panel.orderOut(nil) }
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    static func symbol(level: Double, muted: Bool) -> String {
        if muted || level <= 0 { return "speaker.slash.fill" }
        if level < 0.34 { return "speaker.wave.1.fill" }
        if level < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

/// 16 segments, like the macOS volume steps; partial fill for fine steps.
final class SegmentBar: NSView {
    var level: Double = 0 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let n = VolumeCurve.steps
        let gap: CGFloat = 2
        let w = (bounds.width - gap * CGFloat(n - 1)) / CGFloat(n)
        let filled = VolumeCurve.clamp(level) * Double(n)
        for i in 0..<n {
            let r = NSRect(x: CGFloat(i) * (w + gap), y: 0, width: w, height: bounds.height)
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2).fill()
            let frac = min(max(filled - Double(i), 0), 1)
            if frac > 0 {
                NSColor.labelColor.setFill()
                NSBezierPath(roundedRect: NSRect(x: r.minX, y: r.minY, width: w * frac, height: r.height),
                             xRadius: 2, yRadius: 2).fill()
            }
        }
    }
}
