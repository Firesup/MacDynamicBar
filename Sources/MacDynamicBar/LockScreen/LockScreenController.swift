import AppKit
import Combine
import SwiftUI
import os

struct LockScreenGeometry {
  static let artworkSpacing: CGFloat = 32

  /// Minnow's layout reserves the bottom 20% and top 26% for native lock-screen UI.
  static func playerFrame(screen: CGRect) -> CGRect {
    let width = max(0, min(380, screen.width - 40))
    let height = max(0, min(148, screen.height * 0.5))
    return CGRect(x: screen.midX - width / 2, y: screen.minY + screen.height * 0.20 + 4,
                  width: width, height: height)
  }
  /// 1 on a 956 pt tall display (13-inch MacBook Air default). Bigger and
  /// smaller displays, or scaled resolutions, grow or shrink the cover, the
  /// lyrics column and lyric text within limits.
  static func scale(screen: CGRect) -> CGFloat {
    min(1.35, max(0.85, screen.height / 956))
  }
  static func artworkSideLimit(screen: CGRect) -> CGFloat {
    let compact = playerFrame(screen: screen)
    let available = screen.minY + screen.height * 0.74 - compact.minY - artworkSpacing
    let side = min(available - 128, available / 1.29)
    return max(0, min(400 * scale(screen: screen), side, screen.width - 40))
  }

  static func expandedPlayerSize(compact: CGSize, side: CGFloat) -> CGSize {
    guard side > 0 else { return compact }
    return CGSize(width: min(compact.width, max(260, side * 0.70)),
                  height: min(compact.height, max(128, (side * 29 / 100).rounded(.down))))
  }

  static func artworkFrame(screen: CGRect, side: CGFloat) -> CGRect {
    let compact = playerFrame(screen: screen)
    guard side > 0 else { return compact }
    let player = expandedPlayerSize(compact: compact.size, side: side)
    let width = min(screen.width - 40, max(player.width, side + 32))
    return CGRect(
      x: screen.midX - width / 2, y: compact.minY,
      width: width, height: player.height + artworkSpacing + side)
  }
  /// Lyrics focus: the cover-and-card column (`column` wide) shifts left and the
  /// lyrics take the space to its right. X values are from the window's left edge.
  static func lyricsLayout(width: CGFloat, column: CGFloat, scale: CGFloat = 1)
    -> (columnCenter: CGFloat, lyricsX: CGFloat, lyricsWidth: CGFloat)
  {
    let center = max(40 + column / 2, width * 0.27)
    let x = center + column / 2 + 64 * scale
    return (center, x, max(0, min(640 * scale, width - 48 - x)))
  }
  static func accepts(_ point: CGPoint, size: CGSize) -> Bool {
    CGRect(origin: .zero, size: size).contains(point)
  }
  static func progress(position: TimeInterval, duration: TimeInterval) -> Double {
    guard position.isFinite, duration.isFinite, duration > 0 else { return 0 }
    return min(1, max(0, position / duration))
  }
}

final class LockMediaPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

final class LockCardHostingView<Content: View>: NSHostingView<Content> {
  var acceptsPoint: ((CGPoint) -> Bool)?
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard bounds.contains(local) else { return nil }
    let fromBottom = CGPoint(x: local.x, y: isFlipped ? bounds.maxY - local.y : local.y)
    if acceptsPoint?(fromBottom) == false { return nil }
    return super.hitTest(point)
  }
}

