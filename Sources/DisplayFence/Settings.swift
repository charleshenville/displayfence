import Foundation

enum Mode: String, CaseIterable {
    /// macOS sees a smaller virtual screen, mirrored onto the healthy part of the panel.
    case virtualDisplay
    /// Windows are pushed out of the dead strip with the Accessibility API.
    case fence
    case off

    var title: String {
        switch self {
        case .virtualDisplay: return "Virtual display"
        case .fence: return "Window fence"
        case .off: return "Off"
        }
    }
}

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    static let maxDeadFraction = 0.85
    static let step = 0.01

    /// Mode to restore on launch.
    var mode: Mode {
        get { Mode(rawValue: d.string(forKey: "mode") ?? "") ?? .off }
        set { d.set(newValue.rawValue, forKey: "mode") }
    }

    /// Last non-off mode, used by the on/off hotkey.
    var lastActiveMode: Mode {
        get { Mode(rawValue: d.string(forKey: "lastActiveMode") ?? "") ?? .virtualDisplay }
        set { if newValue != .off { d.set(newValue.rawValue, forKey: "lastActiveMode") } }
    }

    /// Fraction of the built-in panel's width (from the left edge) that is broken.
    var deadFraction: Double {
        get { d.object(forKey: "deadFraction") as? Double ?? 0.30 }
        set { d.set(Settings.clamp(newValue), forKey: "deadFraction") }
    }

    /// Fence mode only: keep the mouse cursor out of the dead strip.
    var confineCursorInFence: Bool {
        get { d.object(forKey: "confineCursorInFence") as? Bool ?? true }
        set { d.set(newValue, forKey: "confineCursorInFence") }
    }

    static func clamp(_ f: Double) -> Double {
        let snapped = (f / step).rounded() * step
        return min(max(snapped, 0), maxDeadFraction)
    }
}
