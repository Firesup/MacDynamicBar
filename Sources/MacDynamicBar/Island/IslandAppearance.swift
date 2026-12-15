import SwiftUI

// MARK: - Island Appearance Layout

enum IslandAppearanceLayout: String, CaseIterable, Identifiable {
  // Clear Glass took Glass Inset's place and keeps its stored value.
  case standard, clearGlass = "glassInset", softGradient
  var id: String { rawValue }
  var title: String {
    switch self {
    case .standard: "Standard"
    case .clearGlass: "Clear Glass"
    case .softGradient: "Soft Gradient"
    }
  }
}

// MARK: - Automatic Text Contrast

struct IslandTextContrast {
  let secondaryOpacity: Double
  let shadowOpacity: Double
  var secondary: Color { .white.opacity(secondaryOpacity) }

  /// Brighter, heavier lettering and a subtle glyph shadow, never text plates.
  static func resolve(translucent: Bool, tint: Double, increased: Bool) -> Self {
    let bounded = tint.isFinite ? min(1, max(0, tint)) : 1
    let clarity = 1 - bounded
    return Self(
      secondaryOpacity: increased ? 1 : (translucent ? 0.96 : 0.90),
      shadowOpacity: increased ? 0.7 : (translucent ? 0.35 + clarity * 0.25 : 0.25))
  }
}

private struct IslandTextContrastKey: EnvironmentKey {
  static let defaultValue = IslandTextContrast.resolve(
    translucent: false, tint: 1, increased: false)
}

extension EnvironmentValues {
  var islandTextContrast: IslandTextContrast {
    get { self[IslandTextContrastKey.self] }
    set { self[IslandTextContrastKey.self] = newValue }
  }
}
