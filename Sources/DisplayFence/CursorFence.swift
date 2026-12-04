import AppKit

/// Keeps the mouse cursor out of a forbidden rect (global CG coordinates).
/// When the cursor enters it, it is warped to the nearest point inside `target`.
/// Other displays (e.g. an external monitor) are unaffected.
final class CursorFence {
    private var forbidden: CGRect = .null
    private var target: CGRect = .null
    private var monitors: [Any] = []

    func configure(forbidden: CGRect, target: CGRect) {
        self.forbidden = forbidden
        self.target = target
        enforce()
    }

    func start() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in self?.enforce() }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.enforce(); return e }) {
            monitors.append(m)
        }
        enforce()
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    func enforce() {
        guard !monitors.isEmpty, !forbidden.isNull, !target.isNull, !target.isEmpty,
              let p = CGEvent(source: nil)?.location, forbidden.contains(p) else { return }
        let q = CGPoint(x: min(max(p.x, target.minX), target.maxX - 1),
                        y: min(max(p.y, target.minY), target.maxY - 1))
        CGWarpMouseCursorPosition(q)
        // Re-link mouse and cursor right away; otherwise the warp freezes input briefly.
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
