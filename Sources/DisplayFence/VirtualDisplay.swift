import CoreGraphics
#if canImport(CGVirtualDisplayPrivate)
import CGVirtualDisplayPrivate  // SwiftPM build; build-app.sh uses a bridging header instead
#endif
import Foundation

/// Owns the private CGVirtualDisplay. The display exists only while this process
/// holds it, so if DisplayFence quits or crashes the virtual screen disappears
/// and macOS falls back to the real panel on its own.
final class VirtualDisplay {
    private var display: CGVirtualDisplay?
    var onTerminated: (() -> Void)?

    var displayID: CGDirectDisplayID? { display?.displayID }

    func create(maxPixels: CGSize, sizeMM: CGSize) -> Bool {
        destroy()
        let d = CGVirtualDisplayDescriptor()
        d.queue = DispatchQueue.main
        d.name = "DisplayFence"
        d.maxPixelsWide = UInt32(maxPixels.width)
        d.maxPixelsHigh = UInt32(maxPixels.height)
        d.sizeInMillimeters = sizeMM
        // Fixed identity so macOS treats it as the same display every launch.
        d.vendorID = 0xD15F
        d.productID = 0x0001
        d.serialNum = 0x0001
        // Display P3 primaries, matching the MacBook panel, so wide-gamut colour survives.
        if d.responds(to: NSSelectorFromString("setRedPrimary:")) {
            d.redPrimary = CGPoint(x: 0.6800, y: 0.3200)
            d.greenPrimary = CGPoint(x: 0.2650, y: 0.6900)
            d.bluePrimary = CGPoint(x: 0.1500, y: 0.0600)
            d.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
        }
        d.terminationHandler = { [weak self] _, _ in
            DispatchQueue.main.async { self?.onTerminated?() }
        }
        guard let v = CGVirtualDisplay(descriptor: d) else { return false }
        display = v
        return true
    }

    /// Sets the single mode (in points, HiDPI so pixels = 2x). Can be called again to
    /// resize in place, which keeps windows on the display instead of reshuffling them.
    func setMode(width: Int, height: Int, refreshRate: Double) -> Bool {
        guard let display else { return false }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = 1
        s.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: refreshRate)]
        return display.apply(s)
    }

    func destroy() {
        display = nil
    }
}
