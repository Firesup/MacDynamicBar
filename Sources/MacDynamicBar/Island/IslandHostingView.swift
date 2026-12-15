import AppKit
import QuartzCore
import SwiftUI

// MARK: - Interruptible Surface Animation

/// An exact critically damped spring. Retargeting preserves current velocity.
struct SurfaceSpring {
  var value: Double
  var velocity = 0.0
  var target: Double

  mutating func advance(by dt: Double) {
    let omega = 24.0
    let displacement = value - target
    let coefficient = velocity + omega * displacement
    let decay = exp(-omega * dt)
    value = target + (displacement + coefficient * dt) * decay
    velocity = (velocity - omega * coefficient * dt) * decay
  }

  var settled: Bool { abs(value - target) < 0.05 && abs(velocity) < 0.5 }
  mutating func finish() {
    value = target
    velocity = 0
  }
}

private struct SurfaceRenderKey: Equatable {
  let bounds: CGRect
  let width: Double
  let height: Double
  let corner: Double
  let expansion: Double
  let shape: IslandShape
  let appearance: IslandAppearanceLayout
  let glass: Bool
  let blur: Bool
  let opacity: Double
  let gradient: Double
  let header: CGFloat
  let reduceTransparency: Bool
}

/// The window never resizes during interactions. One backing surface owns
/// the fill, clipping, content bounds and hit region on every animation tick.
@MainActor
final class IslandHostingView: NSView {
  let host: NSHostingView<IslandView>
  var regionChanged: (() -> Void)?
  var acceptsShelfApproach: ((NSPoint) -> Bool)?
  var updateFileDrag: ((NSPoint) -> Bool)?
  var dropFiles: (([URL]) -> Void)?
  var exitFileDrag: (() -> Void)?

  private var widthSpring = SurfaceSpring(value: 1, target: 1)
  private var heightSpring = SurfaceSpring(value: 1, target: 1)
  private var cornerSpring = SurfaceSpring(value: 14, target: 14)
  private var expansionSpring = SurfaceSpring(value: 0, target: 0)
  private let gradientSurface = CAGradientLayer()
  private var surfaceShape: IslandShape = .applePill
  private var ticker: Timer?
  private var accessibilityObserver: NSObjectProtocol?
  private var lastTick = 0.0
  private var surfacePath = CGPath(rect: .zero, transform: nil)
  private var surfaceRect = CGRect.zero
  private let surfaceMask = CAShapeLayer()
  private let surface = NSView()
  private let backdrop: NSView
  private let blurBackdrop = NSVisualEffectView(frame: .zero)
  /// The clear-glass layout's refracted wallpaper.
  private let lensLayer = CALayer()
  private var lensKey: String?
  private var lensTask: Task<Void, Never>?
  private var appearanceLayout: IslandAppearanceLayout = .standard
  private var usesGlass = false
  private var usesBlur = false
  private var backgroundOpacity = 1.0
  private var gradientVisibility = 0.45
  private var headerHeight: CGFloat = 28
  private var lastSurfaceKey: SurfaceRenderKey?

