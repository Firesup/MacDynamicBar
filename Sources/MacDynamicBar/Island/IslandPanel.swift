import AppKit

// MARK: - Native Overlay Window

/// Accepts mouse interaction without taking keyboard focus.
final class IslandPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init() {
    super.init(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )

    isReleasedWhenClosed = false

    backgroundColor = .clear
    isOpaque = false
    hasShadow = false

    level = .statusBar

    collectionBehavior = [
      .canJoinAllSpaces,
      .fullScreenAuxiliary,
      // Let macOS omit the overlay from Mission Control immediately, before
      // the visibility monitor observes Dock's overview windows.
      .transient,
    ]

    hidesOnDeactivate = false
    isMovable = false
    animationBehavior = .none
  }
}