struct LockSessionSnapshot {
  var locked: Bool?
  var onConsole: Bool?
  static func current() -> Self {
    guard let values = CGSessionCopyCurrentDictionary() as? [String: Any] else {
      return Self(locked: nil, onConsole: nil)
    }
    let owner = (values[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value
    let signedIn = values[kCGSessionLoginDoneKey as String] as? Bool
    let console = values[kCGSessionOnConsoleKey as String] as? Bool
    return Self(locked: values["CGSSessionScreenIsLocked"] as? Bool,
                onConsole: console.map { $0 && owner == getuid() && signedIn == true })
  }
  var permitsPlacement: Bool { locked == true && onConsole == true }
}

/// Owns one compact overlay. Panel existence/order and private API success are not visibility proof.
@MainActor final class LockScreenController: ObservableObject {
  @Published private(set) var status = "Lock screen monitoring is stopped"
  var onPresentationChanged: (() -> Void)?
  private let logger = Logger(subsystem: "com.minnow.MacDynamicBar", category: "LockScreen")
  private let session: IslandMediaSession
  private let settings: MinnowSettings
  private let artworkPresentation = LockScreenArtworkPresentation()
  private let snapshot: () -> LockSessionSnapshot
  private let makePresenter: () throws -> any LockScreenPresenting
  private var presenter: (any LockScreenPresenting)?
  private var panel: LockMediaPanel?
  private var artworkBackdrop: LockMediaPanel?
  private var backdropPresenter: SkyLightLockScreenPresenter?
  private var backdropPlacementDeadline: Date?
  #if DEBUG
  /// MINNOW_BACKDROP_PROBE_LEVEL=<level> pins one level; =sweep advances one
  /// level per artwork expansion so a single lock session tests them all.
  private static let probeLevels: [Int32] = [100, 200, 300, 350, 399]
  private let probeSetting = ProcessInfo.processInfo.environment["MINNOW_BACKDROP_PROBE_LEVEL"]
  private var probeIndex = 0
  private var probeLevel: Int32? {
    guard let probeSetting else { return nil }
    if probeSetting == "sweep" { return Self.probeLevels[probeIndex % Self.probeLevels.count] }
    return Int32(probeSetting).flatMap { Self.probeLevels.contains($0) ? $0 : nil }
  }
  private var probeDismissal: Task<Void, Never>?
  #endif
  private var placed = false
  private var failure: String?
  private var lifecycle = LockScreenLifecycle()
  private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
  private var subscriptions = Set<AnyCancellable>()
  private var watchdog: Task<Void, Never>?
  private var repair: Task<Void, Never>?
  private var metadataRepair: Task<Void, Never>?
  private var pendingControl: Task<Void, Never>?
  private var wasPlaced = false
  private var metadataLocked = false
  private var lastPlacement = Date.distantPast
  private var placementDeadline: Date?
  private var lastState: AudioCaptureTarget?
  var hasPlacedPlayer: Bool { placed && lifecycle.canPresent && settings.lockScreenPlayer }

  init(
    session: IslandMediaSession, settings: MinnowSettings,
    snapshot: @escaping () -> LockSessionSnapshot = LockSessionSnapshot.current,
    makePresenter: @escaping () throws -> any LockScreenPresenting = { try SkyLightLockScreenPresenter.load() }
  ) {
    self.session = session
    self.settings = settings
    self.snapshot = snapshot
    self.makePresenter = makePresenter
  }

  func start() {
    guard watchdog == nil else { return }
    observe(DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked")) {
      $0.lockChanged(true)
    }
    observe(DistributedNotificationCenter.default(), .init("com.apple.screenIsUnlocked")) {
      $0.lockChanged(false)
    }
    observe(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification) { $0.suspend() }
    observe(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification) { $0.resume() }
    observe(.default, NSApplication.didChangeScreenParametersNotification) {
      $0.hide(reason: "display configuration changed")
      $0.refresh()
    }
    settings.objectWillChange.debounce(for: .milliseconds(50), scheduler: RunLoop.main)
      .sink { [weak self] in
        guard let self else { return }
        self.hide(reason: "settings changed")
        self.refresh()
      }.store(in: &subscriptions)
    session.player.$track.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
      self?.refresh()
      self?.recoverLockedMetadataIfNeeded()
    }.store(in: &subscriptions)
    session.player.$captureTarget.receive(on: RunLoop.main).sink { [weak self] state in
      guard let self, state != self.lastState else { return }
      self.lastState = state
      self.recoverLockedMetadataIfNeeded()
      if self.lifecycle.locked {
        self.logger.info("playback observation locked=\(self.snapshot().locked == true) source=\(state.source?.rawValue ?? "none", privacy: .public) playing=\(state.isPlaying)")
      }
    }.store(in: &subscriptions)
    // Poll even while unlocked: notifications are hints and may be missed.
    watchdog = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        self?.refresh()
        // Keep missed-unlock detection responsive while a high-level window exists.
        // Dormant/unlocked monitoring retains the slower cadence.
        let delay: Duration = self?.hasPlacedPlayer == true ? .milliseconds(50) : .milliseconds(250)
        do { try await Task.sleep(for: delay) } catch { return }
      }
    }
    resume()
  }

  private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                       action: @escaping @MainActor (LockScreenController) -> Void) {
    let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if let self { action(self) } }
    }
    tokens.append((center, token))
  }

  private func lockChanged(_ locked: Bool) {
    logger.info("lock notification locked=\(locked) canonical=\(self.snapshot().locked == true)")
    lifecycle.lockChanged(locked)
    if !locked {
      repair?.cancel()
      hide(reason: "explicit unlock")
      updateMetadataLock()
      publish()
    } else {
      LockScreenGlassSource.shared.refresh()
      refresh()
      scheduleRepair()
      recoverLockedMetadataIfNeeded()
    }
  }

  private func updateMetadataLock() {
    let unlocked = metadataLocked && !lifecycle.locked
    metadataLocked = lifecycle.locked
    session.player.setSessionLocked(lifecycle.locked)
    if !lifecycle.locked { artworkPresentation.isExpanded = false }
    if unlocked { session.player.refresh() }
  }

  func refresh(repairPlacement: Bool = false) {
    let observed = snapshot()
    lifecycle.reconcile(observedLock: observed.locked, onConsole: observed.onConsole)
    updateMetadataLock()
    guard settings.lockScreenPlayer else {
      artworkPresentation.isExpanded = false
      hide(reason: "opt-in disabled")
      failure = nil
      publish()
      return
    }
    // Unknown canonical state is never permission to order a high-level panel.
    guard lifecycle.canPresent, observed.permitsPlacement else {
      hide(reason: "not confirmed locked, awake, signed-in console session")
      publish()
      return
    }
    guard failure == nil, session.player.track != nil else {
      hide(reason: "unavailable or no track")
      publish()
      return
    }
    // Keep both the player and its optional backdrop on the same display.
    guard let screen = NSScreen.screens.first(where: {
      guard let id = MinnowDisplay.from($0)?.nativeID else { return false }
      return CGDisplayIsBuiltin(id) != 0
    }) ?? NSScreen.screens.first else { return }
    if panel == nil {
      let frame = LockScreenGeometry.playerFrame(screen: screen.frame)
      // The window is created at its expanded size and never resized: resizing it
      // mid-animation drew the card square for a moment. Hit-testing limits input
      // to the visible card and cover.
      // Full screen width, so the column can slide left for lyrics.
      let artwork = LockScreenGeometry.artworkFrame(
        screen: screen.frame, side: LockScreenGeometry.artworkSideLimit(screen: screen.frame))
      let fullFrame = CGRect(
        x: screen.frame.minX, y: artwork.minY, width: screen.frame.width, height: artwork.height)
      let created = LockMediaPanel(
        contentRect: fullFrame, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
        backing: .buffered, defer: false)
      created.isReleasedWhenClosed = false
      created.canBecomeVisibleWithoutLogin = true
      created.level = .init(rawValue: Int(CGShieldingWindowLevel()) + 1)
      created.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
      created.becomesKeyOnlyIfNeeded = true
      created.isMovable = false
      created.ignoresMouseEvents = true
      created.isOpaque = false
      created.backgroundColor = .clear
      created.hasShadow = false
      created.hidesOnDeactivate = false
      created.worksWhenModal = true
      created.animationBehavior = .none
      let card = LockScreenPlayerView(
        player: session.player, settings: settings, outputs: session.outputs,
        accessories: session.accessories, audio: session.audio,
        appearance: settings.lockScreenCardAppearance,
        canPerformAccessoryAction: { [weak self] in self?.allowsPlaybackControls == true },
        perform: { [weak self] in self?.performPlaybackAction($0) })
      let screenFrame = screen.frame
      let hosting = LockCardHostingView(rootView: LockScreenArtworkScene(
        player: session.player, presentation: artworkPresentation, card: card,
        compactSize: frame.size, maximumCoverSide: LockScreenGeometry.artworkSideLimit(screen: screenFrame),
        displayScale: LockScreenGeometry.scale(screen: screenFrame),
        backingScale: screen.backingScaleFactor,
        canInteract: { [weak self] in self?.allowsArtworkInteraction == true },
        resize: { [weak self, weak created] side, lyrics in
          guard let self, let created else { return }
          self.resizeArtworkPanel(created, screen: screenFrame, side: side, lyrics: lyrics)
        }, showBackdrop: { [weak self, weak created] artwork in
          guard let self, let created, created === self.panel else { return }
          self.updateArtworkBackdrop(artwork, screen: screenFrame, below: created)
        }))
      hosting.sizingOptions = []
      hosting.frame = CGRect(origin: .zero, size: fullFrame.size)
      hosting.autoresizingMask = [.width, .height]
      hosting.acceptsPoint = Self.hitRegion(
        size: fullFrame.size, compact: frame.size, side: 0, lyrics: false,
        scale: LockScreenGeometry.scale(screen: screen.frame))
      created.contentView = hosting
      panel = created
      placementDeadline = .now.addingTimeInterval(2)
      logger.info("panel created window=\(created.windowNumber) frame=\(NSStringFromRect(fullFrame), privacy: .public) locked=\(observed.locked == true)")
    }
    if placed, !repairPlacement, Date.now.timeIntervalSince(lastPlacement) < 5 {
      if backdropPlacementDeadline != nil { placeArtworkBackdrop() }
      publish()
      return
    }
    do {
      if presenter == nil { presenter = try makePresenter() }
      guard let panel, let presenter else { return }
      // Recheck after construction. A delayed repair must never order onto the desktop.
      guard snapshot().permitsPlacement, lifecycle.canPresent else {
        hide(reason: "lock ended before placement")
        publish()
        return
      }
      try presenter.place(window: panel.windowNumber, orderWindow: {
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
      })
      let newlyPlaced = !placed
      if newlyPlaced {
        logger.info("panel ordered window=\(panel.windowNumber) space level and server ordering verified; private-space membership/visibility UNVERIFIED")
      }
      panel.ignoresMouseEvents = false
      placed = true
      lastPlacement = .now
      placeArtworkBackdrop()
      if newlyPlaced { recoverLockedMetadataIfNeeded() }
    } catch {
      if let transient = error as? LockScreenPresentationError, transient.retryable,
        let deadline = placementDeadline, Date.now < deadline {
        logger.info("window transaction pending; recheck after AppKit commits the run loop")
        publish()
        return
      }
      failure = String(describing: error)
      logger.error("presenter unavailable: \(String(describing: error), privacy: .public)")
      hide(reason: "presenter failure")
    }
    publish()
  }

  private func scheduleRepair() {
    repair?.cancel()
    repair = Task { @MainActor [weak self] in
      // Re-show AND re-adopt after loginwindow rebuilds shown spaces on wake.
      for milliseconds in [120, 180, 300, 500, 900] {
        do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
        guard let self, self.snapshot().permitsPlacement, self.lifecycle.canPresent else { return }
        self.logger.info("bounded lock/wake placement repair")
        self.refresh(repairPlacement: true)
      }
    }
  }

  private func recoverLockedMetadataIfNeeded(afterWake: Bool = false) {
    guard hasPlacedPlayer,
      afterWake || session.player.artwork == nil || session.player.duration <= 0
    else { return }
    metadataRepair?.cancel()
    metadataRepair = Task { @MainActor [weak self] in
      // Coalesce track/source notifications and overlapping screen/system wakes.
      do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
      guard let self, self.hasPlacedPlayer, self.snapshot().permitsPlacement else { return }
      let timing = TransitionTiming("locked playback metadata refresh")
      defer { timing.end() }
      await self.session.player.refreshLockedMetadata { [weak self] in
        guard let self else { return false }
        return self.hasPlacedPlayer && self.snapshot().permitsPlacement
      }
    }
  }

  private var allowsArtworkInteraction: Bool {
    panel != nil && failure == nil && settings.lockScreenPlayer
      && lifecycle.canPresent && snapshot().permitsPlacement
  }

  private func resizeArtworkPanel(
    _ panel: LockMediaPanel, screen: CGRect, side: CGFloat, lyrics: Bool
  ) {
    guard panel === self.panel, allowsArtworkInteraction,
      let hosting = panel.contentView as? LockCardHostingView<LockScreenArtworkScene> else { return }
    let compact = LockScreenGeometry.playerFrame(screen: screen)
    hosting.acceptsPoint = Self.hitRegion(
      size: panel.frame.size, compact: compact.size, side: side, lyrics: lyrics,
      scale: LockScreenGeometry.scale(screen: screen))
  }

  /// The card, the cover above it when expanded, and the lyrics beside them when
  /// focused, in the full-size window's bottom-left coordinates.
  static func hitRegion(
    size: CGSize, compact: CGSize, side: CGFloat, lyrics: Bool, scale: CGFloat = 1
  ) -> (CGPoint) -> Bool {
    let player = LockScreenGeometry.expandedPlayerSize(compact: compact, side: side)
    let layout = LockScreenGeometry.lyricsLayout(
      width: size.width, column: max(side, player.width), scale: scale)
    let center = lyrics ? layout.columnCenter : size.width / 2
    let card = CGRect(x: center - player.width / 2, y: 0, width: player.width, height: player.height)
    let cover = CGRect(x: center - side / 2, y: player.height + LockScreenGeometry.artworkSpacing,
                       width: side, height: side)
    let text = CGRect(x: layout.lyricsX, y: 0, width: layout.lyricsWidth, height: size.height)
    return { card.contains($0) || (side > 0 && cover.contains($0)) || (lyrics && text.contains($0)) }
  }

  private func updateArtworkBackdrop(_ artwork: NSImage?, screen: CGRect, below card: LockMediaPanel) {
    guard let artwork, allowsArtworkInteraction else {
      closeArtworkBackdrop()
      return
    }
    let content = LockScreenArtworkBackdrop(artwork: artwork)
    #if DEBUG
    if probeLevel != nil, artworkBackdrop != nil { return }
    #endif
    if let backdrop = artworkBackdrop,
      let hosting = backdrop.contentView as? NSHostingView<LockScreenArtworkBackdrop>
    {
      hosting.rootView = content
      return
    }
    let backdrop = LockMediaPanel(
      contentRect: screen, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    backdrop.isReleasedWhenClosed = false
    backdrop.canBecomeVisibleWithoutLogin = true
    backdrop.level = .init(rawValue: card.level.rawValue - 1)
    backdrop.collectionBehavior = [.stationary, .ignoresCycle]
    backdrop.isMovable = false
    backdrop.ignoresMouseEvents = true
    backdrop.alphaValue = 0
    backdrop.isOpaque = false
    backdrop.backgroundColor = .clear
    backdrop.hasShadow = false
    backdrop.hidesOnDeactivate = false
    backdrop.animationBehavior = .none
    let hosting = NSHostingView(rootView: content)
    hosting.sizingOptions = []
    hosting.frame = CGRect(origin: .zero, size: screen.size)
    hosting.autoresizingMask = [.width, .height]
    backdrop.contentView = hosting
    #if DEBUG
    if let probeLevel {
      // A full-width band across the clock: clock digits drawn over the band
      // means the backdrop sits between the wallpaper and native UI.
      let marker = NSHostingView(rootView: ZStack(alignment: .leading) {
        Color(nsColor: .magenta)
        Text("PROBE \(probeLevel)")
          .font(.system(size: 34, weight: .heavy, design: .monospaced))
          .foregroundStyle(.black)
          .padding(.leading, 40)
      })
      backdrop.contentView = marker
      backdrop.setFrame(CGRect(x: screen.minX, y: screen.maxY - 300,
                               width: screen.width, height: 260), display: false)
    } else {
      backdrop.setFrame(screen, display: false)
    }
    #else
    backdrop.setFrame(screen, display: false)
    #endif
    artworkBackdrop = backdrop
    backdropPlacementDeadline = .now.addingTimeInterval(2)
    if placed { placeArtworkBackdrop() }
  }

  private func placeArtworkBackdrop() {
    guard let backdrop = artworkBackdrop, allowsArtworkInteraction else { return }
    guard let card = panel, let screen = card.screen,
      let native = LockScreenNativeForeground.on(screen)
    else {
      postponeArtworkBackdrop(reason: "native lock-screen windows are unavailable")
      return
    }
    let level = NSWindow.Level(rawValue: min(card.level.rawValue, native.lowestLevel) - 1)
    if backdrop.level != level {
      backdrop.alphaValue = 0
      backdrop.level = level
    }
    do {
      // The probe sweep (Dec 13 2026) showed the upper loginwindow draws the
      // wallpaper, clock and login as one opaque surface, so nothing can sit
      // between them. The backdrop instead covers loginwindow at level 350,
      // below the card's level-400 space, and redraws the clock itself.
      if backdropPresenter == nil {
        #if DEBUG
        let level = probeLevel ?? 350
        #else
        let level: Int32 = 350
        #endif
        backdropPresenter = try SkyLightLockScreenPresenter.load(absoluteLevel: level)
      }
      #if DEBUG
      if let probeLevel {
        try backdropPresenter?.place(window: backdrop.windowNumber) {
          backdrop.orderFrontRegardless()
          backdrop.displayIfNeeded()
        }
        // Reveal regardless of the ordering check: the eye is the test here.
        let above = LockScreenNativeForeground.windowIDsAbove(backdrop.windowNumber)
        let bracketed = native.bracketsBackdrop(backdrop.windowNumber, card: card.windowNumber, screen: screen)
        logArtworkOrdering(result: "probe level=\(probeLevel) bracketed=\(bracketed)", native: native, above: above)
        backdrop.alphaValue = 1
        backdropPlacementDeadline = nil
        if probeDismissal == nil {
          probeDismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.closeArtworkBackdrop()
          }
        }
        return
      }
      #endif
      try backdropPresenter?.place(window: backdrop.windowNumber) {
        backdrop.orderFrontRegardless()
        backdrop.displayIfNeeded()
      }
      guard allowsArtworkInteraction else {
        closeArtworkBackdrop()
        return
      }
      let above = LockScreenNativeForeground.windowIDsAbove(backdrop.windowNumber)
      guard let above, above.contains(CGWindowID(card.windowNumber)),
        native.ids.isDisjoint(with: above) else {
        postponeArtworkBackdrop(reason: "native window order could not be verified",
                                native: native, above: above)
        return
      }
      if backdropPlacementDeadline != nil {
        logArtworkOrdering(result: "verified", native: native, above: above)
        #if DEBUG
        logTopStripWindows(screen: screen)
        #endif
      }
      #if DEBUG
      if let probeLevel, probeDismissal == nil {
        logger.info("Backdrop probe passed ordering at space level \(probeLevel)")
        probeDismissal = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(4)) } catch { return }
          self?.closeArtworkBackdrop()
        }
      }
      #endif
      if backdrop.alphaValue < 1 {
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.4
          context.timingFunction = CAMediaTimingFunction(name: .easeOut)
          backdrop.animator().alphaValue = 1
        }
      }
      backdropPlacementDeadline = nil
    } catch {
      if let error = error as? LockScreenPresentationError, error.retryable,
        let deadline = backdropPlacementDeadline, Date.now < deadline { return }
      logArtworkOrdering(result: "placement failed", native: native)
      logger.error("artwork backdrop unavailable: \(String(describing: error), privacy: .public)")
      closeArtworkBackdrop()
    }
  }

  private func postponeArtworkBackdrop(
    reason: String, native: LockScreenNativeForeground? = nil, above: Set<CGWindowID>? = nil
  ) {
    artworkBackdrop?.alphaValue = 0
    if let deadline = backdropPlacementDeadline, Date.now < deadline { return }
    logArtworkOrdering(result: reason, native: native, above: above)
    logger.info("artwork backdrop skipped: \(reason, privacy: .public)")
    closeArtworkBackdrop()
  }

  #if DEBUG
  /// Records every window touching the menu-bar strip, to confirm whether the
  /// lock-screen status items are a separate window or part of loginwindow.
  private func logTopStripWindows(screen: NSScreen) {
    guard let display = MinnowDisplay.from(screen)?.nativeID,
      let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
        as? [[String: Any]] else { return }
    let bounds = CGDisplayBounds(display)
    let strip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 30)
    let rows = windows.enumerated().compactMap { index, window -> String? in
      guard let raw = window[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: raw as CFDictionary),
        frame.intersects(strip) else { return nil }
      let owner = window[kCGWindowOwnerName as String] as? String ?? "?"
      let id = (window[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
      let level = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
      return "\(index):\(owner)#\(id):L\(level):\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))"
    }
    logger.info("top strip windows: \(rows.joined(separator: " | "), privacy: .public)")
  }
  #endif

  private func logArtworkOrdering(
    result: String, native: LockScreenNativeForeground?, above: Set<CGWindowID>? = nil
  ) {
    #if DEBUG
      guard let backdrop = artworkBackdrop else { return }
      let candidates = native?.candidateDescription ?? "unavailable"
      let missing = above.map { observed in
        native?.ids.subtracting(observed).sorted().map(String.init).joined(separator: ",") ?? ""
      } ?? "query unavailable"
      let stack = LockScreenNativeForeground.stackDescription(
        backdrop: backdrop.windowNumber, card: panel?.windowNumber, screen: panel?.screen)
      logger.info("artwork ordering result=\(result, privacy: .public) requestedLevel=\(backdrop.level.rawValue) backdropID=\(backdrop.windowNumber) candidates=[\(candidates, privacy: .public)] missingFromAbove=[\(missing, privacy: .public)] frontToBack=[\(stack, privacy: .public)]")
    #endif
  }

  private func closeArtworkBackdrop() {
    #if DEBUG
    probeDismissal?.cancel()
    probeDismissal = nil
    #endif
    backdropPlacementDeadline = nil
    LockScreenGlassSource.shared.expanded = false
    guard let backdrop = artworkBackdrop else {
      do { try backdropPresenter?.hide(window: nil) } catch {
        logger.error("artwork space cleanup: \(String(describing: error), privacy: .public)")
      }
      return
    }
    let window = backdrop.windowNumber
    artworkBackdrop = nil
    // Fade out alongside the cover shrinking back, then remove the window.
    NSAnimationContext.runAnimationGroup { context in
      context.duration = backdrop.alphaValue > 0 ? 0.35 : 0
      context.timingFunction = CAMediaTimingFunction(name: .easeIn)
      backdrop.animator().alphaValue = 0
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        backdrop.orderOut(nil)
        do { try self?.backdropPresenter?.hide(window: window) } catch {
          self?.logger.error("artwork backdrop cleanup: \(String(describing: error), privacy: .public)")
        }
        backdrop.close()
      }
    }
    #if DEBUG
    // Sweep mode: rebuild the space at the next level on the next expansion.
    if probeSetting == "sweep" {
      backdropPresenter = nil
      probeIndex += 1
    }
    #endif
  }

  private var allowsPlaybackControls: Bool {
    hasPlacedPlayer && snapshot().permitsPlacement && session.player.canControlPlayback
  }

  private func performPlaybackAction(_ action: LockScreenPlaybackAction) {
    guard pendingControl == nil else { return }
    guard allowsPlaybackControls,
      let source = session.player.captureTarget.source else {
      logger.info("button rejected: lock/placement/playback unavailable")
      return
    }
    switch action {
    case .previous: session.player.previous()
    case .toggle: togglePlayback(source: source)
    case .next: session.player.next()
    case .seek(let position):
      guard let target = session.player.seekTarget else { return }
      let bounded = DesktopSeek.boundedPosition(position, duration: session.player.duration)
      logger.info("lock screen seek to \(bounded, format: .fixed(precision: 1))s")
      Task { await session.player.seek(to: bounded, expected: target) }
    }
  }

  private func togglePlayback(source: MusicSource) {
    let id = UUID().uuidString
    let before = session.player.isPlaying
    logger.info("button request=\(id, privacy: .public) locked=true source=\(source.rawValue, privacy: .public) playingBefore=\(before) expectedPlaying=\(!before)")
    session.player.togglePlayback()
    pendingControl = Task { @MainActor [weak self] in
      defer { self?.pendingControl = nil }
      // Observe a real source state change; never optimistically flip the icon.
      for _ in 0..<30 {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard let self else { return }
        guard self.snapshot().permitsPlacement else {
          self.logger.info("button request=\(id, privacy: .public) UNCONFIRMED: session ended")
          return
        }
        if self.session.player.captureTarget.source == source, self.session.player.isPlaying != before {
          self.logger.info("button request=\(id, privacy: .public) locked=true source=\(source.rawValue, privacy: .public) resultingPlaying=\(self.session.player.isPlaying) state transition CONFIRMED")
          return
        }
      }
      self?.logger.error("button request=\(id, privacy: .public) UNCONFIRMED: no matching playback transition in 3 seconds")
    }
  }

  private func hide(reason: String) {
    metadataRepair?.cancel()
    metadataRepair = nil
    let hadPanel = panel != nil
    let window = panel?.windowNumber
    closeArtworkBackdrop()
    // Preserve the live WindowServer ID until concealment is acknowledged. AppKit
    // orderOut/close alone can commit after the desktop has already been exposed.
    panel?.ignoresMouseEvents = true
    panel?.alphaValue = 0
    panel?.orderOut(nil)
    do { try presenter?.hide(window: window) } catch {
      if failure == nil { failure = String(describing: error) }
      logger.error("window/space cleanup failed: \(String(describing: error), privacy: .public)")
    }
    panel?.level = .normal
    panel?.close()
    panel = nil
    placed = false
    placementDeadline = nil
    if hadPanel { logger.info("panel removed: \(reason, privacy: .public)") }
  }

  private func publish() {
    let updatedStatus = failure.map { "Lock Screen unavailable: \($0). Toggle off/on to retry." }
      ?? "Locked: \(lifecycle.locked) · Awake: \(lifecycle.awake) · Console: \(lifecycle.onConsole) · Placement: \(placed ? "submitted (visibility unverified)" : "none")"
    if status != updatedStatus { status = updatedStatus }
    if wasPlaced != hasPlacedPlayer {
      wasPlaced = hasPlacedPlayer
      onPresentationChanged?()
    }
  }

  func resume() {
    let observed = snapshot()
    lifecycle.wake(observedLock: observed.locked, onConsole: observed.onConsole)
    logger.info("display/system wake locked=\(observed.locked == true) console=\(observed.onConsole == true)")
    refresh()
    scheduleRepair()
    recoverLockedMetadataIfNeeded(afterWake: true)
  }
  func suspend() {
    lifecycle.sleep()
    repair?.cancel()
    hide(reason: "display/system sleep")
    logger.info("display/system sleep; overlay removed")
    publish()
  }
  func sessionActivityChanged(_ active: Bool) {
    logger.info("workspace session active=\(active)")
    artworkPresentation.isExpanded = false
    repair?.cancel()
    hide(reason: "session activity changed")
    if active {
      lifecycle.sessionBecameActive()
      updateMetadataLock()
    }
    // Canonical console ownership distinguishes a lock transition from switching users.
    refresh()
  }
  func stop() {
    watchdog?.cancel()
    watchdog = nil
    repair?.cancel()
    pendingControl?.cancel()
    tokens.forEach { $0.0.removeObserver($0.1) }
    tokens.removeAll()
    subscriptions.removeAll()
    lifecycle = LockScreenLifecycle()
    hide(reason: "stop/quit")
    updateMetadataLock()
    publish()
  }
}

struct LockScreenStatusView: View {
  @ObservedObject var controller: LockScreenController
  var body: some View {
    Text(controller.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
  }
}
