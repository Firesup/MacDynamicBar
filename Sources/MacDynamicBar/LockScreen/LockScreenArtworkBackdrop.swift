import AppKit
import SwiftUI

/// Quartz lists windows front to back, but can omit protected lock-screen windows.
/// Require the native login window to be present before placing any opaque backdrop.
@MainActor
struct LockScreenNativeForeground {
  private static let foregroundOwners: Set<String> = [
    "loginwindow", "controlcenter", "control center", "systemuiserver", "notificationcenter",
  ]

  let lowestLevel: Int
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
    return Self(lowestLevel: level, windows: foreground)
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

/// Paint broad pools of album colour while keeping the native clock region subdued.
struct LockScreenArtworkBackdrop: View {
  private let palette: LockScreenAlbumPalette

  init(artwork: NSImage) {
    palette = LockScreenArtwork.bestBitmap(artwork).map(LockScreenAlbumPalette.extract)
      ?? .fallback
  }

  var body: some View {
    Group {
      if #available(macOS 15, *) {
        MeshGradient(
          width: 3, height: 3,
          points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [0.48, 0.56], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1],
          ],
          colors: [
            palette.midtone.color, palette.dark.color, palette.midtone.color,
            palette.accent.color, palette.dark.color, palette.accent.color,
            palette.midtone.color, palette.accent.scaled(0.6).color, palette.dark.color,
          ], background: palette.dark.color, smoothsColors: true)
      } else {
        GeometryReader { geometry in
          ZStack {
            palette.dark.color
            RadialGradient(colors: [palette.accent.color, .clear],
              center: .init(x: 0.05, y: 0.45), startRadius: 0,
              endRadius: geometry.size.width * 0.7)
            RadialGradient(colors: [palette.midtone.color, .clear],
              center: .init(x: 0.95, y: 0.6), startRadius: 0,
              endRadius: geometry.size.width * 0.65)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ignoresSafeArea()
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }
}
