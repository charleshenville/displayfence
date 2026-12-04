import AppKit
import CoreGraphics

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Global display coordinates (CoreGraphics: origin top-left of the main display, y down)
/// to AppKit screen coordinates (origin bottom-left of the main display, y up).
func nsRect(fromCG r: CGRect) -> NSRect {
    let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
    return NSRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
}

func cgRect(fromNS r: NSRect) -> CGRect {
    let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
    return CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
}

func activeDisplays() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

/// The laptop's built-in panel, as configured right now.
struct Panel {
    let id: CGDirectDisplayID
    /// Size in points of the current display mode ("looks like" resolution).
    let size: CGSize
    /// Backing pixels per point (2 for Retina).
    let scale: CGFloat
    /// Height of the camera-notch band at the top (0 on panels without a notch).
    let topInset: CGFloat
    let refreshRate: Double
    let sizeMM: CGSize

    static func builtInID() -> CGDirectDisplayID? {
        activeDisplays().first { CGDisplayIsBuiltin($0) != 0 }
    }

    static func current() -> Panel? {
        guard let id = builtInID(), let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        let screen = NSScreen.screens.first { $0.displayID == id }
        let scale = mode.width > 0 ? CGFloat(mode.pixelWidth) / CGFloat(mode.width) : 2
        let refresh = mode.refreshRate > 1 ? mode.refreshRate : Double(screen?.maximumFramesPerSecond ?? 60)
        return Panel(
            id: id,
            size: CGSize(width: mode.width, height: mode.height),
            scale: scale,
            topInset: screen?.safeAreaInsets.top ?? 0,
            refreshRate: refresh,
            sizeMM: CGDisplayScreenSize(id)
        )
    }

    /// Width in points of the broken strip on the left.
    func deadWidth(_ fraction: Double) -> CGFloat {
        (size.width * CGFloat(fraction)).rounded()
    }

    /// Size in points of the usable area: right of the dead strip, below the notch band.
    func healthySize(_ fraction: Double) -> CGSize {
        CGSize(width: size.width - deadWidth(fraction), height: size.height - topInset)
    }
}

struct DFError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 25_000_000)
    }
    return condition()
}

func log(_ message: String) {
    FileHandle.standardError.write(("DisplayFence: " + message + "\n").data(using: .utf8)!)
}
