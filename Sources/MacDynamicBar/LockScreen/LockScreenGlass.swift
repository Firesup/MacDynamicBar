import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import os
import ScreenCaptureKit
import SwiftUI

/// What the lock-screen card sits in front of. Minnow cannot capture the lock
/// screen, but it knows the content: its own album backdrop while expanded,
/// otherwise the desktop wallpaper, which the lock screen also displays,
/// captured while it is still on screen.
@MainActor @Observable
final class LockScreenGlassSource {
  static let shared = LockScreenGlassSource()

  /// While the album backdrop is up, the lens refracts a snapshot of it
  /// instead of the wallpaper it covers.
  var expanded = false { didSet { if !expanded { backdrop = nil } } }
  var backdrop: CGImage?
  private(set) var wallpaper: CGImage?
  private var wallpaperURL: URL?
  private var screen: NSScreen?
  private var generation = 0
  private var poll: Timer?

  var current: CGImage? { expanded ? backdrop : wallpaper }
  /// No wallpaper could be captured or read: the card paints a cover-based fallback.
  var missing: Bool { !expanded && wallpaper == nil }

  /// Called on every card placement; loads once per wallpaper, then a minute
  /// poll follows rotating wallpapers (their URL changes on each rotation).
  func loadWallpaper(for screen: NSScreen) {
    self.screen = screen
    if poll == nil {
      poll = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
        MainActor.assumeIsolated { LockScreenGlassSource.shared.refreshIfChanged() }
      }
    }
    refreshIfChanged()
  }

  private func refreshIfChanged() {
    guard let screen, NSWorkspace.shared.desktopImageURL(for: screen) != wallpaperURL || wallpaper == nil
    else { return }
    refresh()
  }

  /// Recaptures now: on lock, since dynamic and rotating wallpapers can change
  /// what is shown without changing the file.
  func refresh() {
    guard let screen else { return }
    let url = NSWorkspace.shared.desktopImageURL(for: screen)
    let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    wallpaperURL = url
    generation += 1
    let generation = generation
    Task.detached(priority: .utility) {
      // The captured picture is exactly what is displayed, whatever its format or
      // whether its file still exists; the file is the fallback without permission.
      var image: CGImage? = nil
      if let display { image = await Self.capture(display: display) }
      if image == nil, let url { image = Self.decode(url) }
      if image == nil {
        Logger(subsystem: "com.minnow.MacDynamicBar", category: "LockScreen")
          .error("wallpaper unavailable for glass: \(url?.lastPathComponent ?? "no url", privacy: .public)")
      }
      await MainActor.run { [weak self] in
        // A failed attempt keeps the last good picture rather than blanking the card.
        guard let self, self.generation == generation, let image else { return }
        self.wallpaper = image
      }
    }
  }

  nonisolated private static func decode(_ url: URL) -> CGImage? {
    // Keep the decoded copy small: the card only shows a refracted crop of it.
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: 2560,
      kCGImageSourceCreateThumbnailWithTransform: true,
    ] as CFDictionary)
  }

  /// Captures only the desktop-picture windows of a display, never app windows.
  /// Uses the Screen Recording access Minnow already asks for audio levels;
  /// never prompts for it.
  nonisolated private static func capture(display id: CGDirectDisplayID) async -> CGImage? {
    guard CGPreflightScreenCaptureAccess(),
      let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
      let display = content.displays.first(where: { $0.displayID == id })
    else { return nil }
    let desktopLevel = Int(CGWindowLevelForKey(.desktopWindow))
    let walls = content.windows.filter {
      $0.windowLayer == desktopLevel && $0.frame.intersects(display.frame)
    }
    guard !walls.isEmpty else { return nil }
    let config = SCStreamConfiguration()
    let scale = min(2, 2560 / Double(max(1, display.width)))
    config.width = Int(Double(display.width) * scale)
    config.height = Int(Double(display.height) * scale)
    config.showsCursor = false
    return try? await SCScreenshotManager.captureImage(
      contentFilter: SCContentFilter(display: display, including: walls), configuration: config)
  }
}

