import AppKit
import Testing

@testable import MacDynamicBar

@MainActor
private func albumBitmap(_ colors: [NSColor]) -> CGImage {
  let context = CGContext(
    data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  for x in 0..<32 {
    let color = colors[x % colors.count].usingColorSpace(.sRGB)!
    context.setFillColor(red: color.redComponent, green: color.greenComponent,
                         blue: color.blueComponent, alpha: color.alphaComponent)
    context.fill(CGRect(x: x, y: 0, width: 1, height: 32))
  }
  return context.makeImage()!
}

@Test @MainActor func albumPaletteRetainsRedAgainstBlack() {
  let palette = LockScreenAlbumPalette.extract(from: albumBitmap([.black, .black, .red]))
  #expect(palette.accent.red > palette.accent.blue + 0.4)
  #expect(palette.dark.luminance < 0.05)
}

@Test @MainActor func albumPaletteRetainsBlueAndDarkShadows() {
  let palette = LockScreenAlbumPalette.extract(from: albumBitmap([
    NSColor(srgbRed: 0, green: 0.04, blue: 0.12, alpha: 1),
    NSColor(srgbRed: 0.02, green: 0.45, blue: 0.95, alpha: 1),
  ]))
  #expect(palette.accent.blue > palette.accent.red + 0.4)
  #expect(palette.dark.luminance < palette.accent.luminance)
}

@Test @MainActor func albumPaletteKeepsMonochromeNeutralAndCreatesBrightCoverShadow() {
  let palette = LockScreenAlbumPalette.extract(from: albumBitmap([.white]))
  #expect(palette.accent.chroma < 0.01)
  #expect(palette.dark.luminance < 0.15)
}

@Test @MainActor func transparentAlbumUsesNeutralFallback() {
  let palette = LockScreenAlbumPalette.extract(from: albumBitmap([.clear]))
  #expect(palette.dark.red == LockScreenAlbumPalette.fallback.dark.red)
  #expect(palette.accent.blue == LockScreenAlbumPalette.fallback.accent.blue)
}
