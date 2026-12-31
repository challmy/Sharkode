import AppKit

// Test-only native UI, backed by the loopback server. Control numbers change
// every read so a plan cannot replay an earlier control ID on the next screen.
@MainActor private final class TestEditor: NSObject, DesktopSurface {
  let name = "Editor " + UUID().uuidString.prefix(5)
  let host: NSWindow
  let pane = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 155))
  let endpoint: NSTextField = NSTextField(string: "")
  let base: String
  var button: NSButton!
  var state = "空白"
  var movedBeforeClick = false
  var reads = 0
  var sends = 0
  var interruptAtSend = false
  var touched = [String]()
  var currentID = 0
  var interimReads = 0
  var replaceAfterRead: Int?
  var offerSend = false
  init(base: String) {
    self.base = base
    host = NSWindow(
      contentRect: NSRect(x: -4200, y: -4100, width: 380, height: 155), styleMask: [.titled],
      backing: .buffered, defer: false)
    super.init()
    host.contentView = pane
    host.isReleasedWhenClosed = false
    button = NSButton(title: "添加", target: self, action: #selector(clicked))
    button.frame = CGRect(x: 40, y: 20, width: 180, height: 40)
    pane.addSubview(button)
    endpoint.frame = CGRect(x: 16, y: 80, width: 338, height: 35)
    host.orderFront(nil)
  }
  @objc func clicked() {
    switch state {
    case "空白":
      state = "选择类型"
      button.title = "HTTP 接口"
    case "选择类型":
      state = "新建表单"
      button.title = "发送"
      pane.addSubview(endpoint)
    case "新建表单": state = "待发送"
    default: break
    }
  }
  func read() async throws -> PilotFrame {
    reads += 1
    currentID = Int.random(in: 100...999)
    var list = [
      PilotFrame.Item(id: currentID, role: "AXButton", label: button.title),
      .init(id: 1, role: "text", label: state),
    ]
    if state == "选择类型" {
      if interimReads > 0 {
        interimReads -= 1
        list = [.init(id: 1, role: "text", label: "载入中")]
      }
      if let replaceAfterRead, reads >= replaceAfterRead {
        list[0] = .init(id: currentID, role: "AXButton", label: "其它选项")
      }
      if offerSend { list.append(.init(id: 2, role: "AXButton", label: "发送")) }
    }
    if endpoint.superview != nil {
      list.append(
        .init(
          id: currentID + 1, role: "AXTextField",
          label: endpoint.stringValue.isEmpty ? "地址" : endpoint.stringValue))
    }
    return PilotFrame(items: list, image: nil)
  }
  func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
    switch step {
    case .click(let number):
      if number == currentID + 1 && endpoint.superview != nil {
        host.makeFirstResponder(endpoint)
        state = "输入地址"
        return
      }
      guard number == currentID else { throw LabError("stale") }
      if button.title == "发送" && !movedBeforeClick {
        movedBeforeClick = true
        throw Reobserve(reason: "fixture moved before click")
      }
      touched.append(button.title)
      if button.title == "发送" {
        guard !interruptAtSend else { throw CancellationError() }
      }
      guard button.sendAction(button.action, to: button.target) else {
        throw LabError("button dispatch")
      }
      if state == "待发送" {
        guard endpoint.stringValue == base + "/ping", base.hasPrefix("http://127.0.0.1:") else {
          throw LabError("target")
        }
        sends += 1
        let (data, response) = try await URLSession.shared.data(
          from: URL(string: endpoint.stringValue)!)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
          String(decoding: data, as: UTF8.self) == "pong"
        else { throw LabError("ping") }
        state = "200 pong"
      }
    case .type(let text):
      guard state == "输入地址", let editor = endpoint.currentEditor() as? NSTextView else {
        throw LabError("focus")
      }
      editor.insertText(text, replacementRange: NSRange(location: 0, length: 0))
      host.makeFirstResponder(nil)
      state = "新建表单"
    default: throw LabError("unexpected")
    }
  }
}

@MainActor final class DelayedSurface: DesktopSurface {
  let name = "Delayed"
  var reads = 0
  func read() async throws -> PilotFrame {
    reads += 1
    return PilotFrame(
      items: [.init(id: reads, role: "AXButton", label: reads < 4 ? "Next" : "Complete")],
      image: nil)
  }
  func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
    fatalError("unexpected action")
  }
}

