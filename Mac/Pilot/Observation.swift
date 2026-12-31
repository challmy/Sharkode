import AppKit

// Only compare observations within the same task. The system can assign
// different handles to the same controls between reads.
extension PilotFrame {
  func uniqueEditor(completeScan: Bool) -> Int? {
    guard completeScan else { return nil }
    let editors = items.filter {
      ["AXTextField", "AXTextArea", "AXComboBox"].contains(
        $0.role.replacingOccurrences(of: " focused", with: ""))
    }
    return editors.count == 1 ? editors.first?.id : nil
  }
  func canRebind(_ id: Int) -> Bool {
    guard window != nil, let item = try? item(id), ["AXButton", "AXTab"].contains(item.role),
      !ContinuationPolicy.requiresSingleStep(item.label), item.center?.count == 2
    else { return false }
    return items.filter { Launch.key($0.label) == Launch.key(item.label) }.count == 1
  }
  func rebound(_ id: Int, in fresh: PilotFrame) -> Int? {
    guard let window, fresh.window?.sameWindow(as: window) == true, canRebind(id),
      let previous = try? item(id),
      items.elementsEqual(fresh.items, by: { $0.role == $1.role && $0.label == $1.label }),
      let next = fresh.items.first(where: { $0.label == previous.label }),
      next.center != previous.center, fresh.canRebind(next.id)
    else { return nil }
    return next.id
  }
  func sameView(as other: PilotFrame) -> Bool {
    visualSearch == other.visualSearch && image == other.image
      && items.elementsEqual(other.items) {
        $0.role == $1.role && $0.label == $1.label && $0.selected == $1.selected
      }
  }
}

