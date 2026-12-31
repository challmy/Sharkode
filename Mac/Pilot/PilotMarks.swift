import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Only the model copy carries marks. The original PNG is used for OCR and proof.
struct PilotMarks {
  struct Mark {
    let id: Int
    let rect: CGRect
  }
  let image: Data
  let marks: [Mark]
  let renderMs: Int
  var normalized: [CGRect] = []
  var instruction: String {
    "\n深蓝数字牌只标出部分控件，数字是当前控件编号。先核对对象和行列。选编号用 click，value 为十进制字符串。数字牌本身不可点击，不要返回它的位置。"
  }

  static func layout(_ frame: PilotFrame, map: PilotGrounding, goal: String, size: CGSize) -> [Mark]
  {
    let canvas = CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
    guard canvas.width > 32, canvas.height > 24 else { return [] }
    let scale = CGAffineTransform(scaleX: size.width / 1000, y: size.height / 1000)
    func box(_ item: PilotFrame.Item) -> CGRect {
      if let bounds = item.bounds, !bounds.isEmpty, item.role != "AXRow" {
        return bounds.applying(scale).integral
      }
      let c = CGPoint(x: item.cx, y: item.cy).applying(scale)
      let w = item.isObjectLabel ? min(160, max(24, item.label.count * 16)) : 22
      return CGRect(x: c.x - CGFloat(w) / 2, y: c.y - 10, width: CGFloat(w), height: 20)
    }
    let controls = frame.items.filter { $0.center?.count == 2 }
    let avoid =
      frame.protectedText.map { $0.applying(scale).insetBy(dx: -2, dy: -2) }
      + (controls + map.labels.filter { $0.id == 0 }).map { box($0).insetBy(dx: -2, dy: -2) }
    let intent = Launch.key(goal)
    let priorities = Set(
      map.bindings.filter {
        $0.keys.contains(where: { $0.count >= 2 && intent.contains($0) })
      }.map { $0.action.id })
    let ranked = map.bindings.map(\.action).sorted {
      let p = priorities.contains($0.id)
      let q = priorities.contains($1.id)
      if p != q { return p }
      return ($0.cy, $0.cx, $0.id) < ($1.cy, $1.cx, $1.id)
    }
    var result = [Mark]()
    for item in ranked where result.count < 24 {
      let b = box(item)
      let w = CGFloat(10 + String(item.id).count * 11)
      let h: CGFloat = 22
      let gap: CGFloat = item.role.hasPrefix("visual") ? 13 : 5
      let sides = [
        CGPoint(x: b.minX - gap - w, y: b.midY - h / 2),
        CGPoint(x: b.maxX + gap, y: b.midY - h / 2),
        CGPoint(x: b.midX - w / 2, y: b.minY - gap - h),
        CGPoint(x: b.midX - w / 2, y: b.maxY + gap),
      ]
      for origin in sides {
        let r = CGRect(origin: origin, size: CGSize(width: w, height: h)).integral
        guard canvas.contains(r), !avoid.contains(where: { $0.intersects(r) }),
          !result.contains(where: { $0.rect.insetBy(dx: -3, dy: -3).intersects(r) })
        else { continue }
        result.append(Mark(id: item.id, rect: r))
        break
      }
    }
    return result
  }

  static func render(_ frame: PilotFrame, map: PilotGrounding, goal: String) -> Self? {
    let start = ContinuousClock.now
    guard !Task.isCancelled, !frame.isDialog, map.bindings.count >= 2,
      let src = PilotClickPlan.decode(frame.image), max(src.width, src.height) <= 4096
    else { return nil }
    let size = CGSize(width: src.width, height: src.height)
    let marks = layout(frame, map: map, goal: goal, size: size)
    guard !marks.isEmpty, !Task.isCancelled,
      let ctx = CGContext(
        data: nil, width: src.width, height: src.height, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    ctx.draw(src, in: CGRect(origin: .zero, size: size))
    let font = CTFontCreateWithName("Menlo-Bold" as CFString, 16, nil)
    let white = CGColor(gray: 1, alpha: 1)
    let keys =
      [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): white,
      ] as [NSAttributedString.Key: Any]
    for mark in marks {
      let r = CGRect(
        x: mark.rect.minX, y: size.height - mark.rect.maxY,
        width: mark.rect.width, height: mark.rect.height)
      ctx.setFillColor(CGColor(red: 0.03, green: 0.23, blue: 0.72, alpha: 1))
      ctx.addPath(CGPath(roundedRect: r, cornerWidth: 5, cornerHeight: 5, transform: nil))
      ctx.fillPath()
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: String(mark.id), attributes: keys))
      let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
      ctx.textPosition = CGPoint(x: r.midX - bounds.midX, y: r.midY - bounds.midY)
      CTLineDraw(line, ctx)
    }
    let bytes = NSMutableData()
    guard let image = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithData(
        bytes, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      dest, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return Self(
      image: bytes as Data, marks: marks,
      renderMs: PilotDecision.ms(start.duration(to: .now)),
      normalized: marks.map { $0.rect.applying(CGAffineTransform(scaleX:1000/size.width,y:1000/size.height)) })
  }
}

enum PilotMarkMode: String, CaseIterable {
  case base = "A 原图"
  case relations = "B 归属"
  case badges = "C 编号"
  case both = "D 两者"

  struct Input {
    let bytes: Data?
    var suffix: String = ""
    var rendered: PilotMarks? = nil
  }
  func prepare(frame: PilotFrame, goal: String, pair: Data?, cropped: Bool) async -> Input {
    let base = pair ?? frame.upload ?? frame.image
    guard self != .base, pair == nil, !cropped, !frame.isDialog else { return Input(bytes: base) }
    let map = PilotGrounding(frame)
    let structure = PilotLocator.Structure(frame, goal:goal)
    let hint = self == .relations || self == .both ? map.prompt + structure.hint : ""
    if (self == .badges || self == .both), frame.image != nil,
       structure.candidates.count != 1, !PilotLocator.exact(frame.items,goal:goal) {
      if let marked = await Task.detached(
        priority: .userInitiated,
        operation: {
          PilotMarks.render(frame, map: map, goal: goal)
        }
      ).value {
        return Input(bytes: marked.image, suffix: hint + marked.instruction, rendered: marked)
      }
    }
    return Input(bytes: base, suffix: hint)
  }
}
