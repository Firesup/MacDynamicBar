import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Quartz lists windows front to back, but can omit protected lock-screen windows.
/// Require the native login window to be present before placing any opaque backdrop.
@MainActor
struct LockScreenNativeForeground {
  private static let foregroundOwners: Set<String> = [
    "loginwindow", "controlcenter", "control center", "systemuiserver", "notificationcenter",
  ]

  let lowestLevel: Int
  let backgroundWindow: CGWindowID?
  private let windows: [(owner: String, id: CGWindowID, level: Int)]
  var ids: Set<CGWindowID> { Set(windows.map(\.id)) }

  static func on(_ screen: NSScreen) -> Self? {
    guard let display = MinnowDisplay.from(screen)?.nativeID,
      let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
        as? [[String: Any]] else { return nil }
    let displayBounds = CGDisplayBounds(display)
    let foreground = windows.compactMap { window -> (owner: String, id: CGWindowID, level: Int)? in
      guard let owner = (window[kCGWindowOwnerName as String] as? String)?.lowercased(),
        foregroundOwners.contains(owner),
        let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
        let level = (window[kCGWindowLayer as String] as? NSNumber)?.intValue, level > 0,
        let bounds = window[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
        !frame.isEmpty, frame.intersects(displayBounds)
      else { return nil }
      return (owner, id, level)
    }
    guard foreground.contains(where: { $0.owner == "loginwindow" }),
      let level = foreground.map(\.level).min() else { return nil }
    // Some systems composite the wallpaper in a full-display loginwindow panel.
    // Only use it as a lower anchor when a separate higher login panel exists.
    let login = foreground.filter { $0.owner == "loginwindow" }
    let lower = login.last
    let hasUpper = lower.map { base in login.contains { $0.level > base.level + 1 } } ?? false
    let coversDisplay = windows.contains { row in
      guard let lower, (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value == lower.id,
        let bounds = row[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
      return rect.insetBy(dx: -1, dy: -1).contains(displayBounds)
    }
    let background = hasUpper && coversDisplay ? lower?.id : nil
    let controls = foreground.filter { $0.id != background }
    return Self(lowestLevel: controls.map(\.level).min() ?? level,
                backgroundWindow: background, windows: controls)
  }

  /// Use one front-to-back snapshot so an off-space window cannot pass verification.
  func bracketsBackdrop(_ backdrop: Int, card: Int, screen: NSScreen) -> Bool {
    guard let display = MinnowDisplay.from(screen)?.nativeID,
      let stack = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
        as? [[String: Any]] else { return false }
    let orderedIDs = stack.map { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue }
    guard let index = orderedIDs.firstIndex(of: backdrop) else { return false }
    let above = Set(orderedIDs.prefix(index).compactMap { $0 })
    guard above.contains(card), ids.allSatisfy({ above.contains(Int($0)) }) else { return false }
    if let backgroundWindow {
      return orderedIDs.dropFirst(index + 1).contains(Int(backgroundWindow))
    }
    let bounds = CGDisplayBounds(display)
    return stack.dropFirst(index + 1).contains { window in
      guard let owner = window[kCGWindowOwnerName as String] as? String,
        owner.lowercased().hasPrefix("wallpaper"),
        let rect = window[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: rect as CFDictionary)
      else { return false }
      return frame.intersects(bounds)
    }
  }

  static func windowIDsAbove(_ window: Int) -> Set<CGWindowID>? {
    guard let id = CGWindowID(exactly: window), id != kCGNullWindowID,
      let windows = CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, id)
        as? [[String: Any]] else { return nil }
    return Set(windows.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
  }

  #if DEBUG
  var candidateDescription: String {
    windows.map { "\($0.owner)#\($0.id):L\($0.level)" }.joined(separator: ",")
  }

  static func stackDescription(backdrop: Int, card: Int?, screen: NSScreen?) -> String {
    guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
      as? [[String: Any]] else { return "unavailable" }
    let displayBounds = screen.flatMap(MinnowDisplay.from).map { CGDisplayBounds($0.nativeID) }
    let rows = windows.enumerated().compactMap { (index, window) -> String? in
      guard let id = (window[kCGWindowNumber as String] as? NSNumber)?.intValue,
        let level = (window[kCGWindowLayer as String] as? NSNumber)?.intValue else { return nil }
      let owner = (window[kCGWindowOwnerName as String] as? String ?? "").lowercased()
      let label: String
      if id == backdrop {
        label = "backdrop"
      } else if id == card {
        label = "card"
      } else if foregroundOwners.contains(owner) || owner.hasPrefix("wallpaper")
                  || owner == "window server" {
        if let displayBounds, let bounds = window[kCGWindowBounds as String] as? NSDictionary,
          let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
          !frame.intersects(displayBounds) { return nil }
        label = owner
      } else {
        return nil
      }
      return "\(index):\(label)#\(id):L\(level)"
    }
    return rows.prefix(24).joined(separator: ",")
  }
  #endif
}

/// A small, deterministic palette resolved only when the selected cover changes.
@MainActor
struct LockScreenAlbumPalette {
  struct Sample {
    let red: Double
    let green: Double
    let blue: Double

    var luminance: Double { red * 0.2126 + green * 0.7152 + blue * 0.0722 }
    var chroma: Double { max(red, green, blue) - min(red, green, blue) }
    var color: Color { Color(red: red, green: green, blue: blue) }
    func scaled(_ factor: Double) -> Sample {
      Sample(red: red * factor, green: green * factor, blue: blue * factor)
    }
  }

  let dark: Sample
  let midtone: Sample
  let accent: Sample

  static let fallback = LockScreenAlbumPalette(
    dark: Sample(red: 0.035, green: 0.035, blue: 0.045),
    midtone: Sample(red: 0.16, green: 0.16, blue: 0.18),
    accent: Sample(red: 0.28, green: 0.28, blue: 0.30))

  static func extract(from image: CGImage) -> Self {
    let side = 32
    var bytes = [UInt8](repeating: 0, count: side * side * 4)
    let rendered = bytes.withUnsafeMutableBytes { pixels -> Bool in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
          data: pixels.baseAddress, width: side, height: side, bitsPerComponent: 8,
          bytesPerRow: side * 4, space: space,
          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
      return true
    }
    guard rendered else { return fallback }

    // Quantized groups keep isolated logos from displacing substantial album colours.
    var groups: [Int: (red: Double, green: Double, blue: Double, count: Int)] = [:]
    for offset in stride(from: 0, to: bytes.count, by: 4) {
      let alpha = Double(bytes[offset + 3])
      guard alpha >= 128 else { continue }
      let red = min(1, Double(bytes[offset]) / alpha)
      let green = min(1, Double(bytes[offset + 1]) / alpha)
      let blue = min(1, Double(bytes[offset + 2]) / alpha)
      let key = Int(red * 7) * 64 + Int(green * 7) * 8 + Int(blue * 7)
      let group = groups[key, default: (0, 0, 0, 0)]
      groups[key] = (group.red + red, group.green + green, group.blue + blue, group.count + 1)
    }
    let total = groups.values.reduce(0) { $0 + $1.count }
    guard total > 0 else { return fallback }
    let populated = groups.sorted { $0.key < $1.key }.filter {
      $0.value.count >= max(2, Int(Double(total) * 0.015))
    }.map { entry in
      let group = entry.value
      let count = Double(group.count)
      return (sample: Sample(red: group.red / count, green: group.green / count,
                             blue: group.blue / count), count: count)
    }
    guard let dominant = populated.max(by: { $0.count < $1.count }),
      let vivid = populated.max(by: {
        $0.count * (0.15 + $0.sample.chroma * 3)
          < $1.count * (0.15 + $1.sample.chroma * 3)
      }) else { return fallback }
    let accent = vivid.sample.scaled(0.86)
    let midtone = dominant.sample.luminance < 0.06
      ? accent.scaled(0.55) : dominant.sample.scaled(0.65)
    let shadow = populated.min { $0.sample.luminance < $1.sample.luminance }!.sample
    let dark = shadow.luminance < 0.12 ? shadow.scaled(0.65) : midtone.scaled(0.18)
    return Self(dark: dark, midtone: midtone, accent: accent)
  }
}

/// Render from the cover pixels once per artwork update, outside the playback timeline.
struct LockScreenArtworkBackdrop: View {
  private let artwork: CGImage?
  private let identity: ObjectIdentifier
  private let palette: LockScreenAlbumPalette
  private let meshColors: [Color]
  @State private var rendered: (identity: ObjectIdentifier, image: CGImage)?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// macOS hides the avatar and password field when the lock screen is idle, so
  /// the backdrop covers everything until a key press or pointer movement.
  @State private var showsLogin = false

  init(artwork: NSImage) {
    identity = ObjectIdentifier(artwork)
    let bitmap = LockScreenArtwork.bestBitmap(artwork)
    self.artwork = bitmap
    palette = bitmap.map(LockScreenAlbumPalette.extract) ?? .fallback
    if #available(macOS 15, *) {
      meshColors = bitmap.map(LockScreenCoverMesh.colors) ?? []
    } else {
      meshColors = []
    }
  }

  var body: some View {
    GeometryReader { geometry in
      ZStack {
        palette.dark.color
        if #available(macOS 15, *), meshColors.count == 12 {
          TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { context in
            LockScreenCoverMesh(colors: meshColors, time: context.date.timeIntervalSinceReferenceDate)
          }
          // A new track's colours blend in rather than snapping.
          .animation(.easeInOut(duration: 1), value: meshColors)
        } else if let rendered, rendered.identity == identity {
          Image(decorative: rendered.image, scale: 1)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
      }
      // The backdrop covers loginwindow, so a feathered opening over the
      // authentication cluster keeps the native avatar, prompt and password visible.
      .mask {
        ZStack {
          Rectangle()
          // Tight openings around each native element. loginwindow lays them out
          // at fixed point sizes from the bottom edge (measured on a 1470 x 956 pt
          // display): avatar, name/password field (with help button), prompt.
          let midX = geometry.size.width / 2, bottom = geometry.size.height
          ZStack {
            Circle().frame(width: 58, height: 58).position(x: midX, y: bottom - 141)
            Capsule().frame(width: 214, height: 34).position(x: midX + 8, y: bottom - 91)
            Capsule().frame(width: 182, height: 22).position(x: midX, y: bottom - 62)
          }
          .blur(radius: 8)
          .opacity(showsLogin ? 1 : 0)
          .blendMode(.destinationOut)
        }
        .compositingGroup()
      }
      .overlay { LockScreenClock(size: geometry.size) }
    }
    .ignoresSafeArea()
    .accessibilityHidden(true)
    .allowsHitTesting(false)
    .task {
      while !Task.isCancelled {
        // Any HID input in the last 3 s: the native login UI is showing.
        let idle = CGEventSource.secondsSinceLastEventType(
          .hidSystemState, eventType: CGEventType(rawValue: ~0)!)
        if (idle < 3) != showsLogin {
          withAnimation(.easeInOut(duration: 0.35)) { showsLogin = idle < 3 }
        }
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
    .task(id: identity) {
      LockScreenGlassSource.shared.expanded = true
      if #available(macOS 15, *), meshColors.count == 12 {
        // The card's clear-glass lens refracts a snapshot of the mesh; refresh it
        // every 2 s so it keeps up with the slow drift.
        let size = NSScreen.main?.frame.size ?? CGSize(width: 1470, height: 956)
        while !Task.isCancelled {
          let snapshot = ZStack {
            palette.dark.color
            LockScreenCoverMesh(colors: meshColors, time: Date.now.timeIntervalSinceReferenceDate)
          }.frame(width: size.width, height: size.height)
          LockScreenGlassSource.shared.backdrop = ImageRenderer(content: snapshot).cgImage
          if reduceMotion { return }
          try? await Task.sleep(for: .seconds(2))
        }
        return
      }
      guard let artwork, rendered?.identity != identity else { return }
      let frame = NSScreen.main?.frame.size ?? CGSize(width: 16, height: 10)
      let aspect = frame.width / max(1, frame.height)
      let image = await Task.detached(priority: .utility) {
        LockScreenCoverBlur.backdrop(artwork, aspect: aspect)
      }.value
      guard !Task.isCancelled, let image else { return }
      rendered = (identity, image)
      LockScreenGlassSource.shared.backdrop = image
    }
  }
}

/// Stands in for the native clock, which the backdrop covers. Metrics were
/// measured from a macOS 26 lock-screen capture (1470 x 956 pt display) and
/// scale with screen height.
struct LockScreenClock: View {
  let size: CGSize
  /// Fixed time for visual comparison renders; nil follows the clock.
  var now: Date? = nil

  var body: some View {
    TimelineView(.everyMinute) { context in
      ZStack {
        Text(Self.date(now ?? context.date))
          .font(.system(size: size.height * 0.027, weight: .semibold))
          .foregroundStyle(.white.opacity(0.7))
          .position(x: size.width / 2, y: size.height * 0.108)
        // The native time is translucent glass that takes on the colour behind
        // it; plus-lighter over the blurred cover approximates that tint.
        Text(Self.time(now ?? context.date))
          // 96 pt digits on a 956 pt display; digit height is 0.729 of the size.
          .font(Self.timeFont(size: size.height * 0.138))
          // Translucent glass digits that let the colour behind tint them.
          .foregroundStyle(LinearGradient(
            colors: [.white.opacity(0.66), .white.opacity(0.56)],
            startPoint: .top, endPoint: .bottom))
          .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
          .position(x: size.width / 2, y: size.height * 0.188)
      }
      .frame(width: size.width, height: size.height)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// The default macOS 26 lock-screen clock face: the system's private
  /// ".SF Soft Numeric" variable font, widened and weighted to match.
  private static let softNumeric: CTFontDescriptor? = {
    let url = URL(fileURLWithPath: "/System/Library/Fonts/ADTNumeric.ttc")
    let all = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []
    guard let base = all.first(where: {
      CTFontCopyFamilyName(CTFontCreateWithFontDescriptor($0, 12, nil)) as String == ".SF Soft Numeric"
    }) else { return nil }
    // Axis tags: 'wght' 1...1000, 'wdth' 30...150, 'SOFT' 0...100.
    let axes: [UInt32: Double] = [0x7767_6874: 640, 0x7764_7468: 101, 0x534F_4654: 70]
    return CTFontDescriptorCreateCopyWithAttributes(
      base, [kCTFontVariationAttribute: axes as NSDictionary] as CFDictionary)
  }()

  static func timeFont(size: CGFloat) -> Font {
    guard let softNumeric else { return .system(size: size, weight: .semibold, design: .rounded) }
    return Font(CTFontCreateWithFontDescriptor(softNumeric, size, nil))
  }

  /// "Mon Dec 14": the native lock screen's abbreviated form, without commas.
  static func date(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.setLocalizedDateFormatFromTemplate("EEEMMMd")
    return formatter.string(from: date).replacingOccurrences(of: ",", with: "")
  }

  /// Follows the user's 12/24-hour setting and omits the AM/PM marker, as the native clock does.
  static func time(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.setLocalizedDateFormatFromTemplate("jmm")
    formatter.dateFormat = formatter.dateFormat
      .replacingOccurrences(of: "a", with: "").trimmingCharacters(in: .whitespaces)
    return formatter.string(from: date)
  }
}

/// The expanded-artwork field in the style of Apple's Now Playing tint: no
/// image detail, just the cover's own colours by region on a 4 x 3 mesh, toned
/// darker for legibility, with interior points drifting slowly.
@available(macOS 15, *)
struct LockScreenCoverMesh: View {
  let colors: [Color]
  let time: TimeInterval

  var body: some View {
    MeshGradient(width: 4, height: 3, points: points, colors: colors, smoothsColors: true)
      // Darkened edges, as in the references.
      .overlay(RadialGradient(colors: [.clear, .black.opacity(0.35)],
                              center: .center, startRadius: 200, endRadius: 1100))
  }

  private var points: [SIMD2<Float>] {
    (0..<3).flatMap { row in
      (0..<4).map { column in
        var x = Double(column) / 3, y = Double(row) / 2
        if column == 1 || column == 2 { x += 0.06 * sin(time * 0.17 + Double(row) * 1.7 + Double(column)) }
        if row == 1 { y += 0.08 * sin(time * 0.13 + Double(column) * 2.1) }
        return SIMD2(Float(x), Float(y))
      }
    }
  }

  /// Average colour of each cell of a 4 x 3 grid over the cover, row-major from
  /// the top, toned to the dark, moderately saturated range of the references.
  nonisolated static func colors(_ artwork: CGImage) -> [Color] {
    let (w, h) = (32, 24)
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    guard let context = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return [] }
    context.interpolationQuality = .high
    context.draw(artwork, in: CGRect(x: 0, y: 0, width: w, height: h))
    let cells = (0..<3).flatMap { row in
      (0..<4).map { column in
        var sum = (r: 0.0, g: 0.0, b: 0.0)
        for y in row * 8..<(row + 1) * 8 {
          for x in column * 8..<(column + 1) * 8 {
            let i = (y * w + x) * 4
            sum.r += Double(bytes[i]); sum.g += Double(bytes[i + 1]); sum.b += Double(bytes[i + 2])
          }
        }
        return NSColor(srgbRed: sum.r / 16320, green: sum.g / 16320, blue: sum.b / 16320, alpha: 1)
      }
    }
    // Push each region's brightness away from the cover's mean so the field has
    // distinct light bands and deep pockets instead of one flat tint.
    let mean = cells.map(\.brightnessComponent).reduce(0, +) / 12
    return cells.map { cell in
      let spread = max(0, min(1, mean + (cell.brightnessComponent - mean) * 1.9))
      // Brightness into 0.06...0.66 keeps white covers from glaring and black
      // covers from going flat; greys stay grey because saturation scales.
      return Color(hue: cell.hueComponent,
                   saturation: min(1, cell.saturationComponent * 1.25),
                   brightness: 0.06 + spread * 0.6)
    }
  }
}

enum LockScreenCoverBlur {
  private static let context = CIContext()

  /// Full-screen field in the style of the Music lock screen: copies of the cover
  /// stretched vertically into broad streaks on each side, heavily blurred, with
  /// boosted saturation and darkened edges. Rendered small; upscaling stays smooth.
  nonisolated static func backdrop(_ artwork: CGImage, aspect: CGFloat) -> CGImage? {
    let height: CGFloat = 160
    let width = (height * max(0.5, min(aspect, 3))).rounded()
    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    let cover = CIImage(cgImage: artwork)
    let side = max(cover.extent.width, cover.extent.height)
    func placed(_ rect: CGRect, flipX: Bool = false, flipY: Bool = false) -> CIImage {
      var t = CGAffineTransform(translationX: -cover.extent.minX, y: -cover.extent.minY)
        .concatenating(CGAffineTransform(scaleX: 1 / side, y: 1 / side))
      if flipX { t = t.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0)) }
      if flipY { t = t.concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)) }
      t = t.concatenating(CGAffineTransform(scaleX: rect.width, y: rect.height))
        .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
      return cover.transformed(by: t)
    }
    func faded(_ image: CIImage, alpha: CGFloat) -> CIImage {
      image.applyingFilter("CIColorMatrix", parameters: [
        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)])
    }
    // Three columns of the cover, each stretched vertically so its colours run
    // as tall streaks; the side copies are mirrored to avoid an obvious repeat.
    let tall = height * 2.6, drop = -height * 0.8
    let centre = placed(CGRect(x: width * 0.22, y: drop, width: width * 0.56, height: tall))
    let left = placed(CGRect(x: -width * 0.1, y: drop, width: width * 0.46, height: tall), flipX: true)
    let right = placed(CGRect(x: width * 0.64, y: drop, width: width * 0.46, height: tall), flipX: true, flipY: true)
    let composed = faded(centre, alpha: 0.85)
      .composited(over: right)
      .composited(over: left)
      .cropped(to: canvas)
    let streak = CIFilter.motionBlur()
    streak.inputImage = composed.clampedToExtent()
    streak.angle = .pi / 2
    streak.radius = Float(height * 0.3)
    let blur = CIFilter.gaussianBlur()
    blur.inputImage = streak.outputImage
    blur.radius = Float(height * 0.05)
    guard let blurred = blur.outputImage?.cropped(to: canvas) else { return nil }
    // Lift blacks toward the cover's average colour: the references never go to
    // pure black, their shadows are deep navy or maroon.
    let average = composed.applyingFilter("CIAreaAverage", parameters: [
      kCIInputExtentKey: CIVector(cgRect: canvas)])
      .clampedToExtent().cropped(to: canvas)
    let tinted = faded(average, alpha: 0.3).composited(over: blurred)
    let color = CIFilter.colorControls()
    color.inputImage = tinted
    color.saturation = 0.95
    color.contrast = 1.12
    color.brightness = -0.07
    let vignette = CIFilter.vignette()
    vignette.inputImage = color.outputImage
    vignette.intensity = 0.7
    vignette.radius = 1.4
    guard let output = vignette.outputImage?.cropped(to: canvas) else { return nil }
    return context.createCGImage(output, from: canvas)
  }

  nonisolated static func render(_ artwork: CGImage, rippled: Bool = false) -> CGImage? {
    let input = CIImage(cgImage: artwork)
    let scale = 256 / max(input.extent.width, input.extent.height)
    let resized = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let blur = CIFilter.gaussianBlur()
    blur.inputImage = resized.clampedToExtent()
    blur.radius = Float(min(resized.extent.width, resized.extent.height) * 0.13)
    let color = CIFilter.colorControls()
    color.inputImage = blur.outputImage?.cropped(to: resized.extent)
    color.saturation = 1.15
    let vignette = CIFilter.vignette()
    vignette.inputImage = color.outputImage
    vignette.intensity = 0.5
    vignette.radius = 1.6
    guard let output = vignette.outputImage else { return nil }
    if rippled {
      let waves = CIFilter.stripesGenerator()
      waves.center = CGPoint(x: 25, y: 40)
      waves.width = 9
      waves.sharpness = 0.35
      let distortion = CIFilter.displacementDistortion()
      distortion.inputImage = output.clampedToExtent()
      distortion.displacementImage = waves.outputImage?
        .transformed(by: CGAffineTransform(rotationAngle: 0.6))
      distortion.scale = 12
      if let refracted = distortion.outputImage {
        return context.createCGImage(refracted, from: resized.extent)
      }
    }
    return context.createCGImage(output, from: resized.extent)
  }
}


struct LockScreenRefractedGlass: View {
  let artwork: NSImage?
  @State private var texture: CGImage?

  var body: some View {
    GeometryReader { geometry in
      if let texture {
        Image(decorative: texture, scale: 1).resizable().scaledToFill()
          .frame(width: geometry.size.width, height: geometry.size.height).clipped()
          .overlay(.black.opacity(0.25))
      }
    }
    .task(id: artwork.map(ObjectIdentifier.init)) {
      guard let cover = LockScreenArtwork.bestBitmap(artwork) else {
        texture = nil
        return
      }
      let image = await Task.detached(priority: .utility) {
        LockScreenCoverBlur.render(cover, rippled: true)
      }.value
      guard !Task.isCancelled else { return }
      texture = image
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}
