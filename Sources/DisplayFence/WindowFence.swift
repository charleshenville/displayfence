import AppKit
import ApplicationServices

/// Keeps app windows out of a forbidden rect using the Accessibility API.
///
/// - Virtual display mode: forbidden = the whole physical panel (now hidden behind the
///   shield), allowed = the virtual display. Windows that land on the panel are moved
///   onto the virtual display.
/// - Fence mode: forbidden = the dead strip, allowed = the rest of the panel. Native
///   fullscreen is swapped for a "fake fullscreen" that fills the healthy area.
final class WindowFence {
    struct Config {
        /// Global CG coordinates.
        var allowed: CGRect
        var forbidden: CGRect
        /// true: any overlap with `forbidden` is fixed. false: only windows centred in it.
        var strict: Bool
        var replaceFullscreen: Bool
    }

    private(set) var config: Config?
    private var observers: [pid_t: AXObserver] = [:]
    private var workspaceTokens: [NSObjectProtocol] = []
    private var sweepTimer: Timer?
    private var deferred: [AXUIElement] = []
    private var deferTimer: Timer?

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func start(_ config: Config) {
        self.config = config
        if observers.isEmpty {
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
            NSWorkspace.shared.runningApplications.forEach(attach)
            let nc = NSWorkspace.shared.notificationCenter
            workspaceTokens.append(nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.attach(app) }
            })
            workspaceTokens.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
                guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.detach(app.processIdentifier)
            })
            // Safety net for apps that don't post AX notifications reliably.
            sweepTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                guard let self, let front = NSWorkspace.shared.frontmostApplication else { return }
                self.sweep(pid: front.processIdentifier)
            }
        }
        sweepAll()
    }

    func update(_ config: Config) {
        self.config = config
        sweepAll()
    }

    func stop() {
        config = nil
        sweepTimer?.invalidate(); sweepTimer = nil
        deferTimer?.invalidate(); deferTimer = nil
        deferred.removeAll()
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceTokens.removeAll()
        for pid in Array(observers.keys) { detach(pid) }
    }

    func sweepAll() {
        for pid in observers.keys { sweep(pid: pid) }
    }

    // MARK: Observation

    private func attach(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != getpid(), observers[pid] == nil, app.activationPolicy != .prohibited else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, axCallback, &observer) == .success, let observer else { return }
        let element = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
                  kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification] {
            AXObserverAddNotification(observer, element, n as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
        if config != nil { sweep(pid: pid) }
    }

    private func detach(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    fileprivate func handle(_ element: AXUIElement) {
        enforce(element)
    }

    private func sweep(pid: pid_t) {
        guard config != nil, let observer = observers[pid] else { return }
        let app = AXUIElementCreateApplication(pid)
        guard let windows: [AXUIElement] = attribute(app, kAXWindowsAttribute) else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for w in windows {
            // Per-window registration; some apps only deliver moves/resizes this way.
            AXObserverAddNotification(observer, w, kAXWindowMovedNotification as CFString, refcon)
            AXObserverAddNotification(observer, w, kAXWindowResizedNotification as CFString, refcon)
            enforce(w)
        }
    }

    // MARK: Enforcement

    private func enforce(_ window: AXUIElement) {
        guard let c = config else { return }
        guard (attribute(window, kAXRoleAttribute) as String?) == kAXWindowRole else { return }
        let subrole: String? = attribute(window, kAXSubroleAttribute)
        let movable = [kAXStandardWindowSubrole, kAXDialogSubrole, kAXFloatingWindowSubrole, kAXSystemDialogSubrole]
        guard let subrole, movable.contains(subrole) else { return }
        if (attribute(window, kAXMinimizedAttribute) as Bool?) == true { return }

        // Don't fight the user mid-drag; re-check once the mouse is released.
        if NSEvent.pressedMouseButtons != 0 {
            deferUntilMouseUp(window)
            return
        }
        guard let frame = frame(of: window) else { return }

        if c.replaceFullscreen, (attribute(window, "AXFullScreen") as Bool?) == true,
           frame.intersects(c.forbidden) {
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
            // Wait for the exit animation, then fill the healthy area instead.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self, let c = self.config else { return }
                self.setFrame(window, c.allowed)
            }
            return
        }

        let overlap = frame.intersection(c.forbidden)
        let violates = c.strict
            ? (!overlap.isNull && overlap.width >= 1 && overlap.height >= 1)
            : c.forbidden.contains(CGPoint(x: frame.midX, y: frame.midY))
        guard violates else { return }

        let a = c.allowed
        let w = min(frame.width, a.width)
        let h = min(frame.height, a.height)
        let x = min(max(frame.minX, a.minX), a.maxX - w)
        let y = min(max(frame.minY, a.minY), a.maxY - h)
        setFrame(window, CGRect(x: x, y: y, width: w, height: h))
    }

    private func deferUntilMouseUp(_ window: AXUIElement) {
        if !deferred.contains(where: { CFEqual($0, window) }) { deferred.append(window) }
        guard deferTimer == nil else { return }
        deferTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] t in
            guard let self, NSEvent.pressedMouseButtons == 0 else { return }
            t.invalidate()
            self.deferTimer = nil
            let pending = self.deferred
            self.deferred.removeAll()
            pending.forEach(self.enforce)
        }
        RunLoop.main.add(deferTimer!, forMode: .common)
    }

    // MARK: AX helpers

    private func attribute<T>(_ el: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        var pos = CGPoint.zero, size = CGSize.zero
        guard let p: AXValue = attribute(window, kAXPositionAttribute),
              let s: AXValue = attribute(window, kAXSizeAttribute),
              AXValueGetValue(p, .cgPoint, &pos), AXValueGetValue(s, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    private func setFrame(_ window: AXUIElement, _ rect: CGRect) {
        var size = rect.size, origin = rect.origin
        guard let s = AXValueCreate(.cgSize, &size), let p = AXValueCreate(.cgPoint, &origin) else { return }
        // Size, move, size again: apps clamp size against the screen they are currently on.
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)
    }
}

private let axCallback: AXObserverCallback = { _, element, _, refcon in
    guard let refcon else { return }
    Unmanaged<WindowFence>.fromOpaque(refcon).takeUnretainedValue().handle(element)
}