// A cheap local check between the executor and the next planner call.
// Do not ask the model to navigate a stale view while the UI is updating.
@MainActor enum Observation {
  // A single composite works with both single-image API adapters. The
  // executor always uses the original current frame, never this comparison.
  nonisolated static func comparison(_ before: Data, _ after: Data) -> Data? {
    func decode(_ bytes: Data) -> CGImage? {
      guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    guard let a = decode(before), let b = decode(after), a.width == b.width, a.height == b.height
    else { return nil }
    return renderPair(a, b)
  }
  nonisolated static func renderPair(_ a: CGImage, _ b: CGImage) -> Data? {
    let scale = min(1, 960.0 / Double(max(a.width, a.height)))
    let w = max(1, Int(Double(a.width) * scale))
    let h = max(1, Int(Double(a.height) * scale))
    guard
      let canvas = CGContext(
        data: nil, width: w * 2, height: h, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    canvas.draw(a, in: CGRect(x: 0, y: 0, width: w, height: h))
    canvas.draw(b, in: CGRect(x: w, y: 0, width: w, height: h))
    guard let image = canvas.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(
      using: .jpeg, properties: [.compressionFactor: 0.85])
  }
  static func condition(label: String?, proof: String?) -> NavigationMatch? {
    if let proof { return NavigationMatch(proof, evidence: true) }
    return label.flatMap { NavigationMatch($0) }
  }
  static func afterAction(
    _ old: PilotFrame, on surface: DesktopSurface, settle: Bool = false,
    waitingFor label: String? = nil,
    evidence: String? = nil
  ) async throws -> PilotFrame {
    if settle { try await Task.sleep(for: .milliseconds(240)) }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
    let match = condition(label: label, proof: evidence)
    for delay in (match == nil ? [65, 90] : [35, 75]) {
      try await Task.sleep(for: .milliseconds(delay))
      let fresh = try await surface.read(matching: match)
      try Task.checkCancellation()
      // An animated transition can change pixels before the next control exists.
      // Reuse the normal observation budget, without dispatching the click again.
      let ready = match == nil || match?.target(in: fresh.items) != nil
      if ready || ContinuousClock.now >= deadline {
        return fresh
      }
    }
    try await Task.sleep(for: .milliseconds(140))
    return try await surface.read()
  }
}

// The model transport, voice endpointing and this single read can be in flight
// together. Only the executor ever holds a dispatch permit. A frame is consumed
// once, and never after its target handles have been superseded by a later scan.
@MainActor final class ReadAhead {
  private var pending: Task<(PilotFrame, ContinuousClock.Instant), Error>?
  var hasPending: Bool { pending != nil }
  func start(on surface: DesktopSurface) {
    guard pending == nil else { return }
    pending = Task {
      try await Task.sleep(for: .milliseconds(65))
      let frame = try await surface.read()
      try Task.checkCancellation()
      return (frame, .now)
    }
  }
  func cancel() {
    pending?.cancel()
    pending = nil
  }
  func next(
    _ before: PilotFrame, on surface: DesktopSurface, settle: Bool = false,
    label: String? = nil, proof: String? = nil
  ) async throws -> PilotFrame {
    if let job = pending {
      pending = nil
      let (frame, at) = try await withTaskCancellationHandler {
        try await job.value
      } onCancel: {
        job.cancel()
      }
      try Task.checkCancellation()
      let match = Observation.condition(label: label, proof: proof)
      if !settle, at.duration(to: .now) < .milliseconds(180),
        match == nil || match?.target(in: frame.items) != nil
      {
        return frame
      }
    }
    return try await Observation.afterAction(
      before, on: surface, settle: settle,
      waitingFor: label, evidence: proof)
  }
}

// A cropped pair is for read-only verification. Its coordinates must never be
// interpreted as window coordinates. Bound both compute cost and transmitted area.
struct VisualChange: Sendable {
  let pair: Data
  let area: CGRect
  nonisolated static func local(_ a: Data, _ b: Data) -> Self? {
    func decode(_ data: Data) -> CGImage? {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    guard a != b, let old = decode(a), let new = decode(b),
      old.width == new.width, old.height == new.height,
      old.width >= 256, old.height >= 160
    else { return nil }
    let w = min(192, old.width)
    let h = min(144, old.height)
    func grid(_ image: CGImage) -> [UInt8]? {
      var bytes = [UInt8](repeating: 0, count: w * h * 4)
      let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard
          let ctx = CGContext(
            data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
      }
      return ok ? bytes : nil
    }
    guard !Task.isCancelled, let first = grid(old), let last = grid(new) else { return nil }
    var minX = w
    var minY = h
    var maxX = 0
    var maxY = 0
    var count = 0
    for i in 0..<(w * h) {
      let offset = 4 * i
      if (0..<3).contains(where: { abs(Int(first[offset + $0]) - Int(last[offset + $0])) > 20 }) {
        minX = min(minX, i % w)
        maxX = max(maxX, i % w)
        minY = min(minY, i / w)
        maxY = max(maxY, i / w)
        count += 1
      }
    }
    guard count >= 18, !Task.isCancelled else { return nil }
    let sx = CGFloat(old.width) / CGFloat(w)
    let sy = CGFloat(old.height) / CGFloat(h)
    let bounds = CGRect(x: 0, y: 0, width: old.width, height: old.height)
    let area = CGRect(
      x: CGFloat(minX) * sx, y: CGFloat(minY) * sy,
      width: CGFloat(maxX - minX + 1) * sx, height: CGFloat(maxY - minY + 1) * sy
    )
    .insetBy(dx: -max(32, sx * 6), dy: -max(28, sy * 6)).integral.intersection(bounds)
    guard area.width * area.height < bounds.width * bounds.height * 0.42,
      let left = old.cropping(to: area), let right = new.cropping(to: area),
      let bytes = Observation.renderPair(left, right), bytes.count < b.count
    else { return nil }
    return Self(
      pair: bytes,
      area: CGRect(
        x: area.minX / bounds.width, y: area.minY / bounds.height,
        width: area.width / bounds.width, height: area.height / bounds.height))
  }
}

// Local success requires an explicit stopping condition, never a guessed match
// against untrusted screen text. An existing label cannot prove a transition.
struct StopEvidence {
  let label: String
  init?(_ raw: String) {
    let text = Command.trim(raw)
    // ASR rarely includes quotation marks. Require a separate stop clause
    // and a short literal label. Never interpret dictated content as a rule.
    if !["输入", "填写", "写入", "粘贴", "翻译", "发送", "打字"].contains(where: text.contains),
      let clause = text.firstMatch(
        of:
          #/(?:^|[，,。；;]|然后)\s*(?:直到看到|看到|等到)\s*([\p{Script=Han}a-zA-Z0-9 _.-]{2,32})\s*(?:就停|就停止|就行|为止)$/#
      )
    {
      let value = Command.trim(String(clause.1))
      if value.count >= 2 && Command.allowedTyping(value) {
        label = value
        return
      }
    }
    guard
      let match = text.range(
        of: #"(?:^|[，,。；;])(?:直到(?:看到|出现)|看到|等到)[「“]([^」”]{2,45})[」”](?:就停|就停止|就行|为止)$"#,
        options: .regularExpression)
    else { return nil }
    let part = text[match]
    guard let left = part.firstIndex(where: { "「“".contains($0) }),
      let right = part.lastIndex(where: { "」”".contains($0) }), left < right
    else { return nil }
    let value = String(part[part.index(after: left)..<right])
    guard Command.allowedTyping(value) else { return nil }
    label = value
  }
  func matches(_ frame: PilotFrame, earlier: Set<String>, on surface: DesktopSurface) async throws
    -> Bool
  {
    guard !earlier.contains(label), frame.items.contains(where: { $0.label == label }) else {
      return false
    }
    guard try await surface.confirm(label, after: frame) else {
      throw LabError("目标文字出现后又消失了。已停下，请核对当前窗口。")
    }
    return true
  }
}

// A switch can succeed without introducing any new words. Tie proof to the
// item just clicked, not a global pixel change or a label already in the list.
extension PilotFrame.Item {
  var playButton: Bool {
    role == "visualPlay"
      || (role == "AXButton" && ["播放", "继续播放", "play", "resume"].contains(Launch.key(label)))
  }
  var pauseButton: Bool {
    role == "visualPause"
      || (role == "AXButton" && ["暂停", "暂停播放", "pause"].contains(Launch.key(label)))
  }
  func near(_ point: [Int], dx: Int = 16, dy: Int = 16) -> Bool {
    guard let center, center.count == 2, point.count == 2 else { return false }
    return abs(center[0] - point[0]) <= dx && abs(center[1] - point[1]) <= dy
  }
}
extension PilotFrame {
  func target(_ action: DesktopStep) -> Item? {
    switch action {
    case .click(let id): return try? item(id)
    case .point(let x, let y):
      let hits = items.filter { $0.bounds?.contains(CGPoint(x: x, y: y)) == true }
      if !hits.isEmpty {
        let controls = hits.filter { $0.isGroundable && $0.role != "AXCell" }
        if controls.count == 1 { return controls[0] }
        return hits.count == 1 ? hits[0] : nil
      }
      let close = items.filter { $0.near([x, y], dx: 26, dy: 13) }
      return close.count == 1 ? close.first : nil
    default: return nil
    }
  }
  func guardPlayback(_ action: DesktopStep, goal: String) throws {
    guard !isDialog, PlaybackGlyph.requested(goal) else { return }
    let target = target(action)
    if target?.pauseButton == true {
      throw Reobserve(reason: "目标是暂停键。先核对是否已经在播放，不能再次切换。")
    }
    if ["全部播放", "播放全部", "继续播放", "恢复播放", "播放列表"].contains(where: goal.contains) { return }
    if let target, ["播放全部","全部播放","playall"].contains(Launch.key(target.label)) {
      throw Reobserve(reason:"这是整组操作，请按指定条目核对行内按钮。")
    }
    let map = PilotGrounding(self)
    let selection = map.resolve(goal, group: "playback")
    if case .point(let x, let y) = action, target == nil {
      let icons = items.filter { ($0.playButton || $0.pauseButton) && $0.near([x,y], dx: 26,dy: 16) }
      if !icons.isEmpty { throw Reobserve(reason: "坐标附近有多个候选。请按所属条目选择当前控件编号。") }
      if case .unique = selection {
        throw Reobserve(reason: "画面里有目标关联的操作入口。请复核条目，使用本次控件编号。")
      }
    }
    guard let target else { return }
    if target.playButton {
      switch selection {
      case .unique(let match):
        guard match.action.id == target.id else {
          throw Reobserve(reason: "按钮不属于指定条目。请在新画面核对条目与对应的操作编号，不能使用其他行或分区按钮。")
        }
      case .ambiguous:
        throw Reobserve(reason: "多个条目都符合名称。核对版本或其他限定信息，无法区分时请询问。")
      case .unbound:
        throw Reobserve(reason: "找到了目标文字，但没有确认对应入口。检查行内控件，不要使用分区或全局按钮。")
      case .unknown:
        // An explicit object plus a collection of identical actions is not
        // enough to safely guess a row when every anchor is missing.
        if items.filter({ $0.playButton }).count > 1,
          goal.contains(where: { "《「“".contains($0) }) {
          throw Reobserve(reason: "未辨认出指定名称所属的条目，请重新查找或核对名称。")
        }
      }
      return
    }
    guard target.center?.count == 2, target.isObjectLabel || target.role == "AXButton",
      Launch.key(target.label).count >= 2, Launch.key(goal).contains(Launch.key(target.label))
    else { return }
    if case .unique(let match) = selection,
      match.labels.contains(where: { $0.id == target.id }) {
      throw Reobserve(reason: "这是标题。请核对同一行的操作编号，不能重复点标题。")
    }
  }
}

struct ActionProof {
  let target: PilotFrame.Item
  let playback: Bool
  let window: WindowRef?
  let titleWasPresent: Bool
  let playbackOwner: Set<String>
  static func title(_ label: String, in frame: PilotFrame, awayFrom pos: [Int]) -> Bool {
    frame.items.contains { item in
      guard
        item.label == label
          || (item.role == "visual" && Launch.key(item.label) == Launch.key(label)),
        let center = item.center, center[1] < 180, center[0] > 240,
        item.role == "text" || item.role == "visual" || item.role == "AXHeading"
      else { return false }
      return abs(center[0] - pos[0]) > 120 && center[0] > pos[0]
    }
  }
  init?(_ step: DesktopStep, goal: String, in frame: PilotFrame) {
    guard let item = frame.target(step), let pos = item.center, pos.count == 2,
      !Spoken.negated(goal),
      !["然后", "接着", "之后", "顺便", "并", "再", "同时", "直到", "就停", "就行"].contains(where: goal.contains)
    else { return nil }
    playback = item.playButton && PlaybackGlyph.requested(goal)
    if playback {
      let map = PilotGrounding(frame)
      guard case .unique(let binding) = map.resolve(goal, group: "playback"),
        binding.action.id == item.id else { return nil }
      let intent = Launch.key(goal)
      playbackOwner = binding.keys.filter { $0.count >= 2 && intent.contains($0) }
      guard !playbackOwner.isEmpty else { return nil }
    } else {
      playbackOwner = []
      let label = Launch.key(item.label)
      let task = Launch.key(goal)
      guard ["切换到", "切到", "切换至", "选中", "选择", "转到", "进入", "打开"].contains(where: task.contains),
        label.count >= 2, !ContinuationPolicy.requiresSingleStep(item.label),
        ["", "会话", "对话", "聊天", "标签页", "窗口", "页面", "项目", "频道"].contains(where: {
          task.hasSuffix(label + $0)
        }),
        item.selected != true,
        frame.items.filter({ $0.label == item.label && $0.role != "text" }).count <= 1
      else { return nil }
    }
    target = item
    window = frame.window
    titleWasPresent = Self.title(item.label, in: frame, awayFrom: pos)
  }
  func matched(_ frame: PilotFrame) -> Bool {
    guard frame.window == window, let pos = target.center else { return false }
    if playback {
      let same = PilotGrounding(frame).bindings.filter {
        $0.action.pauseButton && $0.action.near(pos, dx: 10, dy: 12)
          && playbackOwner.isSubset(of: $0.keys)
          && playbackOwner.isSubset(of: Set($0.labels.filter { $0.id > 0 }.map { Launch.key($0.label) }))
      }
      return same.count == 1
    }
    let same = frame.items.filter {
      ($0.label == target.label
        || (target.role == "visual" && $0.role == "visual"
          && Launch.key($0.label) == Launch.key(target.label)))
        && $0.near(pos, dx: 33, dy: 20)
    }
    guard same.count == 1, let active = same.first else { return false }
    if active.selected == true { return true }
    return !titleWasPresent && Self.title(target.label, in: frame, awayFrom: pos)
  }
  @MainActor func verify(on surface: DesktopSurface) async throws -> String? {
    let match = playback ? nil : NavigationMatch(target.label)
    for delay in [65, 135] {
      try await Task.sleep(for: .milliseconds(delay))
      let fresh = try await surface.read(matching: delay == 65 ? match : nil)
      try Task.checkCancellation()
      guard matched(fresh) else { continue }
      try await Task.sleep(for: .milliseconds(65))
      let next = try await surface.read(matching: fresh.image == nil ? match : nil)
      try Task.checkCancellation()
      if matched(next) { return playback ? "播放键已变为暂停键" : "已切换到「" + target.label + "」" }
      break
    }
    return nil
  }
}

// One press, one speculative result. Only a final transcript can consume it.
// A revision invalidates the job even if speech later returns to identical words.
@MainActor final class SpeechPreview<Value> {
  private var generation = UUID()
  private var task: Task<Void, Never>?
  private var text = ""
  private var prepared: (Value, ContinuousClock.Instant)?

  func update(_ raw: String, prepare: @escaping @MainActor (String) async -> Value?) {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard key != text else { return }
    cancel()
    guard (2...800).contains(key.count), !Command.stopPhrase(key) else { return }
    text = key
    let id = generation
    task = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
      guard !Task.isCancelled, let value = await prepare(key),
        !Task.isCancelled, self?.generation == id else { return }
      self?.prepared = (value, .now)
    }
  }
  func consume(_ final: String, now: ContinuousClock.Instant = .now) -> Value? {
    defer { cancel() }
    guard text == final.trimmingCharacters(in: .whitespacesAndNewlines),
      let (value, at) = prepared, at.duration(to: now) < .seconds(2) else { return nil }
    return value
  }
  func cancel() {
    generation = UUID()
    task?.cancel()
    task = nil
    text = ""
    prepared = nil
  }
}