  init(rootView: IslandView) {
    host = NSHostingView(rootView: rootView)
    if #available(macOS 26.0, *) {
      let glass = NSGlassEffectView(frame: .zero)
      glass.cornerRadius = 0
      backdrop = glass
    } else {
      let blur = NSVisualEffectView(frame: .zero)
      blur.material = .hudWindow
      blur.blendingMode = .behindWindow
      blur.state = .active
      backdrop = blur
    }
    super.init(frame: .zero)
    observeWallpaper()
    registerForDraggedTypes([.fileURL])
    updateSurfaceAppearance()
    accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.updateSurfaceAppearance()
        self?.applySurface()
      }
    }
    wantsLayer = true
    surface.wantsLayer = true
    surface.layer?.backgroundColor = NSColor.black.cgColor
    surface.layer?.mask = surfaceMask
    gradientSurface.isHidden = true
    gradientSurface.startPoint = CGPoint(x: 0.5, y: 1)
    gradientSurface.endPoint = CGPoint(x: 0.5, y: 0)
    gradientSurface.locations = [0, 0.3, 1]
    lensLayer.contentsGravity = .resize
    lensLayer.isHidden = true
    surface.layer?.addSublayer(lensLayer)
    surface.layer?.addSublayer(gradientSurface)
    backdrop.isHidden = true
    host.sizingOptions = []
    host.wantsLayer = true
    host.layer?.backgroundColor = NSColor.clear.cgColor
    blurBackdrop.material = .hudWindow
    blurBackdrop.blendingMode = .behindWindow
    blurBackdrop.state = .active
    blurBackdrop.isHidden = true
    surface.addSubview(blurBackdrop)
    surface.addSubview(backdrop)
    surface.addSubview(host)
    addSubview(surface)
  }

  private func updateSurfaceAppearance() {
    appearance = NSAppearance(
      named: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        ? .accessibilityHighContrastDarkAqua : .darkAqua)
  }

  isolated deinit {
    if let accessibilityObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
    }
  }

  func applyAppearance(
    layout: IslandAppearanceLayout, glass: Bool, blur: Bool,
    opacity: Double, headerHeight: CGFloat, shape: IslandShape, gradientVisibility: Double
  ) {
    surfaceShape = shape
    appearanceLayout = layout
    usesGlass = glass
    usesBlur = blur
    backgroundOpacity = opacity
    self.gradientVisibility = gradientVisibility
    self.headerHeight = headerHeight
    if layout == .clearGlass, let screen = window?.screen {
      LockScreenGlassSource.shared.loadWallpaper(for: screen)
    }
    applySurface()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
  override var isFlipped: Bool { true }

  func move(to size: CGSize, expanded: Bool, animated: Bool) {
    widthSpring.target = size.width
    heightSpring.target = size.height
    cornerSpring.target = expanded ? 32 : 14
    expansionSpring.target = expanded ? 1 : 0
    if !animated {
      stopAnimating()
      widthSpring.finish()
      heightSpring.finish()
      cornerSpring.finish()
      expansionSpring.finish()
      applySurface()
      return
    }
    guard ticker == nil else { return }
    lastTick = CACurrentMediaTime()
    let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    ticker = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func stopAnimating() {
    ticker?.invalidate()
    ticker = nil
  }

  override func layout() {
    super.layout()
    applySurface()
  }

  func containsScreenPoint(_ point: NSPoint) -> Bool {
    guard let window else { return false }
    let local = convert(window.convertPoint(fromScreen: point), from: nil)
    let inSurface = CGPoint(
      x: local.x - surfaceRect.minX,
      y: local.y - surfaceRect.minY)
    return surfacePath.contains(inSurface)
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    let inSurface = CGPoint(
      x: local.x - surfaceRect.minX,
      y: local.y - surfaceRect.minY)
    let inside = surfacePath.contains(inSurface)
    #if DEBUG
      if NSApp.currentEvent?.type == .leftMouseDown {
        TransitionTiming.event("notch hit test inside=\(inside)")
      }
    #endif
    if !inside {
      guard let window else { return nil }
      let screenPoint = window.convertPoint(toScreen: convert(local, to: nil))
      return acceptsShelfApproach?(screenPoint) == true ? self : nil
    }
    return super.hitTest(point)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    draggingUpdated(sender)
  }

  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard sender.draggingSourceOperationMask.contains(.copy), let window else {
      exitFileDrag?()
      return []
    }
    let point = window.convertPoint(toScreen: sender.draggingLocation)
    return updateFileDrag?(point) == true ? .copy : []
  }

  override func draggingExited(_ sender: NSDraggingInfo?) {
    exitFileDrag?()
  }

  override func draggingEnded(_ sender: NSDraggingInfo) {
    exitFileDrag?()
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard draggingUpdated(sender) == .copy, let dropFiles else { return false }
    let urls = sender.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
    ) as? [URL] ?? []
    guard !urls.isEmpty else {
      exitFileDrag?()
      return false
    }
    dropFiles(urls)
    return true
  }

  private func tick() {
    let now = CACurrentMediaTime()
    let dt = max(0, now - lastTick)
    lastTick = now
    widthSpring.advance(by: dt)
    heightSpring.advance(by: dt)
    cornerSpring.advance(by: dt)
    expansionSpring.advance(by: dt)
    if widthSpring.settled && heightSpring.settled && cornerSpring.settled
      && expansionSpring.settled
    {
      widthSpring.finish()
      heightSpring.finish()
      cornerSpring.finish()
      expansionSpring.finish()
      stopAnimating()
    }
    applySurface()
  }

  private func applySurface() {
    let key = SurfaceRenderKey(bounds: bounds, width: widthSpring.value, height: heightSpring.value,
      corner: cornerSpring.value, expansion: expansionSpring.value, shape: surfaceShape,
      appearance: appearanceLayout, glass: usesGlass, blur: usesBlur, opacity: backgroundOpacity,
      gradient: gradientVisibility, header: headerHeight,
      reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    guard key != lastSurfaceKey else { return }
    lastSurfaceKey = key
    let size = CGSize(
      width: min(bounds.width, max(1, widthSpring.value)),
      height: min(bounds.height, max(1, heightSpring.value)))
    surfaceRect = CGRect(
      x: (bounds.width - size.width) / 2,
      y: 0, width: size.width, height: size.height)
    let radius = min(cornerSpring.value, size.height / 2, size.width / 2)
    surfacePath = IslandShapeGeometry.path(
      size: size, radius: radius,
      shape: surfaceShape, expansion: expansionSpring.value)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    surface.frame = surfaceRect
    host.frame = CGRect(origin: .zero, size: size)
    let whole = CGRect(origin: .zero, size: size)
    gradientSurface.frame = whole
    gradientSurface.isHidden = appearanceLayout != .softGradient
    lensLayer.isHidden = true
    if appearanceLayout == .softGradient {
      backdrop.isHidden = true
      blurBackdrop.isHidden = true
      surface.layer?.backgroundColor = NSColor.clear.cgColor
      // Fade black into the real desktop, rather than painting an opaque gray.
      let lowerAlpha = SoftGradientAppearance.bottomOpacity(
        visibility: gradientVisibility, expansion: expansionSpring.value,
        reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
      let headerStop = min(0.95, headerHeight / max(1, size.height))
      gradientSurface.locations = [0, NSNumber(value: Double(headerStop)), 1]
      gradientSurface.colors = [
        NSColor.black.cgColor,
        NSColor.black.cgColor, NSColor.black.withAlphaComponent(lowerAlpha).cgColor,
      ]
    } else if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
      backdrop.isHidden = true
      blurBackdrop.isHidden = true
      surface.layer?.backgroundColor = NSColor.black.cgColor
    } else if appearanceLayout == .clearGlass {
      // Black through the camera header, then the lock screen's clear-glass lens.
      backdrop.isHidden = true
      surface.layer?.backgroundColor = NSColor.clear.cgColor
      gradientSurface.isHidden = false
      let headerStop = min(0.95, headerHeight / max(1, size.height))
      gradientSurface.locations = [
        0, NSNumber(value: Double(headerStop)), NSNumber(value: Double(min(1, headerStop + 0.22))),
      ]
      gradientSurface.colors = [
        NSColor.black.cgColor, NSColor.black.cgColor,
        // Mostly transparent, as on the lock-screen card; the tint slider adds a little.
        NSColor.black.withAlphaComponent(0.04 + (backgroundOpacity - 0.35) * 0.15).cgColor,
      ]
      lensLayer.frame = whole
      lensLayer.isHidden = false
      // Without a wallpaper to refract, fall back to the system blur.
      blurBackdrop.isHidden = LockScreenGlassSource.shared.wallpaper != nil
      blurBackdrop.alphaValue = 1
      updateLens(size: size)
    } else {
      backdrop.frame = whole
      backdrop.isHidden = !usesGlass
      backdrop.alphaValue = backgroundOpacity
      blurBackdrop.isHidden = usesGlass || !usesBlur
      blurBackdrop.alphaValue = backgroundOpacity
      surface.layer?.backgroundColor =
        NSColor.black.withAlphaComponent(
          (usesGlass || usesBlur) ? max(0.1, backgroundOpacity * 0.18) : backgroundOpacity
        ).cgColor
      if #available(macOS 26.0, *), let glass = backdrop as? NSGlassEffectView {
        glass.cornerRadius = 0
        glass.tintColor = nil
      } else {
        backdrop.layer?.cornerRadius = 0
      }
    }
    blurBackdrop.frame = CGRect(origin: .zero, size: size)
    surfaceMask.frame = CGRect(origin: .zero, size: size)
    surfaceMask.path = surfacePath
    CATransaction.commit()
    regionChanged?()
  }

  /// Refracts the wallpaper behind the expanded island, as the lock-screen
  /// card does. Rendered once the island settles; the layer stretches the last
  /// image while it animates.
  /// The wallpaper loads asynchronously; redraw the surface once it arrives so the
  /// lens replaces the blur fallback.
  private func observeWallpaper() {
    withObservationTracking {
      _ = LockScreenGlassSource.shared.wallpaper
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.lastSurfaceKey = nil
        self.applySurface()
        self.observeWallpaper()
      }
    }
  }

  private func updateLens(size: CGSize) {
    guard expansionSpring.value > 0.99, let window, let screen = window.screen else { return }
    let source = LockScreenGlassSource.shared
    source.loadWallpaper(for: screen)
    guard let wallpaper = source.wallpaper else { return }
    let rect = window.convertToScreen(surface.convert(CGRect(origin: .zero, size: size), to: nil))
      .integral
    let key = "\(ObjectIdentifier(wallpaper))|\(rect)"
    guard key != lensKey else { return }
    lensKey = key
    let scale = screen.backingScaleFactor, frame = screen.frame
    let pixels = CGSize(width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
    lensTask?.cancel()
    lensTask = Task { [weak self] in
      let image = await Task.detached(priority: .userInitiated) {
        LockScreenRippleField.refract(wallpaper, card: rect, screen: frame, pixels: pixels)
      }.value
      guard !Task.isCancelled, let self, let image else { return }
      self.lensLayer.contents = image
    }
  }
}
