import AppKit

// The choice of workspace is independent from whether a running window has
// finished loading. In particular nil never implicitly means "use a text LLM".
enum PilotTarget: Equatable {
  case automatic, whiteboard, pinned
}

enum VisualRoute: Equatable {
  case local
  case task(Launch?)
  case open(Launch)
  case awaitingName
  case chooseApp([Launch])
  case pause

  static func decide(_ raw: String, target: PilotTarget, followUp: AppQuestion?, demo: Bool) -> Self
  {
    if demo || Command.stopPhrase(raw) { return .local }
    // Resolve an explicit correction before opening the superseded app.
    // Do not reinterpret corrections inside a task or dictated text.
    if let revised = correctedLaunch(raw) {
      guard !revised.isEmpty, !Spoken.negated(revised) else { return .pause }
      guard let (app, tail) = Launch.parse(revised), app != .pad else { return .awaitingName }
      return tail.isEmpty ? .open(app) : .task(app)
    }
    if Spoken.negated(raw) {
      // Keep restrictions attached to a positive request. An isolated
      // negative instruction never launches or manipulates a window.
      guard target != .whiteboard, let split = raw.firstIndex(where: { "，,。；;".contains($0) })
      else { return .pause }
      let head = Command.trim(String(raw[..<split]))
      let rest = Command.trim(String(raw[split...]))
      guard !head.isEmpty, !rest.isEmpty, !Spoken.negated(head), !Command.fragment(head),
        !["取消", "不要了", "算了", "别动", "停止", "不用了", "不要打开", "不用打开", "别打开", "别启动", "不打开"].contains(
          where: rest.contains),
        !["不要", "不用", "别"].contains(rest)
      else { return .pause }
      if let (app, tail) = Launch.parse(raw), app != .pad, !tail.isEmpty { return .task(app) }
      return .task(nil)
    }
    if let reply = followUp?.answer(raw) { return .open(reply) }
    if let (app, rest) = Launch.parse(raw) {
      if app == .pad { return .local }
      return rest.isEmpty ? .open(app) : .task(app)
    }
    if let query = Launch.request(raw) {
      if query.isEmpty { return .awaitingName }
      let choices = Launch.openingMatches(query)
      if choices.count > 1 {
        return .chooseApp(choices.sorted { ($0.path ?? "") < ($1.path ?? "") })
      }
    }
    if Command.fragment(raw) { return .pause }
    if target == .whiteboard { return .local }
    if target == .automatic {
      let candidates = scopedCandidates(raw)
      if candidates.count > 1 {
        return .chooseApp(candidates.sorted { $0.rawValue < $1.rawValue })
      }
      if let app = candidates.first { return .task(app) }
    }
    return .task(nil)
  }
}

