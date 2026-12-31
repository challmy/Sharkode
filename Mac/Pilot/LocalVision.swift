import AppKit
import Vision

// Recognize only the selected window. A visual label is data, never an
// instruction. Coordinates from Vision use a bottom-left, normalized origin.
enum LocalVision {
  struct Label: Sendable {
    let title: String
    let x: Int
    let y: Int
    var bounds: CGRect? = nil
    var confidence: Float = 1
  }
  static func labels(_ png: Data, englishOnly: Bool = false, confidence: Float = 0.5) async throws
    -> [Label]
  {
    try await recognize(englishOnly: englishOnly, confidence: confidence) {
      VNImageRequestHandler(data: png, options: [:])
    }
  }
  // Use one OCR pass. On small, repeated layouts render the *same* window
  // at a higher sampling resolution. The VN boxes stay normalized.
  static func planningLabels(_ png: Data, dense: Bool) async throws -> [Label] {
    try await recognize(englishOnly: false, confidence: 0.3) {
      if dense, let img = PilotClickPlan.decode(png), max(img.width,img.height) <= 1024,
        let ctx = CGContext(data: nil, width: 2 * img.width, height: 2 * img.height,
          bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
        ctx.interpolationQuality = .high
        ctx.draw(img,in: CGRect(x:0,y:0,width:ctx.width,height:ctx.height))
        if let expanded = ctx.makeImage() { return VNImageRequestHandler(cgImage: expanded, options: [:]) }
      }
      return VNImageRequestHandler(data: png, options: [:])
    }
  }
  static func labels(image: CGImage, confidence: Float) async throws -> [Label] {
    try await recognize(englishOnly: false, confidence: confidence) {
      VNImageRequestHandler(cgImage: image, options: [:])
    }
  }
  private static func recognize(
    englishOnly: Bool, confidence: Float, make: @escaping @Sendable () -> VNImageRequestHandler
  ) async throws -> [Label] {
    let task = Task.detached(priority: .userInitiated) { () throws -> [Label] in
      try Task.checkCancellation()
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.recognitionLanguages =
        englishOnly ? ["en-US"] : ["zh-Hans", "en-US"]
      request.usesLanguageCorrection = false
      let handler = make()
      try handler.perform([request])
      try Task.checkCancellation()
      return (request.results ?? []).compactMap { item -> Label? in
        guard let text = item.topCandidates(1).first, text.confidence >= confidence else {
          return nil
        }
        let x = Int((item.boundingBox.midX * 1000).rounded())
        let y = Int(((1 - item.boundingBox.midY) * 1000).rounded())
        guard (1...999).contains(x), (1...999).contains(y) else { return nil }
        let r = item.boundingBox
        return Label(title: text.string, x: x, y: y,
          bounds: CGRect(x: r.minX * 1000, y: (1 - r.maxY) * 1000,
                         width: r.width * 1000, height: r.height * 1000),
          confidence: text.confidence)
      }
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }
  // Small sidebar text is often grouped with a leading glyph and trailing
  // badge. Reuse the planning image, magnifying the left pane for Vision.
  static func sidebar(_ png: Data, title: String) async throws -> [Label] {
    let task = Task.detached(priority: .userInitiated) { () throws -> [Label] in
      guard let source = CGImageSourceCreateWithData(png as CFData, nil),
        let img = CGImageSourceCreateImageAtIndex(source, 0, nil)
      else { return [] }
      let w = img.width * 3 / 10
      let h = img.height
      guard let strip = img.cropping(to: CGRect(x: 0, y: 0, width: w, height: h)),
        let ctx = CGContext(
          data: nil, width: w * 2, height: h * 2, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return [] }
      ctx.interpolationQuality = .high
      ctx.draw(strip, in: CGRect(x: 0, y: 0, width: w * 2, height: h * 2))
      guard let image = ctx.makeImage() else { return [] }
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.recognitionLanguages = ["zh-Hans", "en-US"]
      request.usesLanguageCorrection = true
      request.customWords = [title]
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
      try Task.checkCancellation()
      return (request.results ?? []).compactMap { row in
        guard
          let line = row.topCandidates(3).first(where: {
            DirectNavigation.matchesLabel($0.string, title)
          })
        else { return nil }
        let x = Int((row.boundingBox.midX * CGFloat(w) / CGFloat(img.width) * 1000).rounded())
        let y = Int(((1 - row.boundingBox.midY) * 1000).rounded())
        guard (1...259).contains(x), (1...999).contains(y) else { return nil }
        let r = row.boundingBox
        let scale = CGFloat(w) * 1000 / CGFloat(img.width)
        return Label(title: line.string, x: x, y: y,
          bounds: CGRect(x: r.minX * scale, y: (1 - r.maxY) * 1000,
                         width: r.width * scale, height: r.height * 1000),
          confidence: line.confidence)
      }
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }
  static func locate(_ label: String, png: Data, bounds: CGRect) async throws -> CGPoint? {
    let key = Launch.key(label)
    guard !key.isEmpty else { return nil }
    let found = try await labels(png, englishOnly: label.utf8.allSatisfy { $0 < 128 }).filter {
      Launch.key($0.title) == key
    }
    guard found.count == 1, let match = found.first else { return nil }
    return CGPoint(
      x: bounds.minX + CGFloat(match.x) * bounds.width / 1000,
      y: bounds.minY + CGFloat(match.y) * bounds.height / 1000)
  }
}

// Locate a unique toolbar field once, in the frame used to plan the click.
// A blinking caret or any other pixel transition is unnecessary.
enum SearchField {
  private static func safeSearch(_ goal:String)->Bool {
    guard !Spoken.negated(goal),
      ![
        "别搜", "不搜", "不用搜", "不查找", "不要", "别查", "do not", "don’t", "don't", "密码", "验证码", "密钥", "口令",
        "password", "token", "secret",
      ].contains(where: goal.lowercased().contains)
    else { return false }
    return true
  }
  static func requested(_ goal: String) -> Bool {
    guard safeSearch(goal) else{return false}
    return ["搜", "查找", "检索", "帮我找", "找一下", "search", "look up", "find "].contains(
      where: goal.lowercased().contains)
  }
  // Only extract a literal query from a single user command.
  static func literalQuery(_ goal: String) -> String? {
    let command = Spoken.strip(goal, ["请", "帮我", "麻烦你", "麻烦", "给我", "为我"])
    guard let verb = ["搜索一下", "搜一下", "搜索", "查找", "检索", "搜"].first(where: command.hasPrefix) else {
      return nil
    }
    var query = Command.trim(String(command.dropFirst(verb.count)))
    if let prefix = ["一首歌叫做", "一首歌叫", "首歌叫做", "首歌叫", "一首叫做", "一首叫", "首叫做", "首叫", "一首", "首"].first(
      where: query.hasPrefix)
    {
      query = Command.trim(String(query.dropFirst(prefix.count)))
      if query.hasSuffix("的歌") { query = String(query.dropLast(2)) }
    }
    if query.hasPrefix("《"), query.hasSuffix("》") { query = String(query.dropFirst().dropLast()) }
    guard !["歌", "歌曲", "音乐", "东西", "内容", "名字", "这首歌", "一首歌"].contains(query) else { return nil }
    guard permits(query, goal: goal), query.count <= 32,
      query.allSatisfy({ $0.isLetter || $0.isNumber || " -_".contains($0) }),
      ![
        "然后", "接着", "之后", "并", "再", "顺便", "不要", "打开", "点击", "播放", "第一", "结果", "发送", "输入", "换成",
        "改成", "搜索", "一下", "刚才", "这个", "那个", "它", "帮我", "给我", "框", "下拉", "上一", "下一", "清空", "删除",
      ].contains(where: query.contains)
    else { return nil }
    return query
  }
  static func permits(_ text: String, goal: String, modelSearch:Bool=false) -> Bool {
    guard (modelSearch ? safeSearch(goal) : requested(goal)), Command.allowedTyping(text),
      text.contains(where: { $0.isLetter || $0.isNumber }), !Command.trim(text).isEmpty,
      text.utf16.count <= 64, text == text.trimmingCharacters(in: .whitespaces),
      !text.contains("@"), !text.contains("://"),
      text.range(of: #"[0-9]{6,}"#, options: .regularExpression) == nil,
      goal.range(of: text, options: [.caseInsensitive, .widthInsensitive]) != nil
    else { return false }
    return true
  }
  static func toolbar(_ data: Data) async throws -> CGPoint? {
    let point = await Task.detached(priority: .userInitiated) { () -> CGPoint? in
      guard let strip = Strip(data), let point = strip.toolbarInput() else { return nil }
      return CGPoint(x: point.x / CGFloat(strip.width), y: point.y / CGFloat(strip.imageHeight))
    }.value
    try Task.checkCancellation()
    return point
  }
  struct Strip {
    let data: [UInt8]
    let width: Int
    let height: Int
    let imageHeight: Int
    init?(_ png: Data) {
      guard let src = CGImageSourceCreateWithData(png as CFData, nil),
        let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
      else { return nil }
      imageHeight = img.height
      let w = img.width
      let h = min(154, max(64, img.height / 4), img.height)
      guard w > 36, h > 18, let patch = img.cropping(to: CGRect(x: 0, y: 0, width: w, height: h))
      else { return nil }
      var bytes = [UInt8](repeating: 0, count: w * h)
      guard
        bytes.withUnsafeMutableBytes({ b in
          guard
            let ctx = CGContext(
              data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
          else { return false }
          ctx.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: h))
          return true
        })
      else { return nil }
      data = bytes
      width = w
      height = h
    }
    func pixel(_ x: Int, _ y: Int) -> Int { Int(data[y * width + x]) }
    private static let directions = (0..<16).map { Double($0) * Double.pi / 8 }.map {
      (cos($0), sin($0))
    }
    private func lens(_ cx: Int, _ cy: Int, _ r: Int) -> Bool {
      guard cx > r + 1, cy > r + 1, cx + r + 3 < width, cy + r + 3 < height else { return false }
      let bg = pixel(cx, cy)
      func edge(_ x: Int, _ y: Int) -> Int { abs(pixel(cx + x, cy + y) - bg) }
      guard edge(r, 0) > 20, edge(-r, 0) > 20, edge(0, -r) > 20, edge(0, r) > 20,
        // A lens has a one-sided handle. A microphone cradle or a
        // symmetric ring has a matching stroke across the vertical axis.
        (r...r + 2).contains(where: { edge($0, $0) > 18 && edge(-$0, $0) < 18 }),
        !(r + 1...r + 2).contains(where: { edge(1 - $0, $0 + 1) > 22 || edge(-$0, $0) > 22 }),
        edge(-r, -r) < 18, edge(-r, r) < 18
      else { return false }
      var count = 0
      for (dx, dy) in Self.directions {
        func sample(_ distance: Int) -> Int {
          edge(Int((dx * Double(distance)).rounded()), Int((dy * Double(distance)).rounded()))
        }
        if sample(r / 2) < 16 && (r - 1...r + 1).contains(where: { sample($0) > 22 }) { count += 1 }
      }
      return count >= 14
    }
    func toolbarInput() -> CGPoint? {
      guard width > 130, height > 24 else { return nil }
      var result: CGPoint?
      var ambiguous = false
      var radius = 0
      for y in 7..<(height - 7) {
        // Rows below the toolbar often contain magnifiers for every suggestion.
        if let result, CGFloat(y) > result.y + 12 { break }
        for x in 7..<(width - 90) where abs(pixel(x, y) - pixel(x - 1, y)) > 18 {
          for r in 5...min(16, y - 2) {
            let cx = x + r
            guard width - cx >= max(110, r * 14), lens(cx, y, r),
              abs(pixel(cx + r + 4, y) - pixel(cx, y)) < 20
            else { continue }
            let point = CGPoint(x: cx + 2 * r + r / 2 + 3, y: y + 2)
            // A small circular detail inside another icon is a weaker
            // match than a full-size magnifier in the same row.
            if r * 4 < radius * 3 { continue }
            if radius * 4 < r * 3 {
              result = nil
              ambiguous = false
            }
            radius = max(radius, r)
            if let old = result {
              if abs(old.x - point.x) > 5 || abs(old.y - point.y) > 4 { ambiguous = true }
            } else {
              result = point
            }
          }
        }
      }
      return ambiguous ? nil : result
    }
  }
}

struct PlaybackGlyph: Equatable, Sendable {
  let pause: Bool
  let x: Int
  let y: Int
  var bounds: CGRect? = nil
  static func requested(_ goal: String) -> Bool {
    let value = goal.lowercased()
    return !Spoken.negated(goal)
      && !["别放", "不放", "暂停", "停止", "不用", "don't", "do not"].contains(where: value.contains)
      && ["播放", "放歌", "放音乐", "放首", "放一首", "放一下", "听歌", "听音乐", "play "].contains(
        where: value.contains)
  }
  static func detect(_ data: Data) -> [PlaybackGlyph] {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
      let im = CGImageSourceCreateImageAtIndex(src, 0, nil), im.width <= 2048, im.height <= 2048
    else { return [] }
    let w = im.width
    let h = im.height
    guard w >= 50, h >= 40 else { return [] }
    var gray = [UInt8](repeating: 0, count: w * h)
    guard
      gray.withUnsafeMutableBytes({ p in
        guard
          let ctx = CGContext(
            data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
        else { return false }
        ctx.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
      })
    else { return [] }
    var results = [PlaybackGlyph]()
    func add(_ x: Int, _ y: Int, _ pause: Bool, _ rect: CGRect) {
      let nx = x * 1000 / w
      let ny = y * 1000 / h
      guard (1...999).contains(nx), (1...999).contains(ny),
        !results.contains(where: { abs($0.x - nx) < 6 && abs($0.y - ny) < 6 })
      else { return }
      results.append(Self(pause: pause, x: nx, y: ny,
        bounds: rect.applying(CGAffineTransform(scaleX: 1000 / CGFloat(w), y: 1000 / CGFloat(h)))))
    }
    // Flood-fill bounded components. Reject arrows, chevrons, next-track
    // buttons and text by requiring a solid triangle, tapered symmetrically.
    for (bright, threshold) in [(true, UInt8(170)), (false, UInt8(85))] {
      var mask = gray.map { bright ? $0 >= threshold : $0 <= threshold }
      var bars = [CGRect]()
      var queue = [Int]()
      for i in mask.indices where mask[i] {
        if Task.isCancelled { return [] }
        queue.removeAll(keepingCapacity: true)
        queue.append(i)
        mask[i] = false
        var left = i % w
        var right = left
        var top = i / w
        var bottom = top
        var k = 0
        while k < queue.count {
          let index = queue[k]
          let x = index % w
          let y = index / w
          k += 1
          left = min(left, x)
          right = max(right, x)
          top = min(top, y)
          bottom = max(bottom, y)
          if x > 0 && mask[index - 1] {
            mask[index - 1] = false
            queue.append(index - 1)
          }
          if x + 1 < w && mask[index + 1] {
            mask[index + 1] = false
            queue.append(index + 1)
          }
          if y > 0 && mask[index - w] {
            mask[index - w] = false
            queue.append(index - w)
          }
          if y + 1 < h && mask[index + w] {
            mask[index + w] = false
            queue.append(index + w)
          }
        }
        let width = right - left + 1
        let height = bottom - top + 1
        guard (9...46).contains(height), left > 1, top > 1, right < w - 2, bottom < h - 2 else {
          continue
        }
        if (2...12).contains(width), height >= width * 2, height <= width * 6,
          k * 10 >= width * height * 9
        {
          let bar = CGRect(x: left, y: top, width: width, height: height)
          if let other = bars.suffix(48).first(where: {
            abs($0.width - bar.width) <= 1 && abs($0.height - bar.height) <= 1
              && abs($0.midY - bar.midY) <= 1 && abs($0.midX - bar.midX) >= bar.width * 1.4
              && abs($0.midX - bar.midX) <= bar.width * 3.4
          }) {
            add(Int((bar.midX + other.midX) / 2), Int(bar.midY), true, bar.union(other))
          }
          bars.append(bar)
        }
        guard width * 10 >= height * 6, width * 10 <= height * 12, k * 100 >= width * height * 42,
          k * 100 <= width * height * 74
        else { continue }
        var counts = [Int](repeating: 0, count: width)
        var sums = counts
        for j in queue {
          counts[j % w - left] += 1
          sums[j % w - left] += j / w - top
        }
        let pivot = width / 5
        guard counts[pivot] * 10 >= height * 8 - 18, counts[width / 2] * 10 >= height * 4,
          counts[width / 2] * 10 <= height * 8,
          counts[width - 1] * 10 <= height * 4
        else { continue }
        let ok = (pivot..<width).allSatisfy { col in
          let n = counts[col]
          return n > 0 && abs(sums[col] * 2 - n * (height - 1)) <= n * 3 && n <= counts[col - 1] + 1
        }
        if ok {
          add((left + right) / 2, (top + bottom) / 2, false,
              CGRect(x: left, y: top, width: width, height: height))
        }
      }
    }
    return results.count <= 36 ? results : []
  }
}

extension LocalVision {
  static func restore(_ label: Label, to rect: CGRect) -> Label {
    let transform = CGAffineTransform(a: rect.width / 1000, b: 0, c: 0,
      d: rect.height / 1000, tx: rect.minX, ty: rect.minY)
    let p = CGPoint(x: label.x, y: label.y).applying(transform)
    return Label(title: label.title, x: Int(p.x.rounded()), y: Int(p.y.rounded()),
      bounds: label.bounds?.applying(transform), confidence: label.confidence)
  }

  static func zoom(_ png: Data, region: CGRect) async throws -> [Label] {
    try Task.checkCancellation()
    guard let source = PilotClickPlan.decode(png) else { throw LabError("局部识别区域无效") }
    let scale = CGAffineTransform(scaleX: CGFloat(source.width)/1000, y: CGFloat(source.height)/1000)
    let pixels = region.applying(scale).integral.intersection(PilotLocator.canvas.applying(scale))
    guard pixels.width >= 8, pixels.height >= 8, let crop = source.cropping(to: pixels)
    else { throw LabError("局部识别区域无效") }
    let factor = min(3, 2048 / max(pixels.width, pixels.height))
    var image = crop
    if factor > 1, let ctx = CGContext(data:nil, width:Int(pixels.width * factor),
      height:Int(pixels.height * factor), bitsPerComponent:8, bytesPerRow:0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
      ctx.interpolationQuality = .high
      ctx.draw(crop, in: CGRect(x:0,y:0,width:ctx.width,height:ctx.height))
      image = ctx.makeImage() ?? crop
    }
    let actual = pixels.applying(scale.inverted())
    return try await labels(image:image, confidence:0.3).compactMap {
      let box = $0.bounds
      if let box, box.minX <= 1 || box.maxX >= 999 || box.minY <= 1 || box.maxY >= 999 { return nil }
      let full = restore($0, to:actual)
      return (1...999).contains(full.x) && (1...999).contains(full.y) ? full : nil
    }
  }
}
