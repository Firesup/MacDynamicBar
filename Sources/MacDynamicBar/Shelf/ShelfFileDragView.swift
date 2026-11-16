import AppKit
import SwiftUI

struct ShelfFileDragView: NSViewRepresentable {
  var thumbnail: NSImage?
  var file: () -> ShelfFileLease?
  var open: () -> Void

  func makeNSView(context: Context) -> DragView { DragView() }

  func updateNSView(_ view: DragView, context: Context) {
    view.thumbnail = thumbnail
    view.file = file
    view.open = open
  }

  final class DragView: NSView, NSDraggingSource {
    var thumbnail: NSImage?
    var file: (() -> ShelfFileLease?)?
    var open: (() -> Void)?
    private var mouseDownEvent: NSEvent?
    private var dragLease: ShelfFileLease?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
      mouseDownEvent = event
    }

    override func mouseUp(with event: NSEvent) {
      defer { mouseDownEvent = nil }
      guard mouseDownEvent != nil, bounds.contains(convert(event.locationInWindow, from: nil))
      else { return }
      open?()
    }

    override func mouseDragged(with event: NSEvent) {
      guard let mouseDownEvent else { return }
      let start = mouseDownEvent.locationInWindow
      let point = event.locationInWindow
      guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
      self.mouseDownEvent = nil
      guard let lease = file?() else { return }

      let item = NSDraggingItem(pasteboardWriter: lease.url as NSURL)
      let location = convert(start, from: nil)
      let image = thumbnail ?? NSWorkspace.shared.icon(forFile: lease.url.path)
      let scale = 48 / max(image.size.width, image.size.height, 1)
      let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
      let frame = NSRect(
        x: location.x - size.width / 2, y: location.y - size.height / 2,
        width: size.width, height: size.height)
      item.setDraggingFrame(frame, contents: image)
      dragLease = lease
      beginDraggingSession(with: [item], event: mouseDownEvent, source: self)
    }

    func draggingSession(
      _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
      context == .outsideApplication ? .copy : []
    }

    func draggingSession(
      _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) {
      dragLease = nil
    }
  }
}