extension VisualRoute {
  static func correctedLaunch(_ raw: String) -> String? {
    guard
      let marker = raw.range(
        of: #"[，,。；;]?\s*(?:不对|说错了|我说的是)[，,。；;\s]*"#, options: [.regularExpression, .backwards]),
      marker.lowerBound > raw.startIndex,
      let (superseded, rest) = Launch.parse(Command.trim(String(raw[..<marker.lowerBound]))),
      superseded != .pad, rest.isEmpty
    else { return nil }
    let revised = Spoken.strip(
      String(raw[marker.upperBound...]), ["我是说", "我要的是", "应该是", "换成", "改成", "是"])
    guard !revised.isEmpty else { return "" }
    return Spoken.launchName(Spoken.clean(revised)) == nil ? "打开" + revised : revised
  }

  // Resolve the subject, never the action. Match an installed name at the
  // start of a clause only, so text to type cannot cause an app switch.
  private static func scopedCandidates(_ raw: String) -> Set<Launch> {
    let speech = Spoken.clean(Spoken.unquoted(raw))
    let slots = ["我让", "使用", "通过", "进入", "切到", "让", "在", "用", "把", "去"]
    let clause = Spoken.strip(speech, slots)
    if let (app, _) = Launch.leadingApplication(clause), app != .pad { return [app] }
    // Spoken app prefixes can be adjacent to *any* verb. Resolve only in
    // an explicit application slot, never in the object or quoted content.
    guard clause != speech, !speech.hasPrefix("把") else { return [] }
    let prefix = String(clause.prefix(16).prefix { $0.isLetter })
    for end in prefix.indices.reversed() {
      let name = String(prefix[..<end])
      guard name.count >= 3, name.allSatisfy({ !$0.isASCII }) else { continue }
      let matches = Launch.openingMatches(name).subtracting([.pad])
      if !matches.isEmpty { return matches }
    }
    return []
  }
  static func scopedApplication(_ raw: String) -> Launch? {
    let matches = scopedCandidates(raw)
    return matches.count == 1 ? matches.first : nil
  }
}

// Ephemeral reference for "the one to its right". No screenshot, old UI ID,
// literal label or typed value survives here. Resolve only against this window.
struct PilotAnchor {
  let window: WindowRef
  private let fingerprint: Int
  private let role: String
  init?(_ step: DesktopStep, in frame: PilotFrame) {
    guard let window = frame.window, let item = frame.target(step),
      item.role != "text", item.role != "visualPlay", item.role != "visualPause",
      !item.role.contains("Text"), !ContinuationPolicy.requiresSingleStep(item.label),
      frame.items.filter({ $0.label == item.label && $0.role == item.role }).count == 1
    else { return nil }
    self.window = window
    fingerprint = item.label.hashValue
    role = item.role
  }
  func hint(for goal: String, in frame: PilotFrame) -> String? {
    guard frame.window?.sameWindow(as: window) == true,
      [
        "它", "这个", "那个", "刚才", "刚刚", "之前", "旁边", "右", "左", "上面", "下面", "上方", "下方", "下一个", "上一个", "换成", "改成", "继续", "再",
        "不对", "同一",
      ].contains(where: goal.contains)
    else { return nil }
    let matches = frame.items.filter { $0.role == role && $0.label.hashValue == fingerprint }
    guard matches.count == 1, let item = matches.first else { return nil }
    var spatial = ""
    if let c = item.center, c.count == 2 {
      let directions: [(String, Int, Int)] = [("右",0,1), ("左",0,-1), ("上方",1,-1), ("下方",1,1), ("上面",1,-1), ("下面",1,1)]
      for (word, axis, sign) in directions where goal.contains(word) {
        let neighbors = frame.items.compactMap { candidate -> (Int, Int)? in
          guard let position = candidate.center, position.count == 2,
            candidate.role == role, candidate.id != item.id,
            abs(position[1-axis] - c[1-axis]) < 22 else { return nil }
          let distance = (position[axis] - c[axis]) * sign
          return distance > 5 ? (distance, candidate.id) : nil
        }.sorted { $0.0 < $1.0 }
        if let nearest = neighbors.first,
          neighbors.count == 1 || neighbors[1].0 - nearest.0 > 12,
          let neighbor = try? frame.item(nearest.1),
          !ContinuationPolicy.requiresSingleStep(neighbor.label) {
          spatial += "按当前坐标，" + word + "最近的同类候选 id " + String(nearest.1) + "，须结合画面核对。"
        }
      }
    }
    return spatial + "上轮最后点击的控件在当前界面对应 id \(item.id)，仅用于理解指代和相对位置。按当前画面判断选中状态，不要因此重复点击。"
  }
}

// An in-memory reference chain scoped to a single window. Preserve each
// utterance's original expiry. No screenshots, control handles or model replies.
struct PilotTurn {
  let window: WindowRef
  let goal: String
  let time: ContinuousClock.Instant
  let finished: Bool
  var anchor: PilotAnchor?
  private let earlier: [(text: String, time: ContinuousClock.Instant)]