/// Reports the hosting view's rectangle in screen coordinates (bottom-left
/// origin) along with its screen, so the glass can crop what is behind it.
struct LockScreenScreenFrameReader: NSViewRepresentable {
  let onChange: (CGRect, NSScreen) -> Void

  func makeNSView(context: Context) -> ReaderView {
    let view = ReaderView()
    view.onChange = onChange
    return view
  }

  func updateNSView(_ view: ReaderView, context: Context) {
    view.onChange = onChange
    view.report()
  }

  final class ReaderView: NSView {
    var onChange: ((CGRect, NSScreen) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var last: CGRect?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      observers.forEach(NotificationCenter.default.removeObserver)
      observers = []
      guard let window else { return }
      for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                   NSWindow.didChangeScreenNotification] {
        observers.append(NotificationCenter.default.addObserver(
          forName: name, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.report() }
          })
      }
      report()
    }

    override func layout() {
      super.layout()
      report()
    }

    func report() {
      guard let window, let screen = window.screen else { return }
      let rect = window.convertToScreen(convert(bounds, to: nil)).integral
      guard rect != last, !rect.isEmpty else { return }
      last = rect
      let onChange = onChange
      DispatchQueue.main.async { onChange?(rect, screen) }
    }
    // Observers are removed when the view leaves its window (viewDidMoveToWindow
    // with a nil window); their closures capture the view weakly.
  }
}

/// Clear glass as a thick lens: the scene behind the card, magnified and sharp,
/// bent strongly along a bevel at the card's edges, as in the reference.
struct LockScreenRippleGlass: View {
  var cornerRadius: CGFloat = 26
  @State private var placement: (rect: CGRect, screen: CGRect, scale: CGFloat)?
  @State private var refracted: (key: String, image: CGImage)?
  private let source = LockScreenGlassSource.shared

