import SwiftUI

enum SketchOrder {
  struct Line {
    let ink: Ink
    let path: Path
    var fill: Ink?
    var width: CGFloat = 1.5
  }
  struct Mark: Identifiable {
    let id = UUID()
    let lines: [Line]
    var request = ""
    let x, y, size: CGFloat
  }
  case add(Mark)
  case clear, undo
  case remove(UUID)
  // Keep the reference local to this overlay. The model never receives
  // previous utterances and cannot name files or application windows to remove.
  enum Removal: Equatable { case one(UUID), uncertain }
  // Normalize spoken particles only at overlay command boundaries, never inside names.
  private static func cleanupText(_ text: String) -> String {
    let key = Launch.key(Spoken.clean(text))
      .replacingOccurrences(of: #"(?<=去掉|擦掉|清掉|移除|删除|清除)你(?:的)?(?=这个|那个|涂鸦|标注)"#, with: "", options: .regularExpression)
    let body = Spoken.strip(key, ["呃","嗯","就","再","你","能不能","帮我","给我"])
    return body.replacingOccurrences(
      of: #"(?:给我|帮我|给|一下)+(?=擦掉|擦除|删掉|删除|去掉|关掉|关闭|清掉|移除|抹掉|清除|弄掉)"#,
      with: "", options: .regularExpression)
  }
  static func removal(_ text: String, from marks: [Mark]) -> Removal? {
    var s = cleanupText(text)
    if !Spoken.negated(s), let match = s.wholeMatch(of: #/(?:不|不是)?(?:就是)?你在(?:主)?(?:屏幕|桌面)上画的(.+?)(?:帮我|给我)?(去掉|擦掉|移除|删除)它/#) {
      s = String(match.2) + "画的" + match.1
    }
    guard !marks.isEmpty, !Spoken.negated(s), s.count <= 64,
      !["文件", "文档", "图片", "图层", "照片", "窗口", "软件", "应用", "输入", "打字", "保存", "然后", "并且", "不要", "别"]
        .contains(where: s.contains)
    else { return nil }
    let actions = ["擦掉", "擦除", "删掉", "删除", "去掉", "关掉", "关闭", "清掉", "移除", "抹掉", "清除", "弄掉"]
    var noun = s
    if let action = actions.first(where: s.hasPrefix) {
      noun = String(s.dropFirst(action.count))
    } else if let action = actions.first(where: s.hasSuffix) {
      noun = Spoken.strip(String(s.dropLast(action.count)), ["把", "将"])
    } else {
      return nil
    }
    let explicit = ["涂鸦", "画的", "画出来的", "标注", "幅画", "张画", "个图案", "个图形"].contains(
      where: noun.contains)
    noun = Spoken.strip(
      noun, ["你刚才", "你刚刚", "你", "刚才", "刚刚", "屏幕上", "桌面上", "你画的", "画出来的", "画的", "那幅", "那张", "那个", "这个", "上一个的"])
    if noun.isEmpty { return nil }
    let numbers = ["一", "二", "三", "四", "五", "六", "七", "八", "九", "十", "十一", "十二"]
    if explicit || noun.wholeMatch(of: #/第[0-9一二三四五六七八九十]+幅/#) != nil {
      for suffix in ["幅画", "张画", "个涂鸦", "个标注", "个图案", "个图形", "幅"] where noun.hasSuffix(suffix) {
        let index = String(noun.dropLast(suffix.count))
        if index == "最后一" || index == "上一" { return .one(marks[marks.count - 1].id) }
        if index.hasPrefix("第") {
          let num = String(index.dropFirst())
          guard let n = Int(num) ?? numbers.firstIndex(of: num).map({ $0 + 1 }), n > 0,
            n <= marks.count
          else { return .uncertain }
          return .one(marks[n - 1].id)
        }
        for (direction, axis, sign) in [
          ("最左", \Mark.x, 1.0), ("最右", \Mark.x, -1.0), ("最上", \Mark.y, 1.0), ("最下", \Mark.y, -1.0),
        ]
        where [
          direction, direction + "边的", direction + "面的", direction + "边那", direction + "面那",
          direction + "边的那", direction + "面的那",
        ].contains(index) {
          let sorted = marks.sorted { $0[keyPath: axis] * sign < $1[keyPath: axis] * sign }
          if sorted.count > 1 && abs(sorted[0][keyPath: axis] - sorted[1][keyPath: axis]) < 0.025 {
            return .uncertain
          }
          return .one(sorted[0].id)
        }
      }
    }
    for suffix in ["的那幅画", "的那张画", "的涂鸦", "的标注", "涂鸦", "标注", "图案", "图形"]
    where noun.hasSuffix(suffix) {
      noun = String(noun.dropLast(suffix.count))
      break
    }
    if explicit && ["中间","中央","正中","中间的","中央的","正中的"].contains(
      Spoken.strip(noun, ["页面","屏幕","桌面","的","上"]).replacingOccurrences(of:"这个",with:"")) {
      let centered = marks.filter { abs($0.x - 0.5) < 0.18 && abs($0.y - 0.5) < 0.18 }
      return centered.count == 1 ? .one(centered[0].id) : .uncertain
    }
    guard !noun.isEmpty else { return nil }
    noun = Spoken.strip(noun, ["一幅","一个","一张","一只","一颗"])
    guard !noun.isEmpty else { return .uncertain }
    let color = Ink.allCases.first { noun == $0.rawValue + "色" || noun == $0.rawValue }
    let hits = marks.filter { mark in
      if let color { return explicit && mark.lines.allSatisfy { $0.ink == color } }
      let phrase = Launch.key(Spoken.clean(mark.request))
      return (explicit || (["擦","去掉","移除"].contains(where:s.contains) && noun.count >= 2)) && phrase.hasSuffix(noun)
    }
    if hits.count == 1 { return .one(hits[0].id) }
    return explicit || !hits.isEmpty ? .uncertain : nil
  }

  // Cleanup never needs a model or a network connection. Scope short anaphora
  // to a visible Pilot overlay, never to a document or the front application.
  static func parse(_ text: String, visible: Bool = false) -> Self? {
    let s = cleanupText(text)
    guard !s.isEmpty, s.count < 64 else { return nil }
    // Short cleanup only applies to an existing Pilot layer. Do not
    // route generic cleanup of files, windows or other apps to this tool.
    if visible, !Spoken.negated(s), !s.contains("别"),
      s.range(of: #"^(?:把|将)?(?:你|我|刚才|刚刚|之前|刚|所有|全部|全都|都|全|这些|那些|屏幕上|主屏幕上|桌面上|画出来的|画的|的|给我|给)*(?:清理|清空|清除|清掉|删掉|删除|擦掉|擦除|擦干净|去掉|移除|抹掉|弄掉)(?:一下|掉|干净|所有|全部|所有的|刚才|屏幕上|你|画的|这些|那些|这个|那个|的)*(?:涂鸦|标注|画画|画作|画|图案|绘画|图形|它们)?(?:掉|一下|了)?$"#, options:.regularExpression) != nil {
      return .clear
    }
    // “取消涂鸦” explicitly addresses this overlay. A standalone cancel
    // belongs to the task controller and must leave existing drawings intact.
    if visible,
      s.range(
        of: #"^(?:取消(?:这个|那个|全部|所有)?(?:画|涂鸦|屏幕标注)|把(?:这个|那个|全部|所有)?(?:画|涂鸦|屏幕标注)取消掉?)$"#,
        options: .regularExpression) != nil
    {
      return .clear
    }
    guard !Spoken.negated(s) else { return nil }
    if ["撤销上一笔", "撤销涂鸦", "擦掉刚才画的", "撤销上一个图形", "撤回上一笔", "撤销刚才画的", "撤销上一个"].contains(s)
      && (visible || s.contains("涂鸦"))
    {
      return .undo
    }
    let action = "(?:清理掉|清理|清空|清除|擦掉|擦除|擦了|擦干净|清掉|去掉|删除|删掉|删|移除|关掉|关|关闭|隐藏|抹掉|弄掉)"
    if visible,
      s.range(of: "^(?:把|将)?(?:这些|刚才的|刚刚的|这几幅|那几幅|这些画|刚才画的)?(?:全都|都|全部|全)(?:给我)?\(action)(?:一下|了)?$",
        options: .regularExpression) != nil { return .clear }
    let target =
      "(?:刚才|刚刚|画出来|画的|所有|全部|桌面上|屏幕上|这些|那个|这个|那幅|这幅|那张|这张|之前|上面|的)*(?:简笔画|涂鸦|画作|画画|屏幕标注|标注|画图|图形|绘画|画|图案)"
    if s.range(
      of: "^(?:把|将)?(?:\(action)\(target)|\(target)(?:给我|给|都|全部|全都)?\(action))(?:一下|掉|了)?$",
      options: .regularExpression) != nil
    {
      return .clear
    }
    if visible,
      s.range(
        of: "^(?:(?:把)?(?:刚才画的|刚刚画的|你画的|画出来的|刚才的画|刚画的)(?:东西|内容|图)?(?:都|给我)?)?\(action)$",
        options: .regularExpression) != nil
    {
      return .clear
    }
    return nil
  }

  static func wantsPaths(_ text: String) -> Bool {
    let clause = Command.trim(String(text.split(whereSeparator: { "？?".contains($0) }).last ?? Substring(text)))
    let s = Spoken.clean(Spoken.strip(clause, ["你好好","请好好","好好","呃","嗯"]))
    guard !Spoken.negated(text), !text.contains("别画"), text.count <= 300,
      ![
        "输入", "粘贴", "打开", "发给", "发送", "删除", "保存", "教程", "然后切", "截图", "不要画", "画质", "画面", "画布", "画板",
        "画图软件", "绘图软件", "“", "「",
      ].contains(where: text.contains)
    else { return false }
    return s.range(
      of:
        #"^(?:呃|嗯|你|直接|好好|重新|再|也|请|给我|帮我|为我|随便|试着|现在|想要|想|试试|能不能|可不可以|来|开始|继续|接着|麻烦|在|到|电脑|主屏幕|屏幕|桌面|的|上|下|左|右|方|中间|中央|角|边|面|正中|一下|用[红橙黄绿青蓝紫粉黑白]色?)*(?:画画|画|绘画|作画|绘制|绘出|画出|勾勒|描绘|涂鸦|素描|画上|手绘|绘个).*"#,
      options: .regularExpression) != nil
  }

  // A bounded vector tool. The model supplies all geometry, never executable SVG.
  private struct Drawing: Decodable {
    struct Stroke: Decodable {
      let color: String
      let fill: String?
      let width: Double?
      let points: [[Int]]?
      let ellipse, rect: [Int]?
    }
    let x, y, size: Int
    let paths: [Stroke]
  }
  static func decode(_ raw: String) throws -> Mark {
    let invalid = LabError("绘图路径无效，原标注已保留")
    guard raw.utf8.count <= 36000,
      let d = try? JSONDecoder().decode(Drawing.self, from: Data(PilotJSON.unfence(raw).utf8)),
      (0...100).contains(d.x),(0...100).contains(d.y),(10...80).contains(d.size), (d.size...200 - d.size).contains(2 * d.x),
      (d.size...200 - d.size).contains(2 * d.y), (1...72).contains(d.paths.count),
      d.paths.reduce(0, { $0 + ($1.points?.count ?? 1) }) <= 600
    else { throw invalid }
    var seen = Set<[[Int]]>()
    let lines = try d.paths.map { stroke -> Line in
      let fill = stroke.fill.flatMap(Ink.init(rawValue:))
      let width = CGFloat(stroke.width ?? 1.5)
      guard (0.4...6).contains(width), stroke.fill == nil || fill != nil,
        let ink = Ink(rawValue: stroke.color),
        [stroke.points != nil, stroke.ellipse != nil, stroke.rect != nil].filter({ $0 }).count == 1
      else { throw invalid }
      var path = Path()
      if let box = stroke.ellipse ?? stroke.rect {
        guard box.count == 4, box.allSatisfy({ (0...100).contains($0) }), box[0] < box[2],
          box[1] < box[3],
          seen.insert([[stroke.ellipse != nil ? -1 : -2], box]).inserted
        else { throw invalid }
        let bounds = CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
        if stroke.ellipse != nil { path.addEllipse(in: bounds) } else { path.addRect(bounds) }
        return Line(ink: ink, path: path, fill: fill, width: width)
      }
      guard let points = stroke.points, points.count >= 2, seen.insert(points).inserted else {
        throw invalid
      }
      for (index, p) in points.enumerated() {
        guard p.allSatisfy({ (0...100).contains($0) }) else { throw invalid }
        func point(_ i: Int) -> CGPoint { CGPoint(x: p[i], y: p[i + 1]) }
        switch (index, p.count) {
        case (0, 2): path.move(to: point(0))
        case (0, _): throw invalid
        case (_, 2): path.addLine(to: point(0))
        case (_, 4): path.addQuadCurve(to: point(2), control: point(0))
        case (_, 6): path.addCurve(to: point(4), control1: point(0), control2: point(2))
        default: throw invalid
        }
      }
      guard max(path.boundingRect.width, path.boundingRect.height) >= 1 else { throw invalid }
      if fill != nil { path.closeSubpath() }
      return Line(ink: ink, path: path, fill: fill, width: width)
    }
    return Mark(
      lines: lines, x: CGFloat(d.x) / 100, y: CGFloat(d.y) / 100, size: CGFloat(d.size) / 100)
  }
  // Only rasterize the new paths. Never capture or upload the user's desktop.
  @MainActor static func preview(_ mark: Mark) throws -> Data {
    guard
      let image = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: image)?.cgContext
    else { throw LabError("无法预览绘图") }
    context.setFillColor(CGColor(gray: 0.42, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
    context.translateBy(x: 6, y: 506)
    context.scaleBy(x: 5, y: -5)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    for line in mark.lines {
      if let fill = line.fill {
        context.setFillColor(NSColor(fill.color).cgColor)
        context.addPath(line.path.cgPath)
        context.fillPath()
      }
      context.setLineWidth(line.width)
      context.setStrokeColor(NSColor(line.ink.color).cgColor)
      context.addPath(line.path.cgPath)
      context.strokePath()
    }
    guard let png = image.representation(using: .png, properties: [:]) else {
      throw LabError("无法生成绘图预览")
    }
    return png
  }
  @MainActor static func generate(
    _ text: String, service: Service, marks: [Mark]
  ) async throws -> Mark {
    let occupied = marks.map { "(\(Int($0.x*100)),\(Int($0.y*100)),\(Int($0.size*100)))" }.joined(
      separator: ",")
    var prompt = """
      drawPaths 只输出紧凑 JSON。按描述设计矢量图，优先用少量曲线和色块表达特征，不输出解释。
      {"x":50,"y":50,"size":35,"paths":[{"color":"蓝","points":[[0,0],[20,10,80,90,100,100]]}]}
      x,y 是屏幕中心百分比，size 是短边百分比10~80，中心离边至少size/2。已有中心与尺寸：\(occupied)。
      paths 按绘制顺序，建议1~16笔。每笔 color 和可选 fill 用白黄青蓝绿粉红橙紫黑单字，width 可选0.4~6。
      每笔只用一种几何：rect 或 ellipse 为[左,上,右,下]，points 首项[x,y]之后每项2/4/6个整数分别为直线、二次、三次曲线的控制点和终点。局部坐标0~100，左上为原点。避免重复路径。
      描述：\(text)
      """
    let deadline = ContinuousClock.now.advanced(by: .seconds(25))
    var request = service.drawingRequest()
    for attempt in 0...1 {
      let raw: String
      do {
        raw = try await ModelAPI.plan(request, prompt: prompt, until: deadline)
      } catch is ModelAPI.EffortRejected where attempt == 0 {
        request = service
        continue
      } catch let error as LabError where attempt == 0 && error.outputLimit {
        try Task.checkCancellation()
        prompt += "\n上一稿过长。仅用最重要的轮廓和色块，不超过8笔。"
        continue
      }
      try Task.checkCancellation()
      if var mark = try? decode(raw) {
        mark.request = text
        return mark
      }
      prompt += "\n上次格式错误。请精简路径并校验整数坐标、边界、颜色，不能重复笔画。"
    }
    throw LabError("未取得有效绘图路径，原有标注未改变")
  }
}
private struct SketchStroke: View {
  let mark: SketchOrder.Mark
  let animate: Bool
  @State private var progress: CGFloat = 0
  var body: some View {
    GeometryReader { geo in
      let d = min(geo.size.width, geo.size.height) * mark.size
      ZStack {
        ForEach(mark.lines.indices, id: \.self) { i in
          let line = mark.lines[i]
          let path = line.path.applying(.init(scaleX: d / 100, y: d / 100))
          if let fill = line.fill {
            path.fill(fill.color).opacity(animate ? Double(progress) : 1)
          }
          path.trim(
            from: 0, to: animate ? progress : 1
          )
          .stroke(
            line.ink.color,
            style: StrokeStyle(lineWidth: max(0.75, d * line.width / 100), lineCap: .round, lineJoin: .round))
        }
      }.frame(width: d, height: d).shadow(color: .black.opacity(0.55), radius: 3, y: 1)
        .position(x: geo.size.width * mark.x, y: geo.size.height * mark.y)
    }.onAppear {
      guard animate else { return }
      withAnimation(.easeInOut(duration: 0.65)) { progress = 1 }
    }
  }
}
@MainActor final class ScreenSketch {
  private(set) var marks: [SketchOrder.Mark] = []
  struct RemovalContext {
    var pending: ([UUID], ContinuousClock.Instant)?
    mutating func resolve(_ text: String, marks: [SketchOrder.Mark],
      now: ContinuousClock.Instant = .now) -> SketchOrder.Removal?
    {
      let prior = pending
      pending = nil
      let ids = marks.map(\.id)
      let s = Launch.key(Spoken.clean(text))
      let query: String
      if let prior, prior.0 == ids, prior.1.duration(to: now) < .seconds(45),
        s.wholeMatch(of: #/第[一二三四五六七八九十0-9]+(?:幅画?|张画?|个)?/#) != nil {
        query = "擦掉" + s.prefix(while: { !"张幅个".contains($0) }) + "幅画"
      } else { query = text }
      let result = SketchOrder.removal(String(query), from: marks)
      if result == .uncertain { pending = (ids, now) }
      return result
    }
  }
  var removal = RemovalContext()
  private(set) lazy var panel: NSPanel = {
    let p = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    p.title = "Pilot 屏幕涂鸦"
    p.isOpaque = false
    p.hasShadow = false
    p.backgroundColor = .clear
    p.isReleasedWhenClosed = false
    p.ignoresMouseEvents = true
    p.hidesOnDeactivate = false
    p.level = .floating
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    return p
  }()
  func clear() {
    removal.pending = nil
    guard !marks.isEmpty || panel.isVisible else { return }
    marks.removeAll()
    panel.orderOut(nil)
    panel.contentView = nil
  }
  func place(on screen: NSScreen, shared: Bool, animate: UUID? = nil) {
    guard !marks.isEmpty else { return }
    panel.sharingType = shared ? .readOnly : .none
    panel.setFrame(screen.visibleFrame, display: true)
    let canvas = ZStack { ForEach(marks) { SketchStroke(mark: $0, animate: $0.id == animate) } }
    let view = NSHostingView(rootView: canvas)
    view.sizingOptions = []
    panel.contentView = view
    panel.orderFrontRegardless()
  }
  func replaceLast(_ mark:SketchOrder.Mark,on screen:NSScreen,shared:Bool) -> String {
    guard !marks.isEmpty else{return apply(.add(mark),on:screen,shared:shared)}
    marks[marks.count-1]=mark
    place(on:screen,shared:shared,animate:mark.id)
    return "已更新上一幅涂鸦，共 \(mark.lines.count) 条路径"
  }
  func apply(_ command: SketchOrder, on screen: NSScreen, shared: Bool) -> String {
    switch command {
    case .clear:
      clear()
      return "已清除涂鸦"
    case .remove(let id):
      guard let i = marks.firstIndex(where: { $0.id == id }) else { return "这幅涂鸦已经移除" }
      marks.remove(at: i)
      if marks.isEmpty { clear() } else { place(on: screen, shared: shared) }
      return "已移除指定涂鸦"
    case .undo:
      guard marks.popLast() != nil else { return "屏幕上没有涂鸦" }
      if marks.isEmpty { clear() } else { place(on: screen, shared: shared) }
      return "已撤销上一笔"
    case .add(let mark):
      if marks.count >= 12 { marks.removeFirst() }
      marks.append(mark)
      place(on: screen, shared: shared, animate: mark.id)
      return "已绘制 " + String(mark.lines.count) + " 条路径"
    }
  }
}