  init(
    window: WindowRef, goal: String, time: ContinuousClock.Instant, finished: Bool = true,
    previous: Self? = nil
  ) {
    self.window = window
    self.goal = goal
    self.time = time
    self.finished = finished
    if let previous, previous.finished, previous.usable(in: window, at: time) {
      earlier = Array((previous.earlier + [(previous.goal, previous.time)]).suffix(2))
    } else {
      earlier = []
    }
  }
  func correctedSearch(_ utterance: String) -> String? {
    guard finished, SearchField.literalQuery(goal) != nil, !Spoken.negated(utterance),
      let marker = ["不对，我说的是", "不对我说的是", "我说的是", "改搜", "换个词搜", "重新搜一下"].first(where: utterance.hasPrefix)
    else { return nil }
    let word = Command.trim(String(utterance.dropFirst(marker.count)))
    let revised = "搜索 " + word
    guard let query = SearchField.literalQuery(revised), utterance.contains(query) else { return nil }
    return revised
  }
  private func usable(in target: WindowRef, at now: ContinuousClock.Instant) -> Bool {
    window.sameWindow(as: target) && time.duration(to: now) < .seconds(45)
      && goal.count <= 200 && Command.allowedTyping(goal)
  }
  func context(
    for target: WindowRef, at now: ContinuousClock.Instant = .now, following request: String = ""
  ) -> String? {
    guard usable(in: target, at: now),
      !["换个任务", "另外一件事", "换个话题", "新的任务", "不说这个", "不用管刚才"].contains(where: request.hasPrefix)
    else { return nil }
    let older = earlier.filter { $0.time.duration(to: now) < .seconds(45) }.map { $0.text }
    let related = older.isEmpty ? "" : "此前同一窗口的指令按时间从早到晚为" + String(reflecting: older) + "。"
    let state = finished ? "上一句已完成" : "上一句尚未完成，可能已有部分动作，先核对现状"
    return "历史只用于理解本句中的指代、补充和更正，禁止重做历史任务、据此授权或扩大范围。新任务忽略历史。"
      + related + state + "，上一句为" + String(reflecting: goal)
  }
}

// Only query WindowServer metadata here. No screen pixels are collected while
// idle. Skip Pilot panels, never skip past a protected app to operate behind it.
@MainActor enum ForegroundTarget {
  static func select(frontPID: pid_t?, own: pid_t, windows: [WindowRef], top: WindowRef?)
    -> WindowRef?
  {
    guard let frontPID else { return nil }
    if frontPID == own { return top }
    return windows.first(where: { $0.pid == frontPID })
  }
  static func resolve(_ windows: [WindowRef]) -> WindowRef? {
    let front = NSWorkspace.shared.frontmostApplication
    return select(
      frontPID: front?.processIdentifier, own: ProcessInfo.processInfo.processIdentifier,
      windows: windows.filter { WindowRef.supported($0.bundle) },
      top: windows.first.flatMap { WindowRef.supported($0.bundle) ? $0 : nil })
  }
}

// Only handle explicit navigation with unique targets locally. Hand an
// uncertain suffix to the planner on the same surface, without replaying clicks.
enum DirectNavigation: Equatable {
  case scroll(Int)
  case select(String)
  case click(String)

  init?(_ utterance: String) {
    guard !Spoken.negated(utterance), !utterance.contains("|"),
      !["不对", "说错", "不是", "除了", "如果", "别点", "直到", "除非", "顺便", "先别"].contains(where: utterance.contains)
    else { return nil }
    let text = Spoken.clean(Spoken.strip(utterance, ["嗯", "呃", "那个", "然后", "接下来", "接着", "再帮我", "再给我"]))
    switch text {
    case "再往下翻一点", "往下滑一点", "往下滚一点", "往下翻一点": self = .scroll(-180)
    case "再往上翻一点", "往上滑一点", "往上滚一点", "往上翻一点": self = .scroll(180)
    case "再往下滑", "往下翻", "往下翻一页", "往下滑一页", "下滑", "往下滑", "向下滑", "向下滚动", "往下滚动", "下翻一页", "向下翻页": self = .scroll(-420)
    case "再往上滑", "往上翻", "往上翻一页", "往上滑一页", "上滑", "往上滑", "向上滑", "向上滚动", "往上滚动", "上翻一页", "向上翻页": self = .scroll(420)
    default:
      let verbatim = text
      let switches = ["切换到", "切换至", "切到", "进入", "选中", "转到", "换到", "跳到", "切回到", "切回", "去看一下"]
      guard let prefix = (["点击一下", "点一下", "点击", "点按", "点开", "点"] + switches).first(where: verbatim.hasPrefix) else {
        return nil
      }
      var title = Command.trim(String(verbatim.dropFirst(prefix.count)))
      if title.hasSuffix("按钮") && title.count > 2 {
        title = Command.trim(String(title.dropLast(2)))
      }
      if title.hasPrefix("「"), title.hasSuffix("」") { title = String(title.dropFirst().dropLast()) }
      guard !title.isEmpty, title.count <= 48,
        !["然后", "接着", "并且", "，", ",", "。", "；", ";", "再点", "之后", "再把", "再去", "最后", "再切", "再选", "再打开", "再帮", "再给"].contains(where: title.contains),
        !["它", "这个", "那个", "那里", "这里", "右边那个", "左边那个"].contains(title),
        !ContinuationPolicy.requiresSingleStep(title)
      else { return nil }
      self = switches.contains(prefix) ? .select(title) : .click(title)
    }
  }

