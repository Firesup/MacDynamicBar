import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import SwiftUI

/// What the lock-screen card sits in front of. Minnow cannot capture the lock
/// screen, but it knows the content: its own album backdrop while expanded,
/// otherwise the desktop wallpaper, which the lock screen also displays.
@MainActor @Observable
final class LockScreenGlassSource {
  static let shared = LockScreenGlassSource()

  /// The rendered album backdrop while it is on screen.
  var backdrop: CGImage?
  private(set) var wallpaper: CGImage?
  private var wallpaperURL: URL?

  var current: CGImage? { backdrop ?? wallpaper }

  func loadWallpaper(for screen: NSScreen) {
    guard let url = NSWorkspace.shared.desktopImageURL(for: screen), url != wallpaperURL else { return }
    wallpaperURL = url
    Task.detached(priority: .utility) {
      // Keep the decoded copy small: the card only shows a refracted crop of it.
      guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: 2560,
          kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
      else { return }
      await MainActor.run { [weak self] in
        if self?.wallpaperURL == url { self?.wallpaper = image }
      }
    }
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

/// Clear glass with an irregular rippled surface: the content behind the card is
/// refracted through a wavy height field, then lit from the upper left.
struct LockScreenRippleGlass: View {
  var cornerRadius: CGFloat = 26
  @State private var placement: (rect: CGRect, screen: CGRect, scale: CGFloat)?
  @State private var refracted: (key: String, image: CGImage)?
  @State private var shading: (size: CGSize, image: CGImage)?
  private let source = LockScreenGlassSource.shared

  var body: some View {
    GeometryReader { geometry in
      ZStack {
        if let refracted {
          Image(decorative: refracted.image, scale: placement?.scale ?? 2)
            .resizable()
            .frame(width: geometry.size.width, height: geometry.size.height)
          // Dims the refracted scene enough for white text, as in the reference.
          Color.black.opacity(0.12)
        }
        if let shading {
          Image(decorative: shading.image, scale: placement?.scale ?? 2)
            .resizable()
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .task(id: renderKey(size: geometry.size)) { await render(size: geometry.size) }
    }
    .overlay {
      // Bright upper-left rim fading around the edge, as on thick glass.
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .strokeBorder(LinearGradient(
          colors: [.white.opacity(0.42), .white.opacity(0.08), .white.opacity(0.22)],
          startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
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
    if shading?.size != pixels {
      let maps = await Task.detached(priority: .utility) {
        LockScreenRippleField.shared(size: pixels)
      }.value
      guard !Task.isCancelled else { return }
      shading = maps.map { (pixels, $0.shading) }
    }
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

/// A deterministic wavy height field, rendered once per card size into a
/// displacement map (for refraction) and a lighting overlay (for highlights).
enum LockScreenRippleField {
  struct Maps: @unchecked Sendable {
    let displacement: CGImage
    let shading: CGImage
  }

  private static let context = CIContext()
  nonisolated(unsafe) private static var cache: (CGSize, Maps)?
  private static let lock = NSLock()

  nonisolated static func shared(size: CGSize) -> Maps? {
    lock.lock()
    defer { lock.unlock() }
    if let cache, cache.0 == size { return cache.1 }
    guard let maps = make(size: size) else { return nil }
    cache = (size, maps)
    return maps
  }

  /// Height in -1...1 at a point in pixels. Fine diagonal crests roughly every
  /// 26 px (13 pt at 2x), gently warped by slower waves so they meander.
  nonisolated static func height(_ x: Double, _ y: Double) -> Double {
    let warp = 0.5 * sin(y / 71 + x / 173) + 0.3 * sin(x / 41 - y / 97)
    let t = (x * 0.85 + y * 0.52) / 26 + warp
    return sin(2 * .pi * t) * (0.8 + 0.2 * sin(x / 97 + 1.3))
  }

  nonisolated private static func make(size: CGSize) -> Maps? {
    let width = Int(size.width), height = Int(size.height)
    guard width > 0, height > 0 else { return nil }
    var displacement = [UInt8](repeating: 0, count: width * height * 4)
    var shading = [UInt8](repeating: 0, count: width * height * 4)
    let light = (x: -0.6, y: -0.8)
    for row in 0..<height {
      for column in 0..<width {
        let x = Double(column), y = Double(row)
        let dx = (Self.height(x + 1, y) - Self.height(x - 1, y)) / 2
        let dy = (Self.height(x, y + 1) - Self.height(x, y - 1)) / 2
        let index = (row * width + column) * 4
        displacement[index] = UInt8(max(0, min(255, 127.5 + dx * 400)))
        displacement[index + 1] = UInt8(max(0, min(255, 127.5 + dy * 400)))
        displacement[index + 2] = 128
        displacement[index + 3] = 255
        // Only facets facing the light almost squarely catch a highlight, which
        // keeps the highlights to thin lines along each crest.
        let lit = max(-1, min(1, (dx * light.x + dy * light.y) / 0.24))
        // Highlights strongest toward the upper left, as in the reference.
        let falloff = 1 - 0.6 * (x / Double(width) + y / Double(height)) / 2
        if lit > 0 {
          let alpha = pow(lit, 5) * 0.24 * falloff
          let value = UInt8(255 * alpha)
          shading[index] = value; shading[index + 1] = value; shading[index + 2] = value
          shading[index + 3] = value
        } else {
          shading[index + 3] = UInt8(255 * pow(-lit, 5) * 0.14 * falloff)
        }
      }
    }
    func image(_ bytes: [UInt8]) -> CGImage? {
      guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
      return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                     bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                     provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
    guard let displacementImage = image(displacement), let shadingImage = image(shading) else { return nil }
    return Maps(displacement: displacementImage, shading: shadingImage)
  }

  /// Crops `behind` (aspect-filled to the screen, as the lock screen shows it)
  /// to the card's rectangle and refracts it through the ripple field.
  nonisolated static func refract(_ behind: CGImage, card: CGRect, screen: CGRect, pixels: CGSize) -> CGImage? {
    guard let maps = shared(size: pixels) else { return nil }
    let source = CIImage(cgImage: behind)
    let fill = max(screen.width / source.extent.width, screen.height / source.extent.height)
    let filled = source.transformed(by: CGAffineTransform(scaleX: fill, y: fill)
      .concatenating(CGAffineTransform(
        translationX: (screen.width - source.extent.width * fill) / 2,
        y: (screen.height - source.extent.height * fill) / 2)))
    // Screen-relative, bottom-left origin, matching Core Image.
    let local = card.offsetBy(dx: -screen.minX, dy: -screen.minY)
    let toPixels = pixels.width / max(1, local.width)
    let cropped = filled
      .transformed(by: CGAffineTransform(translationX: -local.minX, y: -local.minY)
        .concatenating(CGAffineTransform(scaleX: toPixels, y: toPixels)))
    let extent = CGRect(origin: .zero, size: pixels)
    // Core Image's y axis is flipped relative to the map's rows; flip the map to match.
    let map = CIImage(cgImage: maps.displacement)
      .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -pixels.height))
    let distortion = CIFilter.displacementDistortion()
    distortion.inputImage = cropped.clampedToExtent()
    distortion.displacementImage = map
    distortion.scale = Float(pixels.height * 0.07)
    let soften = CIFilter.gaussianBlur()
    soften.inputImage = distortion.outputImage
    soften.radius = Float(pixels.height / 260)
    let tone = CIFilter.colorControls()
    tone.inputImage = soften.outputImage?.cropped(to: extent)
    tone.brightness = -0.05
    tone.saturation = 1.05
    guard let output = tone.outputImage else { return nil }
    return context.createCGImage(output, from: extent)
  }
}
