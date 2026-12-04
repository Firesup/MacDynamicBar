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

/// Paint a new background from color samples. The cover image stays in the player window.
struct LockScreenArtworkBackdrop: View {
  private let colors: [Color]

  init(artwork: NSImage) {
    colors = Self.sampleColors(from: artwork)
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
          colors: colors, background: colors[4], smoothsColors: true)
      } else {
        LinearGradient(
          colors: [colors[0], colors[4], colors[8]],
          startPoint: .topLeading, endPoint: .bottomTrailing)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ignoresSafeArea()
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }

  private static func sampleColors(from artwork: NSImage) -> [Color] {
    let fallback = Array(repeating: Color(white: 0.48), count: 9)
    guard let image = LockScreenArtwork.bestBitmap(artwork) else { return fallback }
    var bytes = [UInt8](repeating: 0, count: 36)
    let sampled = bytes.withUnsafeMutableBytes { pixels -> Bool in
      guard let context = CGContext(
        data: pixels.baseAddress, width: 3, height: 3, bitsPerComponent: 8, bytesPerRow: 12,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      ) else { return false }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: 3, height: 3))
      return true
    }
    guard sampled else { return fallback }
    return stride(from: 0, to: bytes.count, by: 4).map { offset in
      // Mix the samples with a light neutral to keep the album's hues but soften contrast.
      Color(
        red: 0.31 + Double(bytes[offset]) / 255 * 0.51,
        green: 0.31 + Double(bytes[offset + 1]) / 255 * 0.51,
        blue: 0.31 + Double(bytes[offset + 2]) / 255 * 0.51)
    }
  }
}
