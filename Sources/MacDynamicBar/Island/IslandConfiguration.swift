import Foundation

// MARK: - Configuration

/// Defaults used by automatic sizing; custom values come from MinnowSettings.
/// Dimensions are measured in macOS points.
struct IslandConfiguration: Equatable {
  var hoverEnabled = true
  var shape: IslandShape = .notch

  // Space on each side of the physical notch when displaying music.
  var miniPlayerWingWidth: CGFloat = 38

  var hoverWidthIncrease: CGFloat = 32
  var hoverHeightIncrease: CGFloat = 8

  var expandedWidth: CGFloat = 408
  var expandedContentHeight: CGFloat = 125

  /// Automatic sizing: 408 pt on a 1512 pt wide display (14-inch MacBook Pro),
  /// scaled with the display's width so the expanded island keeps its proportion.
  static func automaticExpandedWidth(screenWidth: CGFloat) -> CGFloat {
    (408 * min(1.25, max(0.9, screenWidth / 1512))).rounded()
  }

  /// Short expanded islands show players and activities on one row.
  var usesSingleRow: Bool { expandedContentHeight < 100 }

}
