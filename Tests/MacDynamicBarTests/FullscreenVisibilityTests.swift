import AppKit
import Testing

@testable import MacDynamicBar

@MainActor
private func visibleWindow(
  pid: pid_t = 42, layer: Int = 0, frame: CGRect, alpha: Double = 1
) -> [String: Any] {
  [
    kCGWindowOwnerPID as String: NSNumber(value: pid),
    kCGWindowLayer as String: NSNumber(value: layer),
    kCGWindowBounds as String: frame.dictionaryRepresentation,
    kCGWindowAlpha as String: NSNumber(value: alpha),
  ]
}

@Test @MainActor func fullscreenDetectionHandlesCameraStripAndDisplayOffsets() {
  let display = CGRect(x: -1800, y: -300, width: 1800, height: 1169)
  let belowCamera = CGRect(x: -1800, y: -262, width: 1800, height: 1131)
  #expect(FullscreenVisibility.matches(window: belowCamera, display: display, topInset: 38))
  #expect(!FullscreenVisibility.matches(window: belowCamera, display: display))
  #expect(FullscreenVisibility.matches(window: display, display: display, topInset: 38))
  // A maximized window still leaving room for the Dock is not fullscreen.
  #expect(!FullscreenVisibility.matches(
    window: CGRect(x: -1800, y: -262, width: 1800, height: 1061),
    display: display, topInset: 38))
  #expect(!FullscreenVisibility.matches(
    window: CGRect(x: -1750, y: -262, width: 1750, height: 1131),
    display: display, topInset: 38))
  #expect(!FullscreenVisibility.matches(window: .zero, display: .zero))
}

@Test @MainActor func fullscreenSnapshotIsPerDisplayAndIndependentOfFrontmostApp() {
  let builtIn = CGRect(x: 0, y: 0, width: 1512, height: 982)
  let external = CGRect(x: 1512, y: -300, width: 1920, height: 1080)
  let displays: [(id: CGDirectDisplayID, bounds: CGRect, topInset: CGFloat)] = [
    (1, builtIn, 38), (2, external, 0),
  ]
  let snapshot = FullscreenVisibility.snapshot(
    windows: [
      visibleWindow(pid: 99, frame: builtIn), // Minnow itself must not hide the island.
      visibleWindow(pid: 70, layer: 25, frame: builtIn), // System overlay.
      visibleWindow(pid: 80, frame: builtIn, alpha: 0),
      visibleWindow(pid: 42, frame: external),
    ], displays: displays, dockPID: 10, ownPID: 99)
  #expect(snapshot.fullscreenDisplays == [2])
  #expect(!snapshot.hidesIsland(on: 1, hideFullscreen: true))
  #expect(snapshot.hidesIsland(on: 2, hideFullscreen: true))
  #expect(!snapshot.hidesIsland(on: 2, hideFullscreen: false))
  let exited = FullscreenVisibility.snapshot(
    windows: [], displays: displays, dockPID: 10, ownPID: 99)
  #expect(!exited.hidesIsland(on: 2, hideFullscreen: true))
  #expect(exited != snapshot)
}

@Test @MainActor func missionControlHidesAcrossDisplaysAndRestoresOnExit() {
  let frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
  // No window title is needed, so this works without Screen Recording access.
  let overview = FullscreenVisibility.snapshot(
    windows: [visibleWindow(pid: 10, layer: 18, frame: frame)],
    displays: [(1, frame, 38)], dockPID: 10, ownPID: 99)
  #expect(overview.missionControl)
  #expect(overview.hidesIsland(on: 1, hideFullscreen: true))
  #expect(overview.hidesIsland(on: 2, hideFullscreen: false))
  let desktop = FullscreenVisibility.snapshot(
    windows: [visibleWindow(pid: 10, layer: 20, frame: frame)],
    displays: [(1, frame, 38)], dockPID: 10, ownPID: 99)
  #expect(!desktop.missionControl)
  #expect(!desktop.hidesIsland(on: 1, hideFullscreen: false))
  #expect(!FullscreenVisibility.isMissionControlWindow(ownerPID: 42, dockPID: 10, layer: 18))
  #expect(!FullscreenVisibility.isMissionControlWindow(ownerPID: 10, dockPID: nil, layer: 18))
}