@MainActor enum DesktopCheck {
  static func testGemini(_ base: String) async throws {
    for endpoint in [
      "ws://example.com/live", "wss://a:b@example.com/live", "wss://example.com/live?key=x",
    ] {
      precondition((try? GeminiProfile(endpoint: endpoint, key: "mock-live").request()) == nil)
    }
    let profile = GeminiProfile(
      endpoint: base.replacingOccurrences(of: "http:", with: "ws:") + "/gemini-live",
      key: "mock-live")
    var bearer = profile
    bearer.bearer = true
    let request = try bearer.request()
    precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer mock-live")
    precondition(request.value(forHTTPHeaderField: "x-goog-api-key") == nil)
    let editor = TestEditor(base: base)
    let tools = LiveTools()
    tools.surface = editor
    let live = try GeminiLive(profile, tools: tools)
    let (stream, pipe) = AsyncThrowingStream<Data, Error>.makeStream()
    defer {
      live.close()
      pipe.finish()
      editor.host.orderOut(nil)
    }
    var displayed = [String]()
    var outputs = [String]()
    var cancelled = false
    var interrupted = false
    var finished = false
    var failure: Error?
    live.onFailure = { failure = $0 }
    live.onEvent = { kind, text in
      if kind == "output" { outputs.append(text) }
      if kind == "interrupted" { interrupted = true }
      if kind == "output" && text == "测试通过" { finished = true }
    }
    tools.display = { displayed.append($0) }
    tools.open = { _ in
      pipe.yield(Data(repeating: 5, count: 640))
      do { try await Task.sleep(for: .seconds(6)) } catch {
        cancelled = true
        throw error
      }
      return editor
    }
    let bitmap = editor.pane.bitmapImageRepForCachingDisplay(in: editor.pane.bounds)!
    editor.pane.cacheDisplay(in: editor.pane.bounds, to: bitmap)
    let jpeg = try LiveTools.jpeg(bitmap.representation(using: .png, properties: [:])!)
    try await live.link.connect()
    live.start(stream) { jpeg }
    pipe.yield(Data(repeating: 5, count: 640))
    for _ in 0..<360 where !finished && failure == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    if let failure { throw failure }
    precondition(finished && cancelled && interrupted && outputs == ["完成", "测试", "测试通过"])
    precondition(tools.surface === editor)
    let found = try await tools.call("find", ["target": "发送"])
    precondition(found["found"] as? Bool == true)
    let unauthorized = try? await tools.call("act", ["action": "script", "value": "test"])
    precondition(unauthorized == nil)
    precondition(
      editor.touched == ["添加", "HTTP 接口"] && !displayed.contains("不要执行") && displayed.last == "继续")
    print(
      "PASS: Gemini Live WebSocket setup, synthetic PCM + JPEG, native clicks, dedup, tool results, text-only output, ignored audio and thoughts, barge-in"
    )
  }
  @MainActor final class Deck: DesktopSurface {
    let name = "Deck-" + UUID().uuidString
    var moves = 0
    func read() async throws -> PilotFrame {
      let canvas = NSImage(size: NSSize(width: 320, height: 200))
      canvas.lockFocus()
      NSColor.white.setFill()
      NSRect(x: 0, y: 0, width: 320, height: 200).fill()
      (moves == 0 ? NSColor.red : NSColor.blue).setFill()
      NSRect(x: 135, y: 20, width: 145, height: 160).fill()
      canvas.unlockFocus()
      let bytes = NSBitmapImageRep(data: canvas.tiffRepresentation!)!.representation(
        using: .png, properties: [:])!
      return PilotFrame(items: [], image: bytes)
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      guard step == .scrollAt(680, 510, -70), moves == 0 else {
        throw LabError("wrong pane or overshoot")
      }
      moves += 1
    }
  }
  @MainActor final class Document: DesktopSurface {
    let name = "Journal-" + UUID().uuidString
    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 200))
    var writes = 0
    var readable = true
    func read() async throws -> PilotFrame {
      PilotFrame(
        items: [.init(id: 1, role: "AXTextArea focused", label: writes == 0 ? "正文" : "已写")],
        image: nil)
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      guard case .type(let text) = step, writes == 0 else { throw LabError("Unexpected replay") }
      writes += 1
      field.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    }
    func verifyInsertion(_ text: String) async throws -> Bool {
      readable && WindowDriver.matchesInsertion(text, at: 0, in: field.string)
    }
  }
  @MainActor final class Trail: DesktopSurface {
    let name = "Atlas"
    var actions = 0
    var reads = 0
    var moved = false
    var moveOnce = false
    var changeScene = false
    var samples = 0
    func sceneChanged(since frame: PilotFrame) async throws -> Bool {
      samples += 1
      return changeScene
    }
    var discoveries = 0
    func discover() async throws -> [String] {
      discoveries += 1
      return ["导航区 → 入口"]
    }
    var transient = false
    var extraLabel = false
    var duplicate = false
    var conditionalReads = 0
    func read(matching match: NavigationMatch?) async throws -> PilotFrame {
      if match != nil { conditionalReads += 1 }
      return try await read()
    }
    func read() async throws -> PilotFrame {
      reads += 1
      let label = ["入口", "合集", "查看详情", "详情已载入"][actions]
      let value = transient && actions == 3 && reads >= 5 ? "已返回" : label
      if extraLabel, actions == 3 {
        return PilotFrame(
          items: [
            .init(id: 64, role: "text", label: value), .init(id: 72, role: "text", label: "详情正文"),
          ], image: nil,
          window: WindowRef(id: 41, pid: 18, box: .zero, name: name, bundle: "org.test.trail"))
      }
      return PilotFrame(
        items: [
          .init(
            id: reads, role: actions == 3 ? "text" : "AXButton",
            label: value, center: [moved ? 410 : 380, 500])
        ]
          + (duplicate && actions == 1
            ? [.init(id: reads + 30, role: "AXButton", label: "选集")] : []),
        image: nil,
        window: WindowRef(id: 41, pid: 18, box: .zero, name: name, bundle: "org.test.trail"))
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      guard actions < 3, step == .click(reads) else { throw LabError("Unexpected action") }
      if moveOnce && !moved {
        moved = true
        throw Reobserve(reason: "移动中")
      }
      actions += 1
    }
  }

  @MainActor final class LayoutTrial: DesktopSurface {
    let name = "Canvas"
    let display = CGRect(x: -1600, y: 28, width: 1600, height: 940)
    var moves = 0
    var reads = 0
    var refuse = false
    var actual = CGRect(x: -1000, y: 100, width: 850, height: 450)
    func read() async throws -> PilotFrame {
      reads += 1
      return PilotFrame(
        items: [
          .init(
            id: 1, role: "text",
            label: WindowLayout.describe(actual, in: display))
        ], image: nil)
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      guard case .layout(let layout) = step, moves == 0 else { throw LabError("unexpected move") }
      moves += 1
      if !refuse { actual = layout.frame(visible: display) }
    }
    func matchesLayout(_ layout: WindowLayout, after frame: PilotFrame) throws -> Bool {
      layout.matches(actual, in: display)
    }
  }
  @MainActor final class DragSurface: DesktopSurface {
    let name = "隔离画板"
    let image = DeltaTrial().initial
    var actions = [DesktopStep]()
    var navigation = false
    var reads = 0
    func read() async throws -> PilotFrame {
      reads += 1
      if navigation {
        return PilotFrame(
          items: actions.isEmpty
            ? [.init(id: 7, role: "AXTab", label: "详情")]
            : [.init(id: 13, role: "text", label: "可用额度二十元")], image: nil)
      }
      return PilotFrame(
        items: [.init(id: reads, role: "text", label: actions.isEmpty ? "卡片" : "已归档")], image: image
      )
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      guard actions.isEmpty, step == (navigation ? .click(7) : .drag(100, 400, 700, 400)) else {
        throw LabError("额外操作")
      }
      actions.append(step)
    }
  }
  static func verificationChecks(_ base: String) async throws {
    for mode in ["drag", "observe", "navobserve"] {
      let ui = DragSurface()
      ui.navigation = mode == "navobserve"
      let api = try Service(
        address: base, model: "fixture-" + mode, key: "mock-credential", wire: .chat, stream: false)
      var observed = false
      let answer = try await DesktopLoop.run(
        goal: ui.navigation ? "进入详情查看可用额度" : mode == "drag" ? "把卡片拖到归档区" : "这页有几张卡片", surface: ui,
        service: api,
        workspace: { first in
          observed = first?.contains("observe") == true
          return "读屏"
        }, progress: { _ in })
      if mode == "drag" {
        precondition(!observed && ui.actions.count == 1 && ui.reads > 1 && answer.contains("已归档"))
      } else if ui.navigation {
        precondition(observed && ui.actions == [.click(7)] && ui.reads > 1 && answer == "读屏")
      } else {
        precondition(observed && ui.actions.isEmpty && answer == "读屏")
      }
    }
    print("PASS: isolated drag, observe, and navigate then observe")
    precondition((try? DesktopStep.decode(#"{"action":"expect","value":"未执行"}"#)) == nil)
    for bad in [false, true] {
      let trial = LayoutTrial()
      trial.refuse = bad
      let api = try Service(
        address: base, model: "fixture-loop-layout", key: "mock-credential", wire: .chat)
      let ref = WindowRef(id: 1, pid: 2, box: trial.actual, name: trial.name, bundle: "org.test")
      let older = PilotTurn(window: ref, goal: "调整当前窗口", time: .now)
      let recent = PilotTurn(window: ref, goal: "高度减半", time: .now, previous: older)
      do {
        let result = try await DesktopLoop.run(
          goal: "把刚才那个再往左一点", surface: trial, service: api,
          context: recent.context(for: ref), progress: { _ in })
        precondition(!bad && result.contains("已核对"))
      } catch let error as LabError {
        precondition(bad && error.message.contains("没有完全"))
      }
      precondition(trial.reads == 1 && trial.moves == 1)
    }
    print("PASS: layout and prior context, local verification, refused resize never replayed")
    for wire in Wire.allCases {
      for mode in ["fourth", "changing", "valid", "expect"] {
        let trail = Trail()
        trail.transient = mode == "changing"
        let api = try Service(
          address: base, model: "fixture-loop-bench-" + mode,
          key: "mock-credential", wire: wire, stream: wire == .chat)
        var plans = 0
        do {
          let result = try await DesktopLoop.run(
            goal: "找到合集里的详情", surface: trail,
            service: api, onPlan: { plans += 1 }, progress: { _ in })
          if mode == "changing" {
            precondition(plans == 2 && trail.actions == 3 && result == "结果已变化")
          } else {
            precondition(
              ["valid", "expect"].contains(mode) && plans == 1 && result.contains("详情已载入")
                && trail.actions == 3)
          }
        } catch let error as LabError {
          guard ["changing", "fourth"].contains(mode), trail.actions <= 3 else { throw error }
          if mode == "changing" {
            precondition(plans == 2 && trail.actions == 3 && error.message.contains("变化"))
          }
          if mode == "fourth" {
            precondition(plans == 1 && !error.message.contains("Unexpected action"))
          }
        }
      }
    }
    print(
      "PASS: three navigations plus proof on both transports, no fourth action, transient result rejected"
    )
    for wire in Wire.allCases {
      for mode in [
        "aliases", "miss", "danger", "fourth", "broken", "duplicate", "replay", "final", "list",
        "list-gone",
      ] {
        let trail = Trail()
        trail.duplicate = mode == "duplicate"
        trail.extraLabel = mode.hasPrefix("list")
        trail.transient = mode == "list-gone"
        let service = try Service(
          address: base, model: "fixture-loop-route-" + mode, key: "mock-credential", wire: wire,
          stream: wire == .chat)
        var plans = 0
        do {
          let answer = try await DesktopLoop.run(
            goal: "找出收藏项目中的详情", surface: trail, service: service, onPlan: { plans += 1 },
            progress: { _ in })
          switch mode {
          case "aliases":
            precondition(plans == 1 && trail.actions == 3 && answer.contains("详情已载入"))
            precondition(trail.conditionalReads == 3 && trail.reads == 5)
          case "final", "list":
            precondition(plans == 2 && trail.actions == 3 && answer.contains("详情已载入"))
          case "miss", "duplicate":
            precondition(plans == 2 && trail.actions == 1 && answer == "请指定分组")
          case "replay":
            precondition(plans == 2 && trail.actions == 2 && answer == "已停止")
          default: preconditionFailure("invalid route accepted")
          }
        } catch let error as LabError {
          if mode == "list-gone" {
            precondition(plans == 2 && trail.actions == 3 && error.message.contains("变化"))
            continue
          }
          guard ["danger", "fourth", "broken"].contains(mode), trail.actions == 0, plans == 2 else {
            throw error
          }
        }
      }
    }
    print(
      "PASS: compact routes on both protocols, fresh IDs, local proof, ambiguity and unsafe paths blocked"
    )
    let route = NavigationMatch("报表|报告")!
    func button(_ label: String) -> PilotFrame.Item { .init(id: 1, role: "AXButton", label: label) }
    precondition(route.target(in: [button("查看报表")]) != nil)
    precondition(route.target(in: [button("从报告开始")]) != nil)
    precondition(route.target(in: [button("报表"), button("查看报告")]) == nil)
    for title in ["不查看报告", "提交报告", "报告单", "新建报告并分享"] {
      precondition(route.target(in: [button(title)]) == nil)
    }
    precondition(NavigationMatch("报表|删除") == nil && NavigationMatch("报表||报告") == nil)
    print(
      "PASS: full navigation phrases, no risky suffixes, conflicting alternatives or premature multi-label proof"
    )
    let window = WindowRef(id: 5, pid: 10, box: .zero, name: "Trial", bundle: "org.test")
    let next = WindowRef(id: 6, pid: 10, box: .zero, name: "Trial", bundle: "org.test")
    for label in ["打开列表", "发送", "确认", "付款", "Save"] {
      let before = PilotFrame(
        items: [.init(id: 1, role: "AXButton", label: label, center: [25, 25])],
        image: nil, window: window)
      let item = PilotFrame.Item(id: 5, role: "AXButton", label: label, center: [50, 50])
      let after = PilotFrame(items: [item], image: nil, window: window)
      precondition((before.rebound(1, in: after) == 5) == (label == "打开列表"))
      precondition(
        before.rebound(1, in: PilotFrame(items: [item], image: nil, window: next)) == nil)
      precondition(
        before.rebound(1, in: PilotFrame(items: [item, item], image: nil, window: window)) == nil)
    }
    print("PASS: rebound refuses side effects, ambiguous matches and changed windows")
  }
  static func benchmark(_ base: String) async throws {
    for mode in ["three", "moved"] {
      let trail = Trail()
      trail.moveOnce = mode == "moved"
      let api = try Service(
        address: base, model: "fixture-loop-bench-" + mode,
        key: "mock-credential", wire: .chat)
      let start = ContinuousClock.now
      var plans = 0
      let answer = try await DesktopLoop.run(
        goal: "找到合集里的详情", surface: trail,
        service: api, onPlan: { plans += 1 }, progress: { _ in })
      precondition(plans == 1)
      precondition(trail.actions == 3 && answer.contains("详情已载入"))
      print(
        "BENCH", mode, "actions", trail.actions, "reads", trail.reads, "elapsed",
        start.duration(to: .now))
    }
  }

  @MainActor final class DeltaTrial: DesktopSurface {
    let name = "Surface"
    var actions = 0
    let initial: Data
    let updated: Data
    init() {
      func image(_ active: Bool) -> Data {
        let bitmap = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 450,
          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
          colorSpaceName: .deviceRGB, bytesPerRow: 3200, bitsPerPixel: 32)!
        for y in 0..<450 {
          for x in 0..<800 {
            let p = bitmap.bitmapData!.advanced(by: y * 3200 + x * 4)
            let v = UInt8((x * 41 + y * 23 + x * y) % 200)
            p[0] = v
            p[1] = v
            p[2] = v
            p[3] = 255
            if (530..<610).contains(x) && (80..<122).contains(y) {
              p[0] = active ? 255 : 0
              p[1] = 0
              p[2] = 0
            }
          }
        }
        return bitmap.representation(using: .png, properties: [:])!
      }
      initial = image(false)
      updated = image(true)
    }
    func read() async throws -> PilotFrame {
      PilotFrame(
        items: [.init(id: 1, role: "AXButton", label: "展开")],
        image: actions == 0 ? initial : updated)
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      guard actions == 0, step == .click(1) else {
        throw LabError("cropped image dispatched input")
      }
      actions += 1
    }
  }
  @MainActor private final class SearchTrial: DesktopSurface {
    let name = "Canvas"
    var actions: [DesktopStep] = []
    func read() async throws -> PilotFrame {
      let label = actions.count == 3 ? "找到一条匹配结果" : "查找"
      return PilotFrame(
        items: [.init(id: 42, role: actions.isEmpty ? "visual" : "text", label: label)], image: nil,
        visualSearch: actions.count == 1 ? .focused : (actions.count == 2 ? .written : nil))
    }
    func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
      let expected: [DesktopStep] = [.click(42), .type("青岚"), .key("return")]
      guard actions.count < expected.count, step == expected[actions.count] else {
        throw LabError("Unexpected search action")
      }
      actions.append(step)
    }
  }
  static func searchChecks(_ base: String) async throws {
    func sample(_ caret: Bool, _ lens: Bool = true, neighbor: Bool? = nil) -> SearchField.Strip {
      let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 340, pixelsHigh: 86, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 1360, bitsPerPixel: 32)!
      for y in 0..<86 {
        for x in 0..<340 {
          let dx = x - 36
          let dy = y - 42
          let ring = abs(hypot(Double(dx), Double(dy)) - 9) < 1.5
          let handle = dx >= 6 && dx <= 12 && abs(dx - dy) <= 1
          let mark = caret && (57...58).contains(x) && (32..<54).contains(y)
          let nx = x - 170
          let circle = abs(hypot(Double(nx), Double(dy)) - 7) < 1.4
          let stroke = (5...10).contains(nx) && abs(nx-dy) <= 1
          let mirrored = (-10 ... -5).contains(nx) && abs(nx+dy) <= 1
          let other = neighbor != nil && (circle || stroke || (neighbor == true && mirrored))
          let value: UInt8 = mark || other || lens && (ring || handle) ? 210 : 28
          let px = bitmap.bitmapData!.advanced(by: y * 1360 + x * 4)
          px[0] = value
          px[1] = value
          px[2] = value
          px[3] = 255
        }
      }
      return SearchField.Strip(
        bitmap.representation(using: .png, properties: [:])!)!
    }
    let off = sample(false)
    guard let location = off.toolbarInput() else { fatalError("missing search lens") }
    precondition(abs(location.x - 61) <= 3 && abs(location.y - 42) <= 2)
    precondition(sample(false, false).toolbarInput() == nil)
    precondition(sample(true).toolbarInput() == location)
    precondition(sample(false, true, neighbor:true).toolbarInput() == location)
    precondition(sample(false, false, neighbor:true).toolbarInput() == nil)
    precondition(sample(false, true, neighbor:false).toolbarInput() == nil)
    let ctx = CGContext(
      data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.clear(CGRect(x: 0, y: 0, width: 400, height: 300))
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 150))
    ctx.fill(CGRect(x: 0, y: 295, width: 10, height: 5))
    let content = WindowDriver.contentImage(ctx.makeImage()!)
    precondition(content.width == 200 && content.height == 150)
    ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
    precondition(WindowDriver.contentImage(ctx.makeImage()!).width == 400)
    print("PASS: transparent display-scale padding removed, opaque window unchanged")
    precondition(SearchField.literalQuery("帮我搜一首叫《海风》的歌") == "海风")
    precondition(SearchField.literalQuery("搜索框里删除内容") == nil)
    precondition(SearchField.literalQuery("搜首歌") == nil)
    precondition(SearchField.literalQuery("搜首歌叫晴天") == "晴天")
    precondition(DirectNavigation.matchesLabel("♡ 我的收藏 ◇", "我的收藏"))
    precondition(!DirectNavigation.matchesLabel("我的收藏夹", "我的收藏"))
    precondition(!DirectNavigation.matchesLabel("我的收藏2", "我的收藏"))
    print("PASS: toolbar lens, non-empty search target and literal-only search")
    precondition(SearchField.permits("青岚", goal: "在这里帮我搜一下青岚"))
    for goal in ["不要搜青岚", "打开青岚", "搜索验证码青岚", "搜索其他内容"] {
      precondition(!SearchField.permits("青岚", goal: goal))
    }
    precondition(!SearchField.permits("123456", goal: "查找123456"))
    print(
      "PASS: visual search uses one frame, adjacent lens, matching user query, no sensitive or unrelated input"
    )
    let trial = SearchTrial()
    let service = try Service(
      address: base, model: "fixture-loop-search", key: "mock-credential", wire: .chat)
    precondition(SearchField.literalQuery("请帮我搜一下青岚。") == "青岚")
    for command in ["不要搜青岚", "搜索青岚然后打开", "查找青岚，打开结果", "搜索123456", "在列表里找到青岚", "搜索密码", "搜索它"] {
      precondition(SearchField.literalQuery(command) == nil)
    }
    var plans = 0
    let result = try await DesktopLoop.run(
      goal: "搜索青岚", surface: trial, service: service, onPlan: { plans += 1 }, progress: { _ in })
    precondition(plans == 3)
    precondition(result.contains("找到一条匹配结果") && trial.actions.count == 3)
    print("PASS: one focus click, one query, one return, verified results without native editor")
  }
  static func parallelChecks(_ base: String) async throws {
    func service(_ mode: String) throws -> Service {
      try Service(address: base, model: "fixture-loop-" + mode, key: "mock-credential", wire: .chat)
    }
    precondition(WindowDriver.topTarget(first: 12) { [12: 10, 10: 8][$0] } == 8)
    precondition(WindowDriver.topTarget(first: 12) { [12: 10][$0] } == 10)
    precondition(WindowDriver.topTarget(first: 12) { $0 } == 0)
    precondition(!DesktopLoop.multipleGoals("输入「然后打开文件」"))
    for wire in [Wire.chat, .responses] {
      let test = Trail()
      let model = try Service(
        address: base, model: "fixture-loop-compound", key: "mock-credential",
        wire: wire, stream: wire == .chat)
      let result = try await DesktopLoop.run(
        goal: "打开入口，然后进入合集，查看详情",
        surface: test, service: model, progress: { _ in })
      precondition(test.actions == 3 && result.contains("详情已载入"))
    }
    print(
      "PASS: passive layers, blocking window, compound route ignores premature completion on both transports"
    )
    let speculative = SpeechPreview<String>()
    var warmups = 0
    speculative.update("旧目标") { value in warmups += 1; return value }
    speculative.update("新目标") { value in warmups += 1; return value }
    try await Task.sleep(for:.milliseconds(210))
    precondition(warmups == 1 && speculative.consume("新目标") == "新目标")
    precondition(speculative.consume("新目标") == nil)
    for i in 0..<3 {
      speculative.update("新目标") { value in
        try? await Task.sleep(for:.milliseconds(60))
        return value
      }
      try await Task.sleep(for:.milliseconds(130))
      if i == 0 { speculative.cancel() }
      try await Task.sleep(for:.milliseconds(110))
      precondition(speculative.consume(i == 1 ? "不同目标" : "新目标",
        now: .now.advanced(by:.seconds(i == 2 ? 3 : 0))) == nil)
    }
    var trace = NavigationTrace()
    for index in 0...4 {
      let frame = PilotFrame(items:[.init(id:index+1, role:"AXButton", label:index % 2 == 0 ? "A" : "B")],image:nil)
      let allowed = try trace.admit(.click(index+1),on:frame)
      precondition(allowed == (index < 4))
    }
    let loading = Trail()
    loading.changeScene = true
    var plansDuringLoad = 0
    let loaded = try await DesktopLoop.run(goal: "浏览合集详情", surface: loading,
      service: try service("loading"), onPlan: { plansDuringLoad += 1 }, progress: { _ in })
    precondition(loading.samples == 2 && loading.actions == 3 && plansDuringLoad == 2
      && loaded.contains("详情已载入"))
    print("PASS: sustained scene change cancels stale plan before first click")
    let resumed = Trail()
    let answer = try await DesktopLoop.run(goal:"浏览合集详情",surface:resumed,
      service:try service("resume-nav"),progress:{ _ in })
    precondition(resumed.actions == 3 && answer.contains("详情已载入"))
    print("PASS: speculative cancellation, correction, expiry, cycle guard and stream recovery")
    let waiting = Trail()
    let job = Task {
      try await DesktopLoop.run(
        goal: "浏览合集", surface: waiting, service: try service("ahead"), progress: { _ in })
    }
    for _ in 0..<60 where waiting.reads < 2 { try await Task.sleep(for: .milliseconds(15)) }
    precondition(waiting.actions == 1 && waiting.reads == 2)
    job.cancel()
    do {
      _ = try await job.value
      preconditionFailure("pending plan did not cancel")
    } catch is CancellationError {}
    try await Task.sleep(for: .milliseconds(130))
    precondition(waiting.actions == 1 && waiting.reads == 2)
    print(
      "PASS: next screen captured during delayed stream, cancellation prevents late second action")
    precondition(StopEvidence("在备注里输入看到合计就停") == nil)
    precondition(StopEvidence("输入一句话，看到合集就停") == nil)
    precondition(StopEvidence("往下翻然后看到合集就停。")?.label == "合集")
    precondition(StopEvidence("展开第一个入口，看到「合集」就停")?.label == "合集")
    let early = Trail()
    let stopped = try await DesktopLoop.run(
      goal: "打开入口，看到合集就停", surface: early, service: try service("ahead"), progress: { _ in })
    precondition(stopped.contains("合集") && early.actions == 1)
    print("PASS: spoken stop clause without quotes completes before stalled stream ends")
    for mode in ["discover", "ask-path", "no-discovery"] {
      let trail = Trail()
      var plans = 0
      let answer = try await DesktopLoop.run(
        goal: "展开第一个入口，看到「合集」就停",
        surface: trail, service: try service(mode), onPlan: { plans += 1 }, progress: { _ in })
      precondition(answer.contains("合集") && trail.actions == 1)
      precondition(trail.discoveries == (mode == "no-discovery" ? 0 : 1))
      precondition(plans == trail.discoveries + 1)
    }
    precondition(MacSurface.menuHint(group: "文件", item: "格式") != nil)
    precondition(MacSurface.menuHint(group: "文件", item: "发送") == nil)
    precondition(MacSurface.menuHint(group: "Window", item: "Private") == nil)
    print(
      "PASS: read-only exploration before clarification, explicit stop condition cancels queued clicks, no verification roundtrip"
    )
    for mode in ["delta", "delta-invalid"] {
      let trial = DeltaTrial()
      guard let delta = VisualChange.local(trial.initial, trial.updated) else {
        throw LabError("missing delta")
      }
      precondition(delta.area.contains(CGPoint(x: 0.70, y: 0.22)))
      precondition(
        delta.pair.count < trial.updated.count
          && VisualChange.local(trial.initial, trial.initial) == nil)
      var plans = 0
      let answer = try await DesktopLoop.run(
        goal: "切换状态", surface: trial, service: try service(mode),
        onPlan: { plans += 1 }, progress: { _ in })
      precondition(answer == "操作完成" && trial.actions == 1)
      precondition(plans == (mode == "delta" ? 2 : 3))
    }
    print(
      "PASS: cropped comparison, full-frame fallback before executable commands, no clicks from crop"
    )
  }
  static func targetChecks(_ base: String) async throws {
    let media = PilotModelProbe.TargetTrial(media: true)
    let initial = try await media.read()
    precondition(initial.items.filter { $0.playButton }.count == 3)
    guard let song = initial.items.first(where: { $0.label == "夜航" }) else { fatalError() }
    do {
      try initial.guardPlayback(.click(song.id), goal: "播放夜航")
      preconditionFailure("click on title despite adjacent control")
    } catch is Reobserve {}
    try initial.guardPlayback(.click(song.id), goal: "打开夜航的详情")
    precondition(!PlaybackGlyph.requested("不要播放"))
    for mode in ["player", "player-wrong-id", "player-wrong-point", "select"] {
      let isMedia = mode != "select"
      let trial = PilotModelProbe.TargetTrial(media: isMedia)
      let service = try Service(
        address: base, model: "fixture-loop-" + mode,
        key: "mock-credential", wire: .chat)
      var plans = 0
      let answer = try await DesktopLoop.run(
        goal: isMedia ? "帮我播放夜航" : "切换到夜航会话", surface: trial, service: service,
        onPlan: { plans += 1 }, progress: { _ in })
      precondition(
        answer.contains(isMedia ? "暂停键" : "切换到") && trial.count == 1 && plans == (isMedia ? 2 : 1))
    }
    print(
      "PASS: correct title mistake, identify inline play control, verify pause and selection without a new label"
    )
    let old = PilotFrame(
      items: [.init(id: 1, role: "visual", label: "日程", center: [110, 245])], image: nil)
    let next = PilotFrame(
      items: old.items + [.init(id: 7, role: "text", label: "日程", center: [430, 50])], image: nil)
    let proof = ActionProof(.point(108, 249), goal: "切换到日程", in: old)!
    precondition(!proof.matched(old) && proof.matched(next))
    precondition(ActionProof(.click(1), goal: "切换到日程然后打开任务", in: old) == nil)
    precondition(ActionProof(.click(1), goal: "打开其他项目", in: old) == nil)
    let a = PilotFrame(items: [], image: Data([1]))
    let b = PilotFrame(items: [], image: Data([2]))
    let repeated = try DesktopStep.point(130, 200).isReplay(of: .point(130, 200), in: b, after: a)
    let distinct = try DesktopStep.point(350, 200).isReplay(of: .point(130, 200), in: b, after: a)
    precondition(repeated && !distinct)
    print(
      "PASS: direct coordinates without image comparison, repeated command suppression, verified header and compound goal guard"
    )
  }
  static func run(_ base: String) async throws {
    try await targetChecks(base)
    try await searchChecks(base)
    try await parallelChecks(base)
    try await benchmark(base)
    try await verificationChecks(base)
    precondition(WindowDriver.matchesInsertion("天气好", at: 2, in: "🌤天气好！"))
    precondition(!WindowDriver.matchesInsertion("天气好", at: 0, in: "🌤天气好！"))
    precondition(!Command.allowedTyping("标题\n正文") && Command.allowedDocument("标题\n正文"))
    precondition(!Command.allowedDocument("标题\r正文") && !Command.allowedDocument("标题\t正文"))
    for mode in ["document", "unreadable", "invalid-after-write"] {
      let document = Document()
      document.readable = mode != "unreadable"
      let service = try Service(
        address: base, model: "fixture-loop-" + mode, key: "mock-credential", wire: .chat)
      var phases = [String]()
      let answer = try await DesktopLoop.run(
        goal: "在当前文档写一段日记", surface: document, service: service, progress: { phases.append($0) })
      precondition(document.writes == 1 && phases.contains("正在核对结果"))
      if mode == "invalid-after-write" {
        precondition(answer.contains("文字已写入") && document.field.string == "今天晴天")
      } else {
        precondition(document.field.string == "今天晴天。\n傍晚去散步。")
        precondition(answer.contains(mode == "document" ? "已核对" : "无法读回"))
      }
    }
    print(
      "PASS: multiline document, local receipt, unreadable editor, invalid post-write response, no replay"
    )
    let wheel = try WindowDriver.wheel(at: CGPoint(x: 460, y: 255), delta: -360)
    precondition(wheel.type == .scrollWheel && wheel.location == CGPoint(x: 460, y: 255))
    precondition(wheel.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -360)
    let page = try DesktopStep.decode(#"{"action":"key","value":"pagedown"}"#)
    precondition(page.changesViewport)
    for bad in ["down,0,100,30", "down,80,10,101", "left,25,240,5"] {
      precondition((try? DesktopStep.decode(#"{"action":"scroll","value":"\#(bad)"}"#)) == nil)
    }
    for wire in [Wire.chat, .responses] {
      let deck = Deck()
      let service = try Service(
        address: base, model: "fixture-deck", key: "mock-credential", wire: wire)
      let result = try await DesktopLoop.run(
        goal: "给我换到右边区域的下一项", surface: deck, service: service,
        clarify: { _ in preconditionFailure("unexpected confirmation") }, progress: { _ in })
      precondition(result == "操作完成" && deck.moves == 1)
    }
    print(
      "PASS: native wheel coordinates, single pane transition, no confirmation, before/after without OCR on both protocols"
    )
    let local = TestEditor(base: base)
    defer { local.host.orderOut(nil) }
    precondition(DirectNavigation("请向下滚动一下") == .scroll(-420))
    precondition(DirectNavigation("向上滑") == .scroll(420))
    precondition(DirectNavigation("你给我切到我的收藏呀") == .select("我的收藏"))
    precondition(DirectNavigation("切换到页面然后点击删除") == nil)
    precondition(DirectNavigation("切到购买") == nil)
    for request in ["点击发送", "向下滚动直到找到日期", "请点击添加然后删除", "别点击添加", "点击提交", "点击购买"] {
      precondition(DirectNavigation(request) == nil)
    }
    precondition(DirectNavigation("嗯，麻烦你点开添加按钮") == .click("添加"))
    precondition(DirectNavigation("再往下翻一点") == .scroll(-180))
    for phrase in ["先点添加，再点发送", "点击添加然后输入数据", "点添加然后点添加", "如果可以点添加再点主页", "点击添加再点购买"] {
      precondition(DirectNavigation.sequence(phrase) == nil)
    }
    let chain = TestEditor(base: base)
    defer { chain.host.orderOut(nil) }
    let startedLocal = ContinuousClock.now
    let steps = DirectNavigation.sequence("嗯，先点一下添加按钮，然后再点 HTTP 接口")!
    precondition(steps.count == 2)
    var performed = 0
    let outcome = try await DirectNavigation.navigate(steps, on: chain) { _ in performed += 1 }
    precondition(outcome.completed != nil && performed == 2)
    precondition(chain.touched == ["添加", "HTTP 接口"] && chain.sends == 0)
    print(
      "PASS: two local spoken clauses on native buttons, dynamic IDs, no model, elapsed=\(startedLocal.duration(to: .now))"
    )
    let partial = TestEditor(base: base)
    defer { partial.host.orderOut(nil) }
    let suffix = DirectNavigation.sequence("先点添加再点新栏目")!
    let handoff = try await DirectNavigation.navigate(suffix, on: partial) { _ in }
    precondition(
      handoff.completed == nil && handoff.remaining == "点新栏目" && partial.touched == ["添加"])
    print("PASS: ambiguous suffix handed off without replaying the first step")
    let miss = try await DirectNavigation("点击未找到")?.perform(on: local)
    precondition(miss == nil && local.touched.isEmpty)
    let clicked = try await DirectNavigation("点击添加")?.perform(on: local)
    precondition(clicked != nil && local.touched == ["添加"])
    print(
      "PASS: unambiguous local navigation, no model required; compound, risky and unmatched requests skipped"
    )
    try await testGemini(base)
    let field = PilotFrame.Item(id: 4, role: "AXTextField", label: "搜索")
    let one = PilotFrame(items: [field], image: nil)
    precondition(
      one.uniqueEditor(completeScan: true) == 4 && one.uniqueEditor(completeScan: false) == nil)
    precondition(
      PilotFrame(items: [field, field], image: nil).uniqueEditor(completeScan: true) == nil)
    let focused = PilotFrame.Item(id: 5, role: "AXTextArea focused", label: "正文")
    precondition(
      PilotFrame(items: [field, focused], image: nil).uniqueEditor(completeScan: true) == nil)
    let first = PilotFrame(items: [.init(id: 1, role: "AXButton", label: "添加")], image: Data([0]))
    let blink = PilotFrame(
      items: [
        .init(id: 9, role: "AXButton", label: "添加"), .init(id: 3, role: "text", label: "时间"),
      ], image: Data([1]))
    let other = PilotFrame(items: [.init(id: 9, role: "AXButton", label: "选择")], image: Data([1]))
    let blocked = try DesktopStep.click(9).isReplay(of: .click(1), in: blink, after: first)
    let changed = try DesktopStep.click(9).isReplay(of: .click(1), in: other, after: first)
    precondition(blocked && !changed)
    print(
      "PASS: focus selection, changed pixels and stable action deduplication"
    )
    let delayed = DelayedSurface()
    let old = try await delayed.read()
    let renumbered = try await delayed.read()
    let duplicate = try DesktopStep.click(2).isReplay(of: .click(1), in: renumbered, after: old)
    precondition(duplicate && renumbered.sameView(as: old))
    let next = try await Observation.afterAction(old, on: delayed)
    precondition(next.items.first?.label == "Next" && delayed.reads == 3)
    print("PASS: identical frames do not block the next action, repeat commands are deduplicated")
    let pointer = VirtualCursor()
    pointer.begin()
    try await pointer.move(NSEvent.mouseLocation)
    pointer.clicked()
    try await Task.sleep(for: .milliseconds(1520))
    precondition(pointer.visible)
    pointer.finish()
    precondition(pointer.visible)
    pointer.stop()
    precondition(!pointer.visible)
    print("PASS: pointer persists during active work, stops immediately on cancel")
    let visible = CGRect(x: -1600, y: 28, width: 1600, height: 940)
    let layout = WindowLayout("250,0,500,500")!
    let frame = layout.frame(visible: visible)
    precondition(visible.contains(frame) && frame.minY == 28 && frame.width == 800)
    precondition(WindowLayout.describe(frame, in: visible) == "250,0,500,500")
    precondition(WindowLayout("0,100,900,1100") == nil)
    for (raw, expected) in [
      (#"{"action":"click","value":7}"#, DesktopStep.click(7)),
      (#"{"action":"Tap","value":7}"#, .click(7)),
      (#"{"action":"press_key","value":"Enter"}"#, .key("return")),
      (#"{"action":"KEY","value":"Page Down"}"#, .key("pagedown")),
      (#"{"action":"key","value":"ArrowLeft"}"#, .key("left")),
      (#"{"action":"type_text","value":"  Space  "}"#, .type("  Space  ")),
      (#"{"action":"type_final","value":"  Enter  "}"#, .typeFinal("  Enter  ")),
      (#"{"action":"point","value":"235, 437"}"#, .point(235, 437)),
      (#"{"action":"point","value":[235,437]}"#, .point(235, 437)),
      (#"{"action":"layout","value":[250,0,500,500]}"#, .layout(layout)),
      (#"{"action":"type","value":"  a  "}"#, .type("  a  ")),
    ] {
      guard (try? DesktopStep.decode(raw)) == expected else {
        print("FAIL equivalent action", raw)
        exit(1)
      }
    }
    for bad in [
      #"{"action":"click","value":true}"#, #"{"action":"click","value":3.5}"#,
      #"{"action":"click","value":7,"extra":1}"#, #"{"action":"point","value":[0,1]}"#,
      #"{"action":"type","value":7}"#, #"{"action":"key","value":"cmd+q"}"#,
      #"{"action":"double_click","value":"7"}"#, #"{"action":"press_key","value":"cmd+enter"}"#,
      #"{"action":"script","value":"a"}"#, #"{"action":"point","value":"0,2"}"#,
      #"{"action":"type","value":"a\nb"}"#,
    ] {
      precondition((try? DesktopStep.decode(bad)) == nil)
    }
    do {
      let editor = TestEditor(base: base)
      defer { editor.host.orderOut(nil) }
      let service = try Service(
        address: base, model: "fixture-loop-lines", key: "mock-credential", wire: .chat)
      var phases = Set<String>()
      var actions = 0
      let job = Task {
        try await DesktopLoop.run(
          goal: "打开表单", surface: editor, service: service, didPerform: { _ in actions += 1 },
          progress: { phases.insert($0) })
      }
      for _ in 0..<60 where editor.touched.count < 2 {
        try await Task.sleep(for: .milliseconds(20))
      }
      guard editor.touched == ["添加", "HTTP 接口"] else { throw LabError("未在结束帧之前执行两步导航") }
      let result = try await job.value
      precondition(phases == ["正在思考", "正在操作", "正在核对结果"])
      precondition(actions == 2)
      precondition(result == "next" && editor.touched.count == 2 && editor.sends == 0)
      print("PASS: two streamed actions before terminal, refreshed element IDs, no terminal replay")
    }
    for wire in Wire.allCases {
      let editor = TestEditor(base: base)
      defer { editor.host.orderOut(nil) }
      let service = try Service(
        address: base, model: "deepseek-flash", key: "mock-credential", wire: wire)
      var cycles = 0
      let report = try await DesktopLoop.run(
        goal: "进入选择类型", surface: editor, service: service, afterLaunch: wire == .chat,
        onPlan: { cycles += 1 }, progress: { _ in })
      precondition(cycles == 3 && report.contains("选择类型") && editor.touched == ["添加"])
    }
    print("PASS: Flash navigation parameter rejected, both protocols resume once without replay")
    for mode in [
      "numeric", "pretty", "repair", "missing", "permanent", "after-action", "unknown-proof",
      "proof-only",
      "proof-click",
    ] {
      let editor = TestEditor(base: base)
      defer { editor.host.orderOut(nil) }
      let service = try Service(
        address: base, model: "fixture-loop-" + mode, key: "mock-credential",
        wire: mode == "missing" ? .responses : .chat, stream: mode != "numeric")
      var cycles = 0
      do {
        let report = try await DesktopLoop.run(
          goal: "进入选择类型", surface: editor, service: service,
          onPlan: { cycles += 1 }, progress: { _ in })
        precondition(!["permanent", "after-action", "proof-click"].contains(mode))
        precondition(report.contains("选择类型") && editor.touched == ["添加"])
        precondition(cycles == (["repair", "missing"].contains(mode) ? 3 : 2))
      } catch let error as LabError {
        if mode == "permanent" {
          precondition(cycles == 2 && error.message.contains("不支持") && editor.touched.isEmpty)
        } else if mode == "after-action" || mode == "proof-click" {
          precondition(cycles == 2 && editor.touched == ["添加"] && error.message.contains("未重复"))
        } else {
          throw error
        }
      }
      precondition(editor.sends == 0)
    }
    print(
      "PASS: numeric ID, formatted JSON, repair once, refresh stale target, unsupported action, proof-only recovery rejects clicks, no replay"
    )
    for mode in [
      "success", "delayed", "shortcut", "route", "repeat", "input", "invalid", "submit", "changed",
    ] {
      let editor = TestEditor(base: base)
      defer { editor.host.orderOut(nil) }
      editor.interimReads = mode == "delayed" ? 1 : 0
      editor.offerSend = mode == "submit"
      editor.replaceAfterRead = mode == "changed" ? 4 : nil
      let service = try Service(
        address: base, model: "fixture-loop-retarget-" + mode, key: "mock-credential",
        wire: mode == "success" ? .responses : .chat)
      do {
        let result = try await DesktopLoop.run(
          goal: "进入新建表单", surface: editor, service: service, progress: { _ in })
        precondition(
          ["success", "delayed", "shortcut", "route"].contains(mode) && result.contains("新建表单"))
        precondition(editor.touched == ["添加", "HTTP 接口"])
      } catch let error as LabError {
        guard !["success", "delayed", "shortcut", "route"].contains(mode),
          error.message.contains("未重复")
        else {
          throw error
        }
        precondition(editor.touched == ["添加"])
      }
      precondition(editor.sends == 0 && editor.endpoint.stringValue.isEmpty)
    }
    print(
      "PASS: refresh stale ID after navigation, wait for next view, reject replay, text, submit and changed controls"
    )
    for mode in ["verify", "recheck", "resume"] {
      let editor = TestEditor(base: base)
      defer { editor.host.orderOut(nil) }
      let service = try Service(
        address: base, model: "fixture-loop-" + mode, key: "mock-credential", wire: .chat)
      var cycles = 0
      let report = try await DesktopLoop.run(
        goal: "进入选择类型", surface: editor, service: service, afterLaunch: mode == "resume",
        onPlan: { cycles += 1 }, progress: { _ in })
      precondition(report.contains("选择类型") && editor.touched == ["添加"])
      precondition(mode == "verify" ? cycles == 1 : cycles > 1)
    }
    print("PASS: single request with local evidence, incorrect prediction rechecked without replay")
    for mode in ["cancel-pending", "truncated", "slow", "stop-tail", "heartbeat"] {
      let service = try Service(
        address: base, model: "fixture-loop-" + mode, key: "mock-credential", wire: .chat)
      let started = ContinuousClock.now
      let pending = Task {
        try await DesktopLoop.run(
          goal: "wait", surface: DelayedSurface(), service: service, progress: { _ in })
      }
      if mode == "cancel-pending" {
        try await Task.sleep(for: .milliseconds(300))
        pending.cancel()
      }
      do {
        let value = try await pending.value
        precondition(
          mode == "stop-tail" && value == "next" && started.duration(to: .now) < .seconds(2))
        print("PASS: explicit stop with delayed proxy tail, elapsed=\(started.duration(to: .now))")
      } catch is CancellationError {
        precondition(mode == "cancel-pending" && started.duration(to: .now) < .seconds(2))
      } catch let error as LabError {
        if mode == "slow" || mode == "heartbeat" {
          let wait = started.duration(to: .now)
          precondition(error.message.contains("响应太慢") && wait >= .seconds(9) && wait < .seconds(12))
          print("PASS: bounded \(mode) without acting on partial JSON, elapsed=\(wait)")
        } else {
          precondition(mode == "truncated" && error.message.contains("未完成"))
        }
      }
    }
    print(
      "PASS: pending request cancellation, truncated JSON stream blocked, slow proxy deadlines")
    for mode in ["agent", "interrupt", "duplicate", "lie", "cancel"] {
      let editor = TestEditor(base: base)
      defer { editor.host.orderOut(nil) }
      editor.interruptAtSend = mode == "interrupt"
      let service = try Service(
        address: base, model: "fixture-loop-" + mode, key: "mock-credential",
        wire: mode == "agent" ? .responses : .chat)
      let job = Task {
        try await DesktopLoop.run(
          goal: "新建一个 HTTP 接口，填入 " + base + "/ping，再发一次请求", surface: editor, service: service,
          progress: { _ in })
      }
      if mode == "cancel" { job.cancel() }
      do {
        let report = try await job.value
        guard mode == "agent", report.contains("200 pong"), editor.sends == 1,
          editor.movedBeforeClick, editor.reads >= 8,
          editor.touched == ["添加", "HTTP 接口", "发送"]
        else {
          print("bad run", mode, report)
          exit(1)
        }
        print(
          "PASS: dynamic controls, native AppKit form, replan after target moved, one loopback GET and observed response",
          report)
      } catch is CancellationError {
        precondition(["cancel", "interrupt"].contains(mode) && editor.sends == 0)
      } catch let error as LabError {
        guard
          (mode == "duplicate" && error.message.contains("重复") && editor.sends == 1)
            || (mode == "lie" && error.message.contains("依据") && editor.sends == 0)
        else {
          print("FAIL", mode, error.message)
          exit(1)
        }
      }
    }
    print(
      "PASS: invalid step, fabricated success, cancelled task, interrupted send, duplicate send, multi-display layout"
    )
  }
}

@MainActor private final class ChangingPad: DesktopSurface {
  let name = "Pad"
  var entered = ""
  var reads = 0
  var interrupt = false
  var delayPanel = false
  var window: WindowRef {
    WindowRef(id: interrupt && entered.count >= 3 ? 12 : 11, pid: 8, box: .zero, name: name, bundle:"test.pad")
  }
  func read() async throws -> PilotFrame {
    reads += 1
    var keys = "0123456789×".enumerated().map {
      PilotFrame.Item(id: reads*100 + $0.offset, role: "AXButton", label: String($0.element))
    }
    keys.append(.init(id: 1, role: "text", label: entered.isEmpty ? "准备" : "已录入" + entered))
    return PilotFrame(items: keys, image: nil, window: window)
  }
  func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
    guard case .click(let id) = step, id / 100 == reads, frame.window == window else {
      throw LabError("旧编号或窗口被复用")
    }
    entered += try frame.item(id).label
  }
  func checkWhilePlanning() throws {
    if delayPanel {
      delayPanel = false
      throw Reobserve(reason: "新对话框")
    }
  }
}

extension DesktopCheck {
  @MainActor static func adaptiveTools(_ base: String) async throws {
    let shape = #"{"x":50,"y":50,"size":30,"paths":[{"color":"红","rect":[0,0,99,99]}]}"#
    var mark = try SketchOrder.decode(shape)
    mark.request = "帮我在屏幕上画一个爱心。"
    for phrase in ["这是爱心吗？你好好给我画一个爱心。","呃帮我画一个五星红旗。","帮我在屏幕上直接画一个五星红旗。"] {
      guard SketchOrder.wantsPaths(phrase) else { throw LabError(phrase) }
    }
    for phrase in ["帮我去掉这个爱心。","不，就是你在主屏幕上画的这个爱心，帮我去掉它。"] {
      guard SketchOrder.removal(phrase,from:[mark]) == .one(mark.id) else { throw LabError(phrase) }
    }
    guard case .clear = SketchOrder.parse("去掉你这个涂鸦。",visible:true) else { throw LabError("overlay") }
    for phrase in ["画画","我想画一个松鼠","请在主屏幕上画一艘船","帮我手绘一只小鹿","再画一个"] {
      guard SketchOrder.wantsPaths(phrase) else { throw LabError(phrase) }
    }
    for phrase in ["清理","清理一下","清理掉刚才画的画","把所有画作清理掉","把你画的全部清理干净"] {
      guard case .clear = SketchOrder.parse(phrase,visible:true) else { throw LabError(phrase) }
    }
    for phrase in ["清理文件","清理桌面","不要清理","清理缓存"] {
      precondition(SketchOrder.parse(phrase,visible:true) == nil)
    }
    let longText = String(repeating:"绘图🪁done",count:420)
    var reader = PilotReplyPages.Reader()
    var decoded:String?
    for _ in 0..<20 {
      let packet = PilotReplyPages.encode(longText,kind:36,page:reader.next)
      precondition(packet.count + 16 <= 700)
      if let pair = reader.read(packet) { decoded = pair.1; break }
      precondition(reader.read(packet) == nil)
    }
    precondition(decoded == longText)
    let legacy = PilotReplyPages.encode(longText,kind:36,page:nil)
    precondition(legacy.count <= 684 && String(data:legacy.dropFirst(),encoding:.utf8) != nil)
    let intent = PilotItemIntent("工程图","预览",goal:"查找工程图并预览")!
    let label = PilotFrame.Item(id:5,role:"AXRow",label:"工程图",center:[450,300],row:1)
    let button = PilotFrame.Item(id:8,role:"AXButton",label:"预览",center:[780,300],row:1)
    precondition(intent.button(in:PilotFrame(items:[label,button],image:nil))?.id == 8)
    precondition(intent.button(in:PilotFrame(items:[label,label,button],image:nil)) == nil)
    precondition(PilotItemIntent("工程图","发送",goal:"查找工程图并发送") == nil)
    precondition(SketchOrder.removal("把你刚才画的这个爱心给我去掉。",from:[mark]) == .one(mark.id))
    precondition(SketchOrder.removal("呃把页面中间的这个涂鸦给去掉。",from:[mark]) == .one(mark.id))
    for text in ["你就把所有涂鸦都给我去掉。","都删掉","把这些画全都擦掉","全部删除"] {
      guard case .clear = SketchOrder.parse(text,visible:true) else { throw LabError(text) }
    }
    for text in ["不要把所有涂鸦清除","把文件都删掉","把第一幅画删掉","输入删除涂鸦"] {
      precondition(SketchOrder.parse(text, visible:true) == nil)
    }
    precondition(SystemOrder.parse("你能帮我把电脑静音了吗。") == SystemOrder(.sound,.mute(true)))
    precondition(SystemOrder.parse("电脑静音了吗") == SystemOrder(.sound,.read))
    precondition(Spoken.reportsPriorAttempt("刚才我让你输入，你一直在反复按同一个键"))
    precondition(!Spoken.reportsPriorAttempt("刚才我让你输入失败了，现在帮我重新输入"))
    precondition(!Spoken.reportsPriorAttempt("输入「刚才我让你输入失败了」"))
    precondition(PilotCapture.parse("请帮我截个图")?.window == false)
    precondition(PilotCapture.parse("把当前窗口截图复制到剪贴板")?.clipboard == true)
    precondition(PilotCapture.parse("不要截图") == nil && PilotCapture.parse("输入截图") == nil)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let png = try SketchOrder.preview(mark)
    let file = try PilotCapture.write(png,to:folder)
    let data = try Data(contentsOf:file)
    precondition(data == png)
    let parent = ChangingPad().window
    var child = WindowRef(id:12,pid:8,box:.zero,name:"Panel",bundle:"test.pad")
    precondition(parent.follows(child, existing:[11],elapsed:.seconds(4),uninterrupted:true,parent:nil,childGone:false))
    precondition(!parent.follows(child,existing:[11],elapsed:.seconds(9),uninterrupted:true,parent:nil,childGone:false))
    precondition(!parent.follows(child, existing:[11,12],elapsed:.seconds(1),uninterrupted:true,parent:nil,childGone:false))
    precondition(!parent.follows(child, existing:[11],elapsed:.seconds(1),uninterrupted:false,parent:nil,childGone:false))
    precondition(child.follows(parent,existing:[11,12],elapsed:.seconds(1),uninterrupted:true,parent:parent,childGone:true))
    precondition(!child.follows(parent,existing:[11,12],elapsed:.seconds(1),uninterrupted:true,parent:parent,childGone:false))
    child = WindowRef(id:12,pid:9,box:.zero,name:"Other",bundle:"test.pad")
    precondition(!parent.follows(child,existing:[11],elapsed:.seconds(1),uninterrupted:true,parent:nil,childGone:false))
    let service = try Service(address:base, model:"fixture-loop-keypad",key:"mock-credential",wire:.chat)
    for interrupt in [true,false] {
      let surface = ChangingPad()
      surface.interrupt = interrupt
      surface.delayPanel = !interrupt
      let first = try await surface.read()
      precondition(PilotKeypad(first,goal:"输入验证码7788") == nil)
      precondition(PilotKeypad.permitsRepeat(.click(107),previous:.click(107),frame:first,old:first,goal:"输入7788",prefix:"7"))
      precondition(!PilotKeypad.permitsRepeat(.click(107),previous:.click(107),frame:first,old:first,goal:"输入7788",prefix:"77"))
      var calls = 0
      do {
        let result = try await DesktopLoop.run(goal:"按下 377×2211",surface:surface,service:service,
          onPlan:{ calls += 1 },progress:{_ in})
        precondition(!interrupt && surface.entered == "377×2211" && calls == 3 && result.contains("已录入"))
      } catch let error as LabError {
        if !interrupt || surface.entered != "377" || !error.message.contains("按键布局") { throw error }
      }
    }
    print("PASS: local capture, overlays, modal ownership, stale plans, literal input and interrupted keypad")
  }
}
