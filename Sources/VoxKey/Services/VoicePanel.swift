import AppKit

struct VoicePanelPlacement {
  let size: NSSize
  // 以可见胶囊的底边中心为锚点，排除不同状态的透明阴影区域。
  let bottomInset: CGFloat

  func position(of frame: NSRect, in area: NSRect) -> [Double] {
    [(frame.midX - area.minX) / area.width,
     (frame.minY + bottomInset - area.minY) / area.height]
  }

  func frame(in area: NSRect, position: [Double]?) -> NSRect {
    var anchor = NSPoint(x: area.midX, y: area.minY + 66)
    if let position, position.count == 2, position.allSatisfy({ $0.isFinite }) {
      anchor.x = area.minX + area.width * position[0]
      anchor.y = area.minY + area.height * position[1]
    }
    let x = max(area.minX, min(anchor.x - size.width / 2, area.maxX - size.width))
    let y = max(area.minY, min(anchor.y - bottomInset, area.maxY - size.height))
    return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
  }
}

struct VoicePanelDrag {
  let initialFrame: NSRect
  let initialMouse: NSPoint
  private(set) var snappedArea: NSRect?

  // 始终按按下时的鼠标偏移计算，吸附后仍能累计横向位移并自然脱离。
  func proposedFrame(at mouse: NSPoint) -> NSRect {
    initialFrame.offsetBy(dx: mouse.x - initialMouse.x, dy: mouse.y - initialMouse.y)
  }

  mutating func move(to mouse: NSPoint, in area: NSRect) -> (frame: NSRect, justSnapped: Bool) {
    var frame = proposedFrame(at: mouse)
    let wasSnapped = snappedArea == area
    let threshold: CGFloat = wasSnapped ? 36 : 18
    let snapped = abs(frame.midX - area.midX) <= threshold
    snappedArea = snapped ? area : nil
    if snapped { frame.origin.x = (area.midX - frame.width / 2).rounded() }
    return (frame, snapped && !wasSnapped)
  }
}

@MainActor @Observable
final class VoicePanelFeedback {
  var centered = false
}

@MainActor
final class VoicePanel: NSPanel, NSGestureRecognizerDelegate {
  private static let key = "voicePanelPositions"
  private var placement: VoicePanelPlacement?
  let feedback = VoicePanelFeedback()
  private var drag: VoicePanelDrag?
  /// 快速问答展开时允许点击追问输入框获取键盘焦点，其余状态保持完全非激活。
  var acceptsKeyInput = false

  override var canBecomeKey: Bool {
    acceptsKeyInput
  }

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
               backing: .buffered, defer: false)
    level = .floating
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    backgroundColor = .clear
    isOpaque = false
    appearance = NSAppearance(named: .darkAqua)
    hidesOnDeactivate = false
    becomesKeyOnlyIfNeeded = true
    isMovable = false
    hasShadow = false
    NotificationCenter.default.addObserver(
      self, selector: #selector(restoreVisiblePanel), name: NSApplication.didChangeScreenParametersNotification,
      object: nil)
  }

  private func identifier(for screen: NSScreen) -> String? {
    guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
      let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
    else { return nil }
    return CFUUIDCreateString(nil, uuid) as String
  }

  private var positions: [String: [Double]] {
    UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [Double]] ?? [:]
  }

  func place(_ layout: VoicePanelPlacement, on screen: NSScreen) {
    drag = nil
    feedback.centered = false
    placement = layout
    let saved = identifier(for: screen).flatMap { positions[$0] }
    setFrame(layout.frame(in: screen.visibleFrame, position: saved), display: true)
  }

  func installContent(_ view: NSView) {
    contentView = view
    let pan = NSPanGestureRecognizer(target: self, action: #selector(trackDrag(_:)))
    pan.delegate = self
    view.addGestureRecognizer(pan)
  }

  func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                         shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
    guard event.type == .leftMouseDown else { return true }
    // 展开后的滚动区域与输入框需要保留拖选文字和输入聚焦手势。
    if var current = contentView?.hitTest(event.locationInWindow) {
      if current.enclosingScrollView != nil { return false }
      while true {
        if current is NSTextView || current is NSControl {
          return false
        }
        guard let parent = current.superview, parent !== contentView else { break }
        current = parent
      }
    }
    drag = VoicePanelDrag(initialFrame: frame, initialMouse: convertPoint(toScreen: event.locationInWindow))
    return true
  }

  @objc private func trackDrag(_ pan: NSPanGestureRecognizer) {
    guard var drag, let placement else { return }
    switch pan.state {
    case .began, .changed, .ended: break
    default:
      restoreVisiblePanel()
      return
    }
    let mouse = convertPoint(toScreen: pan.location(in: nil))
    let proposed = drag.proposedFrame(at: mouse)
    let center = NSPoint(x: proposed.midX, y: proposed.minY + placement.bottomInset)
    guard let target = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? screen else {
      return
    }
    let area = target.visibleFrame
    guard !area.isEmpty else { return }
    let move = drag.move(to: mouse, in: area)
    self.drag = drag
    setFrameOrigin(move.frame.origin)
    feedback.centered = drag.snappedArea != nil
    if move.justSnapped {
      NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
    guard pan.state == .ended else { return }
    if let id = identifier(for: target) {
      var saved = positions
      var position = placement.position(of: move.frame, in: area)
      if feedback.centered { position[0] = 0.5 }
      saved[id] = position
      UserDefaults.standard.set(saved, forKey: Self.key)
    }
    place(placement, on: target)
  }

  @objc private func restoreVisiblePanel() {
    guard isVisible, let placement, let target = screen ?? NSScreen.main else { return }
    place(placement, on: target)
  }

  static func resetPositions(_ panel: VoicePanel?) {
    UserDefaults.standard.removeObject(forKey: key)
    panel?.restoreVisiblePanel()
  }
}
