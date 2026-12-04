import AppKit
import Carbon
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let coordinator = Coordinator()
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var sliderView: SliderMenuView?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.lefthalf.inset.filled",
                                           accessibilityDescription: "DisplayFence")
        menu.delegate = self
        statusItem.menu = menu
        coordinator.onChange = { [weak self] in self?.refreshIcon() }

        let mods = HotKeys.controlOptionCommand
        HotKeys.register(keyCode: kVK_RightArrow, modifiers: mods) { [weak self] in self?.coordinator.nudge(+1) }
        HotKeys.register(keyCode: kVK_LeftArrow, modifiers: mods) { [weak self] in self?.coordinator.nudge(-1) }
        HotKeys.register(keyCode: kVK_ANSI_0, modifiers: mods) { [weak self] in
            Task { await self?.coordinator.toggle() }
        }
        HotKeys.register(keyCode: kVK_ANSI_M, modifiers: mods) { [weak self] in self?.showMenuAtCursor() }

        let firstRun = UserDefaults.standard.object(forKey: "mode") == nil
        if settings.mode != .off {
            Task { await coordinator.setMode(settings.mode) }
        }
        refreshIcon()
        if firstRun {
            settings.mode = .off
            DispatchQueue.main.async { self.welcome() }
        }
    }

    /// Double-clicking the app again opens the menu at the cursor
    /// (the menu bar icon can end up hidden behind the notch or in the dead zone).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMenuAtCursor()
        return false
    }

    private func showMenuAtCursor() {
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private func welcome() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "DisplayFence is running"
        alert.informativeText = """
        1. Drag the dead-zone slider until the black strip covers the broken part of the screen.
        2. Choose Virtual display (or Window fence) and grant the permissions macOS asks for.

        The menu bar icon can be hidden behind the notch, so these shortcuts work anywhere:
          ⌃⌥⌘M  open this menu at the cursor
          ⌃⌥⌘0  turn on / off
          ⌃⌥⌘→  grow the dead zone   ⌃⌥⌘←  shrink it

        Opening DisplayFence again from Finder or Spotlight also shows the menu.
        """
        alert.addButton(withTitle: "Open Menu")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { showMenuAtCursor() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.shutdown()
    }

    private func refreshIcon() {
        statusItem.button?.appearsDisabled = coordinator.active == .off
        sliderView?.update(fraction: settings.deadFraction, panel: Panel.current())
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: "DisplayFence — \(coordinator.statusText)", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        for mode in [Mode.virtualDisplay, .fence, .off] {
            let item = NSMenuItem(title: mode.title, action: #selector(pickMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = coordinator.active == mode ? .on : .off
            item.isEnabled = !coordinator.busy
            menu.addItem(item)
        }
        let hint = NSMenuItem(title: "On/off ⌃⌥⌘0 · this menu ⌃⌥⌘M", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(.separator())

        let header = NSMenuItem(title: "Dead zone (from left edge)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let sliderItem = NSMenuItem()
        let view = SliderMenuView()
        view.update(fraction: settings.deadFraction, panel: Panel.current())
        view.onChange = { [weak self] fraction, done in
            self?.coordinator.setDeadFraction(fraction, timing: done ? .now : .preview)
        }
        sliderItem.view = view
        sliderView = view
        menu.addItem(sliderItem)

        let grow = NSMenuItem(title: "Grow dead zone  (⌃⌥⌘→)", action: #selector(grow), keyEquivalent: "")
        grow.target = self
        menu.addItem(grow)
        let shrink = NSMenuItem(title: "Shrink dead zone  (⌃⌥⌘←)", action: #selector(shrink), keyEquivalent: "")
        shrink.target = self
        menu.addItem(shrink)
        menu.addItem(.separator())

        let cursor = NSMenuItem(title: "Keep cursor out of dead zone (fence mode)",
                                action: #selector(toggleCursor), keyEquivalent: "")
        cursor.target = self
        cursor.state = settings.confineCursorInFence ? .on : .off
        menu.addItem(cursor)

        let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())

        if !WindowFence.isTrusted {
            let item = NSMenuItem(title: "Grant Accessibility permission…", action: #selector(openAccessibility), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !CGPreflightScreenCaptureAccess() {
            let item = NSMenuItem(title: "Grant Screen Recording permission…", action: #selector(openScreenRecording), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        let relaunch = NSMenuItem(title: "Relaunch DisplayFence", action: #selector(relaunch), keyEquivalent: "")
        relaunch.target = self
        menu.addItem(relaunch)
        menu.addItem(NSMenuItem(title: "Quit DisplayFence", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func pickMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = Mode(rawValue: raw) else { return }
        Task { await coordinator.setMode(mode) }
    }

    @objc private func grow() { coordinator.nudge(+1) }
    @objc private func shrink() { coordinator.nudge(-1) }

    @objc private func toggleCursor() {
        settings.confineCursorInFence.toggle()
        coordinator.cursorSettingChanged()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showAlert("Couldn't change launch at login", error.localizedDescription)
        }
    }

    @objc private func openAccessibility() {
        WindowFence.requestTrust()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openScreenRecording() {
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }
}

/// Slider embedded in the status menu. Drag previews the edge; releasing applies it.
final class SliderMenuView: NSView {
    private let slider = NSSlider(value: 30, minValue: 0, maxValue: Settings.maxDeadFraction * 100,
                                  target: nil, action: nil)
    private let label = NSTextField(labelWithString: "")
    private var panel: Panel?
    var onChange: ((Double, Bool) -> Void)?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 30))
        slider.target = self
        slider.action = #selector(changed(_:))
        slider.isContinuous = true
        slider.frame = NSRect(x: 18, y: 5, width: 170, height: 20)
        label.frame = NSRect(x: 194, y: 7, width: 80, height: 16)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.textColor = .secondaryLabelColor
        addSubview(slider)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(fraction: Double, panel: Panel?) {
        self.panel = panel
        slider.doubleValue = fraction * 100
        setLabel(fraction)
    }

    private func setLabel(_ fraction: Double) {
        let pct = Int((fraction * 100).rounded())
        if let p = panel {
            label.stringValue = "\(pct)% · \(Int(p.deadWidth(fraction)))pt"
        } else {
            label.stringValue = "\(pct)%"
        }
    }

    @objc private func changed(_ sender: NSSlider) {
        let fraction = Settings.clamp(sender.doubleValue / 100)
        setLabel(fraction)
        let done = NSApp.currentEvent?.type == .leftMouseUp
        onChange?(fraction, done)
    }
}