  // Parse every clause before the first click. A partial match never drops a
  // constraint, dictated payload or a later side effect. No app-specific routes.
  static func sequence(_ raw: String) -> [(String, Self)]? {
    guard raw.count <= 160, !Spoken.negated(raw),
      !["输入", "写入", "键入", "不对", "说错", "如果", "不要", "直到", "不是", "别", "“", "「", "《", "\""].contains(where: raw.contains)
    else { return nil }
    let normalized = raw.replacingOccurrences(
      of: #"(?:(?:然后|接着|随后)\s*再?|再(?=点|选中|切换到|切到|进入))"#,
      with: "\n", options: .regularExpression)
    let clauses = normalized.components(separatedBy: "\n").map(Command.trim)
    guard (2...3).contains(clauses.count) else { return nil }
    var result = [(String, Self)]()
    var seen = Set<String>()
    for clause in clauses {
      guard let step = Self(clause) else { return nil }
      let label: String
      switch step {
      case .scroll: return nil
      case .click(let title), .select(let title): label = title
      }
      guard NavigationMatch(label) != nil, !label.contains("|"),
        seen.insert(Launch.key(label)).inserted
      else { return nil }
      result.append((clause, step))
    }
    return result
  }

  struct Run {
    let completed: String?
    let remaining: String?
    let observation: PilotFrame?
  }

  @MainActor static func navigate(
    _ path: [(String, Self)], on surface: DesktopSurface,
    didPerform: (PilotAnchor?) -> Void
  ) async throws -> Run {
    var lastResult: String?
    for (index, part) in path.enumerated() {
      if index > 0 { try await Task.sleep(for: .milliseconds(85)) }
      var frame: PilotFrame?
      var target: PilotAnchor?
      var clicked = false
      let result: String?
      do {
        result = try await part.1.perform(on: surface, didRead: { frame = $0 }, didClick: {
          clicked = true
          target = $0
        })
      } catch is Reobserve {
        frame = nil
        result = nil
      }
      try Task.checkCancellation()
      guard let result else {
        // Only reuse a full observation if no input followed it. Its IDs are
        // valid only on this surface until the next read.
        let remaining = index == 0 ? nil : path.dropFirst(index).map { $0.0 }.joined(separator: "，然后")
        return Run(completed: nil, remaining: remaining, observation: frame?.image == nil ? nil : frame)
      }
      lastResult = result
      if case .scroll = part.1 { didPerform(nil) }
      else if clicked { didPerform(target) }
    }
    return Run(completed: path.count > 1 ? "已完成" + String(path.count) + "步导航" : lastResult,
               remaining: nil, observation: nil)
  }