  var body: some View {
    GeometryReader { geometry in
      ZStack {
        if let refracted {
          Image(decorative: refracted.image, scale: placement?.scale ?? 2)
            .resizable()
            .frame(width: geometry.size.width, height: geometry.size.height)
            // Crossfade each new refraction (resize, expand, collapse) instead of snapping.
            .id(refracted.key)
            .transition(.opacity)
          // Dims the refracted scene enough for white text, as in the reference.
          Color.black.opacity(0.06)
        }
      }
      .animation(.easeInOut(duration: 0.35), value: refracted?.key)
      .task(id: renderKey(size: geometry.size)) { await render(size: geometry.size) }
    }
    .overlay {
      // Light caught inside the bevel, strongest at the upper left.
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .strokeBorder(LinearGradient(
          colors: [.white.opacity(0.16), .white.opacity(0.03), .white.opacity(0.08)],
          startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 10)
        .blur(radius: 6)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
    .overlay {
      // Bright upper-left rim fading around the edge, as on thick glass.
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .strokeBorder(LinearGradient(
          colors: [.white.opacity(0.5), .white.opacity(0.06), .white.opacity(0.18)],
          startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.5)
    }
    .background {
      LockScreenScreenFrameReader { rect, screen in
        placement = (rect, screen.frame, screen.backingScaleFactor)
        source.loadWallpaper(for: screen)
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func renderKey(size: CGSize) -> String {
    let image = source.current.map { "\(ObjectIdentifier($0))" } ?? "none"
    let rect = placement.map { "\($0.rect)" } ?? "unplaced"
    return "\(image)|\(rect)|\(Int(size.width))x\(Int(size.height))"
  }

  private func render(size: CGSize) async {
    guard size.width > 1, size.height > 1 else { return }
    let scale = placement?.scale ?? 2
    let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    let key = renderKey(size: size)
    guard let placement, let behind = source.current else {
      refracted = nil
      return
    }
    let image = await Task.detached(priority: .utility) {
      LockScreenRippleField.refract(behind, card: placement.rect, screen: placement.screen, pixels: pixels)
    }.value
    guard !Task.isCancelled, let image else { return }
    refracted = (key, image)
  }
}

/// A deterministic edge-ripple height field, rendered once per card size into a
/// displacement map for the refraction.
enum LockScreenRippleField {
  private static let context = CIContext()
  nonisolated(unsafe) private static var cache: (CGSize, CGImage)?
  private static let lock = NSLock()

  nonisolated static func displacement(size: CGSize) -> CGImage? {
    lock.lock()
    defer { lock.unlock() }
    if let cache, cache.0 == size { return cache.1 }
    guard let map = make(size: size) else { return nil }
    cache = (size, map)
    return map
  }

  /// Height at a pixel: a rounded bevel that rises over the outer ~30 pt (at 2x)
  /// of the card, so light bends most at the edges and the middle stays flat.
  nonisolated static func height(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Double {
    exp(-max(0, min(x, y, w - x, h - y)) / 60)
  }

  nonisolated private static func make(size: CGSize) -> CGImage? {
    let width = Int(size.width), height = Int(size.height)
    guard width > 0, height > 0 else { return nil }
    let w = Double(width), h = Double(height)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for row in 0..<height {
      for column in 0..<width {
        let x = Double(column), y = Double(row)
        let dx = (Self.height(x + 1, y, w, h) - Self.height(x - 1, y, w, h)) / 2
        let dy = (Self.height(x, y + 1, w, h) - Self.height(x, y - 1, w, h)) / 2
        let index = (row * width + column) * 4
        bytes[index] = UInt8(max(0, min(255, 127.5 + dx * 6000)))
        bytes[index + 1] = UInt8(max(0, min(255, 127.5 + dy * 6000)))
        bytes[index + 2] = 128
        bytes[index + 3] = 255
      }
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// Crops `behind` (aspect-filled to the screen, as the lock screen shows it)
  /// to the card's rectangle and refracts it through the ripple field.
  nonisolated static func refract(_ behind: CGImage, card: CGRect, screen: CGRect, pixels: CGSize) -> CGImage? {
    guard let displacement = displacement(size: pixels) else { return nil }
    let source = CIImage(cgImage: behind)
    let fill = max(screen.width / source.extent.width, screen.height / source.extent.height)
    let filled = source.transformed(by: CGAffineTransform(scaleX: fill, y: fill)
      .concatenating(CGAffineTransform(
        translationX: (screen.width - source.extent.width * fill) / 2,
        y: (screen.height - source.extent.height * fill) / 2)))
    // Screen-relative, bottom-left origin, matching Core Image.
    let local = card.offsetBy(dx: -screen.minX, dy: -screen.minY)
    // Magnify about the card's centre, like looking through a thick lens.
    let magnification = 1.4
    let toPixels = pixels.width / max(1, local.width) * magnification
    let cropped = filled
      .transformed(by: CGAffineTransform(translationX: -local.midX, y: -local.midY)
        .concatenating(CGAffineTransform(scaleX: toPixels, y: toPixels))
        .concatenating(CGAffineTransform(translationX: pixels.width / 2, y: pixels.height / 2)))
    let extent = CGRect(origin: .zero, size: pixels)
    // Core Image's y axis is flipped relative to the map's rows; flip the map to match.
    let map = CIImage(cgImage: displacement)
      .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -pixels.height))
    let distortion = CIFilter.displacementDistortion()
    distortion.inputImage = cropped.clampedToExtent()
    distortion.displacementImage = map
    distortion.scale = Float(pixels.height * 0.28)
    let soften = CIFilter.gaussianBlur()
    soften.inputImage = distortion.outputImage
    // Barely softened: the reference lens stays sharp.
    soften.radius = 0.6
    // No brightness offset here: Core Image works in linear light, where a small
    // subtraction crushes a dark wallpaper to black. The view dims instead.
    guard let output = soften.outputImage?.cropped(to: extent) else { return nil }
    return context.createCGImage(output, from: extent)
  }
}
