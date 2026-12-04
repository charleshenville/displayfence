import AppKit
import ScreenCaptureKit

/// Turns modes on and off and keeps everything in sync with the dead-zone setting.
@MainActor
final class Coordinator {
    enum ApplyTiming { case preview, debounced, now }

    private(set) var active: Mode = .off
    private(set) var busy = false
    /// Mode is configured but paused because the built-in panel is off (lid closed).
    private(set) var suspended = false
    var onChange: (() -> Void)?

    private let settings = Settings.shared
    private let shield = ShieldWindow()
    private let mirror: Mirror
    private let fence = WindowFence()
    private let cursor = CursorFence()
    private let virtual = VirtualDisplay()
    private var panel: Panel?
    private var appliedFraction: Double?
    private var resizeTask: Task<Void, Never>?
    private var screenChangeTask: Task<Void, Never>?
    private var restartAttempts = 0

    init() {
        mirror = Mirror(layer: shield.streamLayer)
        mirror.onStopped = { [weak self] error in
            Task { @MainActor in await self?.streamStopped(error) }
        }
        virtual.onTerminated = { [weak self] in
            Task { @MainActor in await self?.virtualTerminated() }
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.screensChanged() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.didWake() }
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.shield.orderOut(nil) }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.didUnlock() }
        }
    }

    var statusText: String {
        if suspended { return "Paused (built-in display off)" }
        switch active {
        case .off: return "Off"
        case .fence: return "Window fence active"
        case .virtualDisplay:
            guard let id = virtual.displayID else { return "Virtual display" }
            let b = CGDisplayBounds(id)
            let hz = panel.map { Int($0.refreshRate.rounded()) } ?? 60
            return "Virtual display \(Int(b.width))×\(Int(b.height)) @ \(hz) Hz"
        }
    }

    // MARK: Mode switching

    func setMode(_ mode: Mode, persist: Bool = true) async {
        guard !busy else { return }
        busy = true
        defer { busy = false; onChange?() }
        if persist {
            settings.mode = mode
            settings.lastActiveMode = mode
        }
        suspended = false
        await deactivate()
        do {
            switch mode {
            case .off: break
            case .fence: try await startFence()
            case .virtualDisplay: try await startVirtual()
            }
            active = mode
            log("mode \(mode.rawValue) on: \(statusText)")
        } catch {
            log("mode \(mode.rawValue) failed: \(error.localizedDescription)")
            await deactivate()
            if persist { settings.mode = .off }
            showAlert("Couldn't turn on \(mode.title.lowercased())", error.localizedDescription)
        }
    }

    func toggle() async {
        if active == .off && !suspended {
            await setMode(settings.lastActiveMode)
        } else {
            await setMode(.off)
        }
    }

    // MARK: Dead zone

    func setDeadFraction(_ fraction: Double, timing: ApplyTiming) {
        settings.deadFraction = fraction
        let f = settings.deadFraction
        onChange?()
        switch active {
        case .off:
            previewWhileOff(f)
        case .fence:
            if let p = panel { applyFence(p, f) }
        case .virtualDisplay:
            if let p = panel { shield.showPreview(atX: p.deadWidth(f)) }
            resizeTask?.cancel()
            guard timing != .preview else { return }
            resizeTask = Task { @MainActor in
                if timing == .debounced { try? await Task.sleep(nanoseconds: 600_000_000) }
                guard !Task.isCancelled else { return }
                await self.resizeVirtual()
            }
        }
    }

    private var previewHideTask: Task<Void, Never>?

    /// When off, briefly black out the would-be dead strip so the edge can be lined up.
    private func previewWhileOff(_ f: Double) {
        guard !suspended, let p = Panel.current() else { return }
        let b = CGDisplayBounds(p.id)
        shield.setStreamFrame(nil, scale: p.scale)
        shield.place(overCG: CGRect(x: b.minX, y: b.minY, width: max(p.deadWidth(f), 1), height: b.height))
        previewHideTask?.cancel()
        previewHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, self.active == .off else { return }
            self.shield.orderOut(nil)
        }
    }

    func nudge(_ steps: Int) {
        setDeadFraction(settings.deadFraction + Double(steps) * Settings.step, timing: .debounced)
    }

    func cursorSettingChanged() {
        if active == .fence, let p = panel { applyFence(p, settings.deadFraction) }
    }

    // MARK: Permissions

    private func requirePermissions(screenCapture: Bool) throws {
        var missing: [String] = []
        if !WindowFence.isTrusted {
            WindowFence.requestTrust()
            missing.append("Accessibility")
        }
        if screenCapture && !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            missing.append("Screen Recording")
        }
        guard missing.isEmpty else {
            throw DFError("""
            DisplayFence needs the \(missing.joined(separator: " and ")) permission.

            Turn DisplayFence on in System Settings → Privacy & Security → \(missing.joined(separator: " / ")), \
            then choose the mode again. After granting Screen Recording, use “Relaunch DisplayFence” in the menu.
            """)
        }
    }

    // MARK: Virtual display mode

    private func startVirtual() async throws {
        try requirePermissions(screenCapture: true)
        guard let p = Panel.current() else { throw DFError("No built-in display found. Is the lid open?") }
        panel = p
        restartAttempts = 0
        let f = settings.deadFraction
        let hs = p.healthySize(f)

        let sizeMM = CGSize(width: p.sizeMM.width * hs.width / p.size.width,
                            height: p.sizeMM.height * hs.height / p.size.height)
        guard virtual.create(maxPixels: CGSize(width: p.size.width * 2, height: p.size.height * 2), sizeMM: sizeMM),
              virtual.setMode(width: Int(hs.width), height: Int(hs.height), refreshRate: p.refreshRate),
              let vid = virtual.displayID
        else { throw DFError("macOS refused to create the virtual display.") }

        guard await waitUntil(4, { activeDisplays().contains(vid) && CGDisplayBounds(vid).width == hs.width }) else {
            throw DFError("The virtual display never came online.")
        }
        try arrange(virtualID: vid, panel: p)
        guard await waitUntil(3, { CGMainDisplayID() == vid }) else {
            throw DFError("Couldn't make the virtual display the main display.")
        }
        _ = await waitUntil(2) { self.screen(for: vid)?.frame.width == hs.width }

        layoutShieldForVirtual(p, f)
        try await mirror.start(displayID: vid, pixelSize: CGSize(width: hs.width * 2, height: hs.height * 2),
                               fps: p.refreshRate)
        guard await waitUntil(4, { self.mirror.framesReceived > 0 }) else {
            throw DFError("No frames arrived from the virtual display. Check the Screen Recording permission.")
        }
        configureVirtualFences(vid, p)
        appliedFraction = f
    }

    private func resizeVirtual() async {
        guard active == .virtualDisplay, !busy, let p = panel, let vid = virtual.displayID else { return }
        let f = settings.deadFraction
        guard f != appliedFraction else { shield.showPreview(atX: nil); return }
        busy = true
        let hs = p.healthySize(f)
        if virtual.setMode(width: Int(hs.width), height: Int(hs.height), refreshRate: p.refreshRate) {
            _ = await waitUntil(2) { CGDisplayBounds(vid).width == hs.width }
            try? arrange(virtualID: vid, panel: p)
            _ = await waitUntil(1) { self.screen(for: vid)?.frame.width == hs.width }
            layoutShieldForVirtual(p, f)
            do {
                try await mirror.start(displayID: vid, pixelSize: CGSize(width: hs.width * 2, height: hs.height * 2),
                                       fps: p.refreshRate)
            } catch {
                busy = false
                await failVirtual("The mirror stopped while resizing: \(error.localizedDescription)")
                return
            }
            configureVirtualFences(vid, p)
            appliedFraction = f
        }
        shield.showPreview(atX: nil)
        busy = false
        onChange?()
        // The setting moved again while we were busy.
        if settings.deadFraction != appliedFraction { await resizeVirtual() }
    }

    /// Virtual display becomes main at (0,0); the panel sits directly to its left.
    /// `.forAppOnly` means macOS restores the old arrangement if DisplayFence exits.
    private func arrange(virtualID: CGDirectDisplayID, panel p: Panel) throws {
        for option in [CGConfigureOption.forAppOnly, .forSession] {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let config else { continue }
            CGConfigureDisplayOrigin(config, virtualID, 0, 0)
            CGConfigureDisplayOrigin(config, p.id, -Int32(p.size.width), 0)
            if CGCompleteDisplayConfiguration(config, option) == .success { return }
        }
        throw DFError("Couldn't rearrange the displays.")
    }

    private func layoutShieldForVirtual(_ p: Panel, _ f: Double) {
        let dead = p.deadWidth(f)
        let hs = p.healthySize(f)
        shield.place(overCG: CGDisplayBounds(p.id))
        // Window-local, origin bottom-left: the stream hugs the right edge, below the notch band.
        shield.setStreamFrame(CGRect(x: dead, y: 0, width: hs.width, height: hs.height), scale: p.scale)
    }

    private func configureVirtualFences(_ vid: CGDirectDisplayID, _ p: Panel) {
        let physical = CGDisplayBounds(p.id)
        let virtualBounds = CGDisplayBounds(vid)
        let allowed = screen(for: vid).map { cgRect(fromNS: $0.visibleFrame) } ?? virtualBounds
        let config = WindowFence.Config(allowed: allowed, forbidden: physical, strict: false, replaceFullscreen: false)
        if fence.config == nil { fence.start(config) } else { fence.update(config) }
        cursor.configure(forbidden: physical, target: virtualBounds)
        cursor.start()
    }

    private func streamStopped(_ error: Error) async {
        guard active == .virtualDisplay, !busy, let p = panel, let vid = virtual.displayID else { return }
        restartAttempts += 1
        if restartAttempts <= 3 {
            try? await Task.sleep(nanoseconds: 400_000_000 * UInt64(restartAttempts))
            let hs = p.healthySize(appliedFraction ?? settings.deadFraction)
            if (try? await mirror.start(displayID: vid, pixelSize: CGSize(width: hs.width * 2, height: hs.height * 2),
                                        fps: p.refreshRate)) != nil {
                return
            }
        }
        await failVirtual("Screen capture stopped: \(error.localizedDescription)")
    }

    private func virtualTerminated() async {
        guard active == .virtualDisplay else { return }
        await failVirtual("macOS removed the virtual display.")
    }

    private func failVirtual(_ message: String) async {
        await deactivate()
        onChange?()
        showAlert("Virtual display turned off", message + "\n\nYour screen is back to normal. Pick the mode again from the menu bar to retry.")
    }

    private func didWake() async {
        guard active == .virtualDisplay, let p = panel, let vid = virtual.displayID else { return }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard !busy else { return }
        restartAttempts = 0
        layoutShieldForVirtual(p, appliedFraction ?? settings.deadFraction)
        let hs = p.healthySize(appliedFraction ?? settings.deadFraction)
        try? await mirror.start(displayID: vid, pixelSize: CGSize(width: hs.width * 2, height: hs.height * 2),
                                fps: p.refreshRate)
    }

    private func didUnlock() async {
        switch active {
        case .off: break
        case .fence: if let p = panel { applyFence(p, settings.deadFraction) }
        case .virtualDisplay: await didWake()
        }
    }

    // MARK: Fence mode

    private func startFence() async throws {
        try requirePermissions(screenCapture: false)
        guard let p = Panel.current() else { throw DFError("No built-in display found. Is the lid open?") }
        panel = p
        applyFence(p, settings.deadFraction)
    }

    private func applyFence(_ p: Panel, _ f: Double) {
        let b = CGDisplayBounds(p.id)
        let dead = p.deadWidth(f)
        let deadRect = CGRect(x: b.minX, y: b.minY, width: dead, height: b.height)
        let healthy = CGRect(x: b.minX + dead, y: b.minY, width: b.width - dead, height: b.height)
        // Visible frame excludes the menu bar and Dock.
        let visible = screen(for: p.id).map { cgRect(fromNS: $0.visibleFrame) } ?? b
        let allowed = visible.intersection(healthy)

        if dead > 0 {
            shield.setStreamFrame(nil, scale: p.scale)
            shield.place(overCG: deadRect)
        } else {
            shield.orderOut(nil)
        }
        let config = WindowFence.Config(allowed: allowed, forbidden: deadRect, strict: true, replaceFullscreen: true)
        if fence.config == nil { fence.start(config) } else { fence.update(config) }

        if settings.confineCursorInFence {
            cursor.configure(forbidden: deadRect, target: healthy)
            cursor.start()
        } else {
            cursor.stop()
        }
    }

    // MARK: Shared

    private func deactivate() async {
        previewHideTask?.cancel()
        resizeTask?.cancel()
        resizeTask = nil
        cursor.stop()
        fence.stop()
        await mirror.stop()
        shield.showPreview(atX: nil)
        shield.setStreamFrame(nil, scale: 2)
        shield.orderOut(nil)
        if virtual.displayID != nil {
            virtual.destroy()
            _ = await waitUntil(3) { Panel.builtInID().map { CGMainDisplayID() == $0 } ?? true }
        }
        active = .off
        panel = nil
        appliedFraction = nil
    }

    private func screensChanged() {
        screenChangeTask?.cancel()
        screenChangeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, !self.busy else { return }
            let builtInPresent = Panel.builtInID() != nil
            if self.active != .off && !builtInPresent {
                self.busy = true
                await self.deactivate()
                self.suspended = true
                self.busy = false
                self.onChange?()
            } else if self.suspended && builtInPresent {
                await self.setMode(self.settings.mode, persist: false)
            } else if self.active == .fence, let p = Panel.current() {
                self.panel = p
                self.applyFence(p, self.settings.deadFraction)
            } else if self.active == .virtualDisplay, let p = self.panel, self.shield.isVisible {
                self.layoutShieldForVirtual(p, self.appliedFraction ?? self.settings.deadFraction)
            }
        }
    }

    private func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == id }
    }

    /// Called on quit. The virtual display would vanish with the process anyway.
    func shutdown() {
        virtual.destroy()
    }
}

@MainActor
func showAlert(_ title: String, _ message: String) {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.runModal()
}