  // OCR may append a single icon (e.g. a chevron recognized as a letter).
  // Keep the complete requested name. Never accept an extra word.
  static func matchesLabel(_ raw: String, _ title: String) -> Bool {
    let value = Launch.key(raw)
    let name = Launch.key(title)
    if value == name { return true }
    guard name.count >= 3, name.contains(where: { !$0.isASCII }), value.count == name.count + 1
    else { return false }
    return (value.hasPrefix(name) && value.last?.isASCII == true && value.last?.isLetter == true)
      || (value.hasSuffix(name) && value.first?.isASCII == true && value.first?.isLetter == true)
  }
  @MainActor func perform(on surface: DesktopSurface, didRead: (PilotFrame) -> Void = { _ in }, didClick: (PilotAnchor?) -> Void = { _ in })
    async throws -> String?
  {
    try Task.checkCancellation()
    switch self {
    case .scroll(let amount):
      try await surface.perform(.scroll(amount), in: PilotFrame(items: [], image: nil))
      return amount < 0 ? "已向下滚动" : "已向上滚动"
    case .click(let title), .select(let title):
      let selecting: Bool
      if case .select = self { selecting = true } else { selecting = false }
      let frame = try await surface.read(matching: NavigationMatch(title))
      didRead(frame)
      let matches = frame.items.filter { item in
        item.role != "text"
          && (item.label == title
            || (item.role == "visual" && Self.matchesLabel(item.label, title)))
      }
      if selecting, matches.count == 2,
        let side = matches.first(where: { $0.role == "visual" && ($0.center?.first ?? 999) < 230 }),
        let pos = side.center, ActionProof.title(title, in: frame, awayFrom: pos)
      {
        return "当前已在该页面"
      }
      guard matches.count == 1, let item = matches.first,
        ["AXButton", "AXTab", "AXRadioButton", "AXCheckBox", "AXLink", "AXRow", "AXCell", "visual"]
          .contains(item.role),
        !ContinuationPolicy.requiresSingleStep(item.label)
      else { return nil }
      if selecting {
        if item.role == "AXCheckBox" { return nil }
        if item.selected == true { return "当前已经选中" }
        if item.role == "visual" {
          guard let center = item.center, center.count == 2, center[0] < 260 || center[1] < 200
          else { return nil }
          if ActionProof.title(title, in: frame, awayFrom: center) { return "当前已在该页面" }
        }
      }
      try Task.checkCancellation()
      let step = DesktopStep.click(item.id)
      try await surface.perform(step, in: frame)
      didClick(PilotAnchor(step, in: frame))
      if selecting { return "已点按「" + title + "」" }
      return "已点击「" + title + "」"
    }
  }
}

// Resolve partial speech locally. Only a committed launch clause followed by
// a continuation can start an application ahead of the rest of the turn.
@MainActor struct VoicePreparation {
  let transcript: String
  let target: PilotTarget
  let route: VisualRoute
  let application: Launch?
  let driver: WindowDriver?
  init(_ text: String, target: PilotTarget, pinned: WindowRef?, manager: WindowManager) {
    transcript = text
    self.target = target
    route = VisualRoute.decide(text, target: target, followUp: nil, demo: false)
    switch route {
    case .open(let app): application = app
    case .task(let app): application = app
    default: application = nil
    }
    guard case .task = route, target != .whiteboard else {
      driver = nil
      return
    }
    let foreground = ForegroundTarget.resolve(WindowRef.list(includingProtected: true))
    guard let foreground, target != .pinned || pinned?.sameWindow(as: foreground) == true,
      application.map({ manager.running($0)?.processIdentifier == foreground.pid }) ?? true,
      let prepared = try? WindowDriver(foreground), prepared.valid()
    else {
      driver = nil
      return
    }
    driver = prepared
  }

  static func launchClause(committed: String, current: String) -> Launch? {
    let stable = Command.trim(committed)
    let now = Command.trim(current)
    guard !stable.isEmpty, now.hasPrefix(stable), !Spoken.negated(now),
      !["说错了", "我说的是", "不是"].contains(where: now.contains),
      !["不对", "算了", "取消", "等一下", "别", "停止", "改成", "换成", "如果", "假如", "能不能"].contains(
        where: now.contains),
      let (app, tail) = Launch.parse(stable), app != .pad, app.path != nil,
      let (latest, rest) = Launch.parse(now), latest == app,
      ["然后", "接着", "并且", "再帮我", "并在"].contains(where: rest.hasPrefix),
      tail.isEmpty || ["然后", "接着", "并且", "再帮我", "并在"].contains(tail)
    else { return nil }
    return app
  }
}
