import AppKit
import QuartzCore

/// A black, click-through window above everything (including the menu bar).
///  - Virtual display mode: covers the whole physical panel and hosts the mirrored image
///    in the healthy area.
///  - Fence mode: covers only the dead strip.
final class ShieldWindow: NSWindow {
    let streamLayer = CALayer()
    private let previewLayer = CALayer()

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        contentView = view

        let noAnim: [String: CAAction] = [
            "contents": NSNull(), "bounds": NSNull(), "position": NSNull(),
            "frame": NSNull(), "hidden": NSNull(),
        ]
        streamLayer.actions = noAnim
        streamLayer.isOpaque = true
        streamLayer.backgroundColor = NSColor.black.cgColor
        streamLayer.contentsGravity = .resize
        streamLayer.magnificationFilter = .nearest
        streamLayer.minificationFilter = .nearest
        view.layer?.addSublayer(streamLayer)

        previewLayer.actions = noAnim
        previewLayer.backgroundColor = NSColor.systemRed.cgColor
        previewLayer.isHidden = true
        view.layer?.addSublayer(previewLayer)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Places the window over a rect given in global CoreGraphics coordinates.
    func place(overCG rect: CGRect) {
        setFrame(nsRect(fromCG: rect), display: true)
        orderFrontRegardless()
    }

    /// Stream area in window-local points (origin bottom-left). nil hides the stream.
    func setStreamFrame(_ rect: CGRect?, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let rect {
            streamLayer.frame = rect
            streamLayer.contentsScale = scale
            streamLayer.isHidden = false
        } else {
            streamLayer.isHidden = true
            streamLayer.contents = nil
        }
        CATransaction.commit()
    }

    /// Red guide line at a window-local x, while the dead-zone edge is being adjusted.
    func showPreview(atX x: CGFloat?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let x, let h = contentView?.bounds.height {
            previewLayer.frame = CGRect(x: x - 1, y: 0, width: 3, height: h)
            previewLayer.isHidden = false
        } else {
            previewLayer.isHidden = true
        }
        CATransaction.commit()
    }
}
