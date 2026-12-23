import AppKit

@main
struct VoicePanelTests {
  static func main() {
    let compact = VoicePanelPlacement(size: NSSize(width: 476, height: 252), bottomInset: 34)
    let ask = VoicePanelPlacement(size: NSSize(width: 652, height: 672), bottomInset: 36)
    let left = NSRect(x: -1920, y: -120, width: 1920, height: 1080)
    let right = NSRect(x: 0, y: 60, width: 1440, height: 900)
    let initial = compact.frame(in: left, position: nil)
    precondition(initial.midX == left.midX && initial.minY == left.minY + 32)
    let moved = initial.offsetBy(dx: 240, dy: 180)
    let saved = compact.position(of: moved, in: left)
    precondition(compact.frame(in: left, position: saved) == moved)
    let expanded = ask.frame(in: left, position: saved)
    precondition(expanded.midX == moved.midX && expanded.minY + 36 == moved.minY + 34)
    let resized = compact.frame(in: right, position: saved)
    precondition(resized.midX == right.minX + right.width * 0.625)
    for x in [-0.5, 0, 0.5, 1, 1.5] {
      for y in [-0.5, 0, 0.5, 1, 1.5] {
        precondition(right.contains(ask.frame(in: right, position: [x, y])))
      }
    }
    precondition(compact.frame(in: left, position: [.nan, 0]) == initial)
    var drag = VoicePanelDrag(initialFrame: moved, initialMouse: NSPoint(x: 40, y: 20))
    func move(_ offset: CGFloat, _ dy: CGFloat, _ snapped: Bool, _ pulse: Bool) {
      let mouse = NSPoint(x: 40 - 240 + offset, y: 20 + dy)
      let result = drag.move(to: mouse, in: left)
      precondition(result.frame.midX == left.midX + (snapped ? 0 : offset))
      precondition(result.frame.minY == moved.minY + dy)
      precondition(result.justSnapped == pulse)
    }
    move(19, 0, false, false)
    move(18, 5, true, true)
    move(-3, 180, true, false)
    move(-36, 70, true, false)
    move(-37, 25, false, false)
    move(-20, 5, false, false)
    move(-15, 10, true, true)
    let across = NSPoint(x: 40 + right.midX - moved.midX, y: 20)
    let second = drag.move(to: across, in: right)
    precondition(second.justSnapped && second.frame.midX == right.midX)
    precondition(!drag.move(to: across, in: right).justSnapped)
    print("胶囊位置、跨屏坐标、吸附与反馈、展开锚点和边缘限制测试通过")
  }
}
