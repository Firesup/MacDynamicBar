import AppKit

@MainActor
enum FullscreenVisibility {
  struct Snapshot: Equatable {
    var fullscreenDisplays: Set<CGDirectDisplayID> = []
    var missionControl = false

    func hidesIsland(on display: CGDirectDisplayID, hideFullscreen: Bool) -> Bool {
      missionControl || (hideFullscreen && fullscreenDisplays.contains(display))
    }
  }

  static func matches(
    window: CGRect, display: CGRect, topInset: CGFloat = 0
  ) -> Bool {
    guard display.width > 0, display.height > 0, !window.isEmpty else { return false }
    if topInset > 0 {
      // Core Graphics uses a top-left origin. A native fullscreen window can
      // start below the camera strip, but must still reach both sides and bottom.
      let belowCamera = CGRect(
        x: display.minX, y: display.minY + topInset,
        width: display.width, height: display.height - topInset)
      if matches(window: window, display: belowCamera) { return true }
    }
    return abs(window.minX - display.minX) < 3 && abs(window.minY - display.minY) < 3
      && abs(window.width - display.width) < 3 && abs(window.height - display.height) < 3
  }
  static func isMissionControlWindow(ownerPID: pid_t, dockPID: pid_t?, layer: Int) -> Bool {
    // Dock's on-screen layer-18 windows mark Mission Control / App Exposé.
    // Window names are localized and may be withheld without recording access.
    ownerPID == dockPID && layer == 18
  }

  static func snapshot() -> Snapshot? {
    guard let windows = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return nil }
    return snapshot(
      windows: windows,
      displays: NSScreen.screens.compactMap { screen in
        guard let id = MinnowDisplay.from(screen)?.nativeID else { return nil }
        return (id: id, bounds: CGDisplayBounds(id), topInset: screen.safeAreaInsets.top)
      },
      dockPID: NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
        .first?.processIdentifier,
      ownPID: ProcessInfo.processInfo.processIdentifier)
  }

  static func snapshot(
    windows: [[String: Any]],
    displays: [(id: CGDirectDisplayID, bounds: CGRect, topInset: CGFloat)],
    dockPID: pid_t?, ownPID: pid_t
  ) -> Snapshot {
    var result = Snapshot()
    for value in windows {
      guard let owner = (value[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
        let layer = (value[kCGWindowLayer as String] as? NSNumber)?.intValue
      else { continue }
      if isMissionControlWindow(ownerPID: owner, dockPID: dockPID, layer: layer) {
        result.missionControl = true
      }
      guard owner != ownPID, layer == 0,
        (value[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
        let raw = value[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: raw)
      else { continue }
      // Inspect every visible app, even while Minnow's settings or another
      // display's app is frontmost. Presentation options are process-global
      // and cannot reliably describe each display's fullscreen space.
      for display in displays where matches(
        window: frame, display: display.bounds, topInset: display.topInset)
      {
        result.fullscreenDisplays.insert(display.id)
      }
    }
    return result
  }
}
