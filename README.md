# DisplayFence

A macOS menu-bar app for a laptop screen whose **left side is broken**. It keeps
everything (windows, fullscreen apps, the menu bar, the Dock) on the part of the
panel that still works, and lets you widen the dead zone as the damage spreads.

## Modes

### Virtual display (main mode)
DisplayFence creates a virtual display exactly the size of the healthy area and
makes it your main screen. macOS then lays everything out for that smaller screen,
including real fullscreen, Mission Control, the menu bar and notifications. The
virtual screen is mirrored, pixel for pixel, onto the right side of the panel
below the notch. Everything left of the edge stays black.

- **Latency:** capture runs at the panel's refresh rate (120 Hz on ProMotion) at
  exactly the size shown, so nothing is scaled. Each captured frame (an IOSurface)
  goes straight onto a Core Animation layer: no copy and no GPU pass. Measured on
  an M1 Pro, the time from a frame being composited to it reaching the layer
  averages **≈1.7 ms (p95 ≈3.5 ms)**. Add one panel refresh (≈8 ms at 120 Hz) for
  the final composite. Run with `DISPLAYFENCE_DEBUG=1` to print live numbers.
- The cursor can't leave the virtual screen. Windows that open on the hidden
  physical panel are moved onto the virtual screen automatically.

### Window fence (fallback)
Uses only public APIs (Accessibility):
- blacks out the dead strip;
- pushes windows out of it and shrinks them to fit;
- turns native fullscreen into "fake fullscreen" that fills the healthy area;
- optionally keeps the cursor out of the strip.

Its limit: the left end of the menu bar (the Apple menu and app menus) stays in
the dead zone.

## Install

Needs macOS 14 or later on Apple silicon, plus the Xcode Command Line Tools
(`xcode-select --install`).

```sh
git clone https://github.com/charleshenville/displayfence.git
cd displayfence
scripts/build-app.sh --install   # builds, copies to /Applications, launches
```

On first launch:
1. Drag the **dead zone** slider until the black strip covers the broken area.
2. Pick **Virtual display**. Grant **Accessibility** and **Screen Recording** in
   System Settings → Privacy & Security, then choose **Relaunch DisplayFence**
   and pick the mode again.
3. Optional: turn on **Launch at login**.

## Controls

| Shortcut | Action |
|---|---|
| ⌃⌥⌘M | Open the DisplayFence menu at the cursor (the menu-bar icon can hide behind the notch) |
| ⌃⌥⌘0 | Turn on / off |
| ⌃⌥⌘→ | Grow the dead zone by 1% |
| ⌃⌥⌘← | Shrink the dead zone by 1% |

Opening the app again from Finder or Spotlight also shows the menu. Dead-zone
changes apply live: the virtual display is resized in place, so your windows stay
where they are.

## Safety

The virtual display exists only while DisplayFence is running. If you quit it or
it crashes, macOS goes back to the normal full-width screen by itself. If the
mirror stops and can't restart, DisplayFence turns itself off rather than leave
you with a black screen.

## Known limitations

- **Private API.** Virtual display mode uses `CGVirtualDisplay`, the same private
  CoreGraphics class used by BetterDisplay and DeskPad. A future macOS release
  could break it; Window fence mode is the fallback.
- **Copy-protected video** (e.g. some streaming services) can show black in the
  mirror, because macOS won't let it be captured. Switch to Window fence mode
  for those.
- macOS shows its **screen-recording indicator** while the mirror runs, and can
  periodically ask you to re-confirm the Screen Recording permission.
- The **lock screen** is drawn by macOS above all apps, so it shows across the
  full panel. Touch ID, or typing your password without looking, still works.
- Ad-hoc signed builds can lose their permission grants after a rebuild. Set
  `SIGN_IDENTITY` to a real signing certificate to avoid this.

## Layout

```
Sources/CGVirtualDisplayPrivate/   header for the private CGVirtualDisplay API
Sources/DisplayFence/
  Coordinator.swift      mode switching, dead-zone changes, sleep/lock/display events
  VirtualDisplay.swift   creates/resizes the virtual display
  Mirror.swift           ScreenCaptureKit stream → CALayer (low-latency path)
  ShieldWindow.swift     black, click-through window over the panel / dead strip
  WindowFence.swift      Accessibility-based window clamping
  CursorFence.swift      keeps the cursor out of the forbidden area
  AppDelegate.swift      menu-bar UI, hotkeys
scripts/build-app.sh     swiftc build → build/DisplayFence.app
```

`Package.swift` is included for people with Xcode (`swift build`). The build
script calls `swiftc` directly because SwiftPM doesn't work with some
Command-Line-Tools-only installs.

## License

MIT
