import AppKit

@main struct LiveCheck {
  @MainActor static func main() async throws {
    if CommandLine.arguments.contains("--grounding") {
      _ = NSApplication.shared.setActivationPolicy(.accessory)
      try await GroundingCheck.run()
      return
    }
    if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--click-probe" {
      _ = NSApplication.shared.setActivationPolicy(.accessory)
      let input = CommandLine.arguments.count == 4 ? URL(fileURLWithPath: CommandLine.arguments[3]) : nil
      try await ClickProbeCheck.run(URL(fileURLWithPath: CommandLine.arguments[2]), input: input)
      return
    }
    if CommandLine.arguments.contains("--evidence-page") {
      do { try await ResearchCheck.page() } catch {
        print("FAIL:", error.localizedDescription)
        exit(1)
      }
      return
    }
    if CommandLine.arguments.contains("--ax-model") {
      guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[2]) else {
        exit(2)
      }
      do { try await ResearchCheck.axModel(port) } catch {
        print("FAIL:", error.localizedDescription)
        exit(1)
      }
      return
    }
    if CommandLine.arguments.contains("--study-model")
      || CommandLine.arguments.contains("--workbench-model")
      || CommandLine.arguments.contains("--page-model")
      || CommandLine.arguments.contains("--workspace-model")
      || CommandLine.arguments.contains("--local-model")
      || CommandLine.arguments.contains("--workflow-model")
    {
      guard CommandLine.arguments.count == 3, let port = UInt16(CommandLine.arguments[2]) else {
        exit(2)
      }
      do {
        if CommandLine.arguments[1] == "--workbench-model" {
          try await WorkbenchCheck.study(port)
        } else if CommandLine.arguments[1] == "--page-model" {
          try await ResearchCheck.page(port)
        } else if CommandLine.arguments[1] == "--study-model" {
          try await ResearchCheck.study(port)
        } else if CommandLine.arguments[1] == "--workspace-model" {
          try await ResearchCheck.workspaceBenchmark(port)
        } else if CommandLine.arguments[1] == "--workflow-model" {
          try await ResearchCheck.workflowBenchmark(port)
        } else {
          try await ResearchCheck.benchmark(port)
        }
      } catch {
        print("FAIL:", error.localizedDescription)
        exit(1)
      }
      return
    }
    if CommandLine.arguments.contains("--research") {
      do {
        try await ResearchCheck.run()
      } catch {
        print("FAIL:", error.localizedDescription)
        exit(1)
      }
      return
    }
    if CommandLine.arguments.contains("--offline-desktop") {
      let base = CommandLine.arguments[1]
      do {
        try GroundingCheck.checks()
        try await DesktopCheck.adaptiveTools(base)
        try await ClickProbeCheck.journal(base)
        try await ClickProbeCheck.integration(base)
        try await ConversationCheck.spokenLaunchChecks()
        try await WorkbenchCheck.verify(base)
      } catch {
        print("FAIL:", error.localizedDescription)
        exit(1)
      }
      try await ResearchCheck.musicVision()
      try await ResearchCheck.model(base)
      try await ResearchCheck.tools(base)
      try await DesktopCheck.targetChecks(base)
      try await DesktopCheck.searchChecks(base)
      try await DesktopCheck.parallelChecks(base)
      try await DesktopCheck.verificationChecks(base)
      print("PASS: offline desktop")
      return
    }
    if CommandLine.arguments.contains("--read-only-hardware") {
      for kind in [SystemOrder.Target.light, .sound] {
        do {
          let device =
            try kind == .light ? PilotHardware.light(CGMainDisplayID()) : PilotHardware.sound()
          print(try await SystemOrder(kind, .read).execute(device))
        } catch { print("Unsupported", kind, error) }
      }
      print((try? QuickLookup.battery.perform()) ?? "No battery")
      return
    }
    if CommandLine.arguments.contains("--offline-orders") {
      try await OfflineOrders.run()
      return
    }
    _ = NSApplication.shared.setActivationPolicy(.accessory)
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--visual-trial" {
      try await VisualTrial().run(CommandLine.arguments[2])
      return
    }
    let demoWindow = WindowRef(id: 11, pid: 51, box: .zero, name: "Sample", bundle: "org.sample")
    precondition(
      ForegroundTarget.select(frontPID: 51, own: 4, windows: [demoWindow], top: nil) == demoWindow)
    precondition(
      ForegroundTarget.select(frontPID: 4, own: 4, windows: [demoWindow], top: demoWindow)
        == demoWindow)
    precondition(
      ForegroundTarget.select(frontPID: 4, own: 4, windows: [demoWindow], top: nil) == nil)
    precondition(
      ForegroundTarget.select(frontPID: 7, own: 4, windows: [demoWindow], top: demoWindow) == nil)
    for target in [PilotTarget.automatic, .pinned] {
      for raw in ["点击星标", "把图里的圆形拖到左边", "打开侧边栏的第二组"] {
        precondition(
          VisualRoute.decide(raw, target: target, followUp: nil, demo: false) == .task(nil))
      }
    }
    precondition(
      VisualRoute.decide("点击星标", target: .whiteboard, followUp: nil, demo: false) == .local)
    precondition(
      VisualRoute.decide("打开", target: .automatic, followUp: nil, demo: false) == .awaitingName)
    let next = WindowRef(id: 12, pid: 51, box: .zero, name: "Sample", bundle: "org.sample")
    let turn = PilotTurn(window: demoWindow, goal: "浏览下一项", time: .now)
    precondition(turn.context(for: demoWindow)?.contains("浏览下一项") == true)
    precondition(turn.context(for: demoWindow, at: turn.time.advanced(by: .seconds(46))) == nil)
    precondition(
      turn.context(
        for: WindowRef(id: 12, pid: 51, box: .zero, name: "Sample", bundle: "org.sample")) == nil)
    let moved = WindowRef(
      id: demoWindow.id, pid: demoWindow.pid,
      box: CGRect(x: 40, y: 35, width: 500, height: 440), name: "Sample", bundle: demoWindow.bundle)
    let narrow = PilotTurn(
      window: moved, goal: "把它缩窄", time: turn.time.advanced(by: .seconds(8)), previous: turn)
    let raise = PilotTurn(
      window: moved, goal: "再往上", time: turn.time.advanced(by: .seconds(16)), previous: narrow)
    let chain = raise.context(for: moved, at: raise.time)!
    precondition(chain.contains("浏览下一项") && chain.contains("把它缩窄") && chain.contains("再往上"))
    let last = PilotTurn(
      window: moved, goal: "再往左", time: turn.time.advanced(by: .seconds(20)), previous: raise)
    precondition(last.context(for: moved, at: last.time)?.contains("浏览下一项") == false)
    let later = raise.context(for: moved, at: turn.time.advanced(by: .seconds(46)))!
    precondition(!later.contains("浏览下一项") && later.contains("把它缩窄"))
    let unrelated = PilotTurn(window: next, goal: "另一篇文档", time: last.time, previous: last)
    precondition(unrelated.context(for: next, at: last.time)?.contains("缩窄") == false)
    print(
      "PASS: last three same-window turns, per-turn expiry, geometry changes, no cross-document history"
    )
    let item = PilotFrame.Item(id: 22, role: "AXButton", label: "云层", center: [100, 320])
    let frame = PilotFrame(items: [item], image: nil, window: demoWindow)
    let anchor = PilotAnchor(.click(22), in: frame)!
    let rebound = PilotFrame.Item(id: 83, role: item.role, label: item.label, center: [140, 270])
    let fresh = PilotFrame(items: [rebound], image: nil, window: moved)
    precondition(anchor.hint(for: "换成它右边那个", in: fresh)?.contains("id 83") == true)
    precondition(anchor.hint(for: "打开设置", in: fresh) == nil)
    precondition(
      anchor.hint(for: "它右边", in: PilotFrame(items: [rebound, item], image: nil, window: moved))
        == nil)
    precondition(
      anchor.hint(for: "它右边", in: PilotFrame(items: [rebound], image: nil, window: next)) == nil)
    precondition(PilotAnchor(.type("private"), in: frame) == nil)
    precondition(turn.context(for: demoWindow, following: "换个任务，整理列表") == nil)
    print(
      "PASS: reference rebinds by current identity, ignores new tasks, ambiguity, typing and other windows"
    )
    let neighbor = PilotFrame.Item(id: 55, role: "AXButton", label: "星轨", center: [240, 266])
    let adjacent = PilotFrame(items: [rebound, neighbor], image: nil, window: moved)
    precondition(anchor.hint(for: "点它右边那个", in: adjacent)?.contains("候选 id 55") == true)
    let query = PilotTurn(window: demoWindow, goal: "搜一下海边", time: .now)
    precondition(query.correctedSearch("不对，我说的是海面") == "搜索 海面")
    precondition(query.correctedSearch("我说的是打开日历") == nil)
    precondition(turn.correctedSearch("我说的是海面") == nil)
    print(
      "PASS: same-window relative placement and explicit search correction with literal content")
    let interrupted = PilotTurn(window: demoWindow, goal: "右侧列表", time: .now, finished: false)
    precondition(interrupted.context(for: demoWindow)?.contains("尚未完成") == true)
    print("PASS: visual task dispatch, explicit board and protected foreground isolation")
    if CommandLine.arguments.count > 1 { try await SpeechCheck.run(CommandLine.arguments[1]) }
    let indicator = LiveControl()
    indicator.listening = true
    indicator.input = "sensitive transcript"
    indicator.status = "sensitive result"
    precondition(indicator.badge(inFront: true, enabled: true) == nil)
    precondition(indicator.badge(inFront: false, enabled: false) == nil)
    indicator.captionsOn = true
    precondition(indicator.badge(inFront: false, enabled: true) == nil)
    indicator.captionsOn = false
    let initialBadge = indicator.badge(inFront: false, enabled: true)
    precondition(initialBadge?.signal == .listening && initialBadge?.count == 0)
    let focus = NSApp.keyWindow
    for phase in [PilotSignal.listening, .acting, .checking, .failed] {
      indicator.badgePanel.show(PilotBadge(signal: phase, count: 3, started: .now))
      guard let panel = indicator.badgePanel.panel else { preconditionFailure("missing panel") }
      precondition(panel.isVisible && !panel.isKeyWindow && NSApp.keyWindow === focus)
      precondition(panel.ignoresMouseEvents && panel.styleMask.contains(.nonactivatingPanel))
      precondition(panel.frame.width > 130 && panel.frame.height >= 40)
    }
    let stub = NSPanel(
      contentRect: NSRect(x: -3500, y: -3600, width: 400, height: 240),
      styleMask: .titled, backing: .buffered, defer: false)
    stub.orderFront(nil)
    indicator.panel = stub
    indicator.compactPanel()
    try await Task.sleep(for: .milliseconds(100))
    guard let floating = indicator.compact.window, let body = floating.contentView else {
      fatalError("no mini panel")
    }
    precondition(floating.isVisible && !floating.canBecomeKey && !stub.isVisible)
    precondition(!floating.ignoresMouseEvents && floating.worksWhenModal)
    precondition(indicator.badge(inFront: false, enabled: true) == nil)
    body.layoutSubtreeIfNeeded()
    if let image = body.bitmapImageRepForCachingDisplay(in: body.bounds) {
      body.cacheDisplay(in: body.bounds, to: image)
      try image.representation(using: .png, properties: [:])?.write(
        to: URL(fileURLWithPath: "build/pilot-live/compact.png"))
    }
    indicator.expandPanel()
    precondition(stub.isVisible && indicator.compact.window == nil && indicator.listening)
    stub.orderOut(nil)
    print("PASS: compact voice controls, nonactivating, restore, no duplicate passive panel")
    indicator.teardown()
    precondition(
      indicator.badgePanel.panel == nil && indicator.badge(inFront: false, enabled: true) == nil)
    print("PASS: nonactivating status panel, mouse passthrough, captions, privacy and teardown")
    try await embedded()
    try await ConversationCheck.run()
    precondition(Command.parse("打开白板，输入你好，Sharkode") == .type("你好，Sharkode"))
    guard case .launch(let calc) = Command.parse("请帮我打开计算器"),
      calc.path == "/System/Applications/Calculator.app"
    else { fatalError("system localization") }
    precondition(Command.parse("不要打开微信") == .unknown)
    precondition(Command.parse("点一下 星标按钮") == .click("星标"))
    precondition(Command.parse("向下滚动") == .scroll(-440))
    precondition(Command.parse("打开终端") == .unknown)
    precondition(Command.corrected("等等，改成后天", previous: "写明天的工作计划") == "写后天的工作计划")
    precondition(
      !Command.allowedTyping("a\r") && !Command.allowedTyping("a\nb")
        && !Command.allowedTyping(String(repeating: "x", count: 501)))
    precondition(Command.allowedTyping("你好🖥️"))
    let value = try IntentModel.decode(#"{"action":"type","value":"Hello"}"#)
    precondition(value == .type("Hello"))
    for invalid in [
      #"{"action":"type","value":"A","tool":"run"}"#, #"{"action":"click","value":"发送"}"#,
      #"{"action":"run","value":"x"}"#,
    ] {
      precondition((try? IntentModel.decode(invalid)) == nil)
    }
    let box = CGRect(x: -500, y: 300, width: 800, height: 400)
    let p = try WindowRef.point("[500,250]", in: box)
    precondition(p == CGPoint(x: -100, y: 400))
    for bad in ["[0,22]", "[1500,66]", "[]", "[15,55,22]", "{\"action\":\"click\"}"] {
      precondition((try? WindowRef.point(bad, in: box)) == nil)
    }
    print(
      "PASS: Chinese commands, corrections, typing restrictions, multi-display model coordinates")
    let live = LiveControl()
    live.pad.window.setFrameOrigin(CGPoint(x: -3600, y: -3500))
    defer { live.teardown() }
    live.receive("打开白板")
    try await Task.sleep(for: .milliseconds(85))
    live.receive("不要打开白板")
    try await Task.sleep(for: .milliseconds(370))
    precondition(!live.pad.window.isVisible)
    live.stop()
    live.receive("打开")
    try await Task.sleep(for: .milliseconds(80))
    live.receive("打开白板")
    try await Task.sleep(for: .milliseconds(450))
    precondition(!live.pad.window.isVisible && live.pad.text.string.isEmpty)
    let mark = live.status
    live.receive("打开白板，输入你好，世界🌎", final: true)
    func idle() async throws {
      for _ in 0..<200 where live.active || live.demo {
        try await Task.sleep(for: .milliseconds(30))
      }
      precondition(!live.active && !live.demo)
    }
    try await idle()
    guard live.pad.text.string == "你好，世界🌎" else {
      print("FAIL", live.status)
      exit(1)
    }
    live.chooseWindow(nil)
    live.writer.address = "http://127.0.0.1:1"
    live.writer.model = "fixture-never"
    live.interpret = true
    live.vision = true
    live.receive("点击星标", final: true)
    try await idle()
    precondition(!live.error && live.question == nil)
    live.interpret = false
    live.vision = false
    print("PASS: local click with visual model enabled and unreachable")
    if live.pad.count != 1 {
      let (b, p) = try live.pad.position(.click("星标"))
      let q = live.pad.window.convertPoint(fromScreen: p)
      print("FAIL", live.status, b.frame, q, live.pad.window.contentView?.hitTest(q) as Any)
      exit(1)
    }
    precondition(live.pad.text.string == "你好，世界🌎★ ")
    print(
      "PASS: preview without partial dispatch", mark,
      "no premature typing, virtual key events + mouse click")
    live.listening = true
    live.receive("输入" + String(repeating: "乙", count: 200), final: true)
    try await Task.sleep(for: .milliseconds(315))
    precondition(live.active && live.startedAt != nil)
    live.receive("等一下", final: true)
    let paused = live.pad.text.string
    try await Task.sleep(for: .milliseconds(250))
    precondition(
      paused == live.pad.text.string && !live.active && live.listening && live.startedAt == nil)
    live.stop()
    print("PASS: interrupt active typing without disarming mic, no late writes")
    live.listening = true
    live.receive("输入" + String(repeating: "丙", count: 250), final: true)
    try await Task.sleep(for: .milliseconds(200))
    live.mic.onWords?("不对，换成右边那个", false)
    let snapshot = live.pad.text.string
    precondition(live.revising && !live.active && live.listening)
    try await Task.sleep(for: .milliseconds(150))
    precondition(live.pad.text.string == snapshot)
    live.stop()
    print("PASS: mid-action partial correction cancels typing before the final transcript")
    live.receive("输入" + String(repeating: "甲", count: 200), final: true)
    try await Task.sleep(for: .milliseconds(345))
    live.receive("停止操作")
    let frozen = live.pad.text.string
    try await Task.sleep(for: .milliseconds(270))
    precondition(frozen == live.pad.text.string && frozen.count < 200 && !live.active)
    live.receive("点击换行", final: true)
    try await Task.sleep(for: .milliseconds(1280))
    precondition(live.pad.count == 2 && live.pad.text.string.hasSuffix("\n"))
    live.play()
    try await idle()
    guard live.pad.text.string.hasSuffix("你好，Sharkode★ ") else {
      print("FAIL", live.status)
      exit(1)
    }
    print("PASS: voice stop, silence boundary, no duplicate clicks, integrated demo")
    guard CommandLine.arguments.count > 1 else { return }
    for wire in Wire.allCases {
      let api = try Service(
        address: CommandLine.arguments[1], model: "fixture-terminal", key: "mock-credential",
        wire: wire)
      let start = ContinuousClock.now
      let answer = try await ModelAPI.ask(api, prompt: "把你好翻成英文打进去")
      let elapsed = start.duration(to: .now)
      precondition(
        (try? IntentModel.decode(answer)) == .type("Hello") && elapsed < .milliseconds(1800))
      print("PASS: stream terminal without waiting for HTTP close", wire, elapsed)
    }
    try await DesktopCheck.run(CommandLine.arguments[1])
    live.writer.address = CommandLine.arguments[1]
    live.writer.key = "mock-credential"
    live.writer.model = "fixture-live"
    let before = live.pad.text.string
    let instruction = "把你好翻成英文打进去"
    live.receive(instruction, final: true)
    try await idle()
    precondition(live.error && live.pad.text.string == before)
    live.interpret = true
    var expected = before
    for wire in Wire.allCases {
      for stream in [true, false] {
        live.writer.wire = wire
        live.writer.stream = stream
        live.receive(instruction, final: true)
        try await idle()
        expected += "Hello"
        guard live.pad.text.string == expected else {
          print("FAIL", live.status)
          exit(1)
        }
      }
    }
    live.writer.model = "fixture-disallowed"
    live.receive(instruction, final: true)
    try await idle()
    precondition(live.error && live.pad.text.string == expected)
    print(
      "PASS: local-only default, loopback intent through virtual typing, chat/responses, stream/JSON, unknown action rejected"
    )
  }

  @MainActor static func embedded() async throws {
    let reference = WindowRef(id: 1, pid: 2, box: .zero, name: "Sample", bundle: "test.app")
    let moved = WindowRef(
      id: 1, pid: 2, box: CGRect(x: 14, y: 22, width: 600, height: 350), name: "Sample",
      bundle: "test.app")
    let replaced = WindowRef(id: 2, pid: 2, box: moved.box, name: "Sample", bundle: "test.app")
    precondition(reference.sameWindow(as: moved) && !reference.sameWindow(as: replaced))
    let id = "pilot-test-" + UUID().uuidString
    let voiceID = id + "-voice"
    let profile = try PilotProfile(
      address: "http://127.0.0.1:1", model: "fixture-saved", key: "synthetic-key", wire: .responses,
      stream: true)
    try SecureStore.save(profile, id)
    defer {
      try? SecureStore.remove(id)
      try? SecureStore.remove(voiceID)
    }
    try SecureStore.save("temporary-test-session", voiceID)
    let control = LiveControl()
    defer { control.teardown() }
    let defaults = UserDefaults(suiteName: id)!
    defer { defaults.removePersistentDomain(forName: id) }
    try PilotStore.restore(control, modelKey: id, defaults: defaults, legacySpeechKey: voiceID)
    precondition(SecureStore.read(String.self, voiceID) == nil)
    precondition(control.cloudListening)
    PilotStore.selectCloud(false, for: control, defaults: defaults)
    try PilotStore.restore(control, modelKey: id, defaults: defaults, legacySpeechKey: voiceID)
    precondition(!control.cloudListening)
    PilotStore.selectCloud(true, for: control, defaults: defaults)
    control.setCloudListening(false)
    try PilotStore.restore(control, modelKey: id, defaults: defaults, legacySpeechKey: voiceID)
    precondition(
      control.cloudListening && control.interpret && control.vision && control.continuous
        && control.targetMode == .automatic)
    precondition(control.modeTitle == "阿里云听写 · fixture-saved")
    control.chooseWindow(reference)
    control.play()
    control.stop()
    precondition(control.targetMode == .pinned && control.selected == reference)
    control.followFront()
    precondition(control.writer.key == profile.key && control.writer.wire == .responses)
    control.writer.address = "http://127.0.0.1:2"
    precondition(control.writer.key.isEmpty)
    try SecureStore.remove(id)
    try SecureStore.remove(voiceID)
    precondition(
      SecureStore.read(PilotProfile.self, id) == nil
        && SecureStore.read(String.self, voiceID) == nil)
    for name in ["新建", "列表", "工具", "Add", "Search", "Settings"] {
      precondition(!ContinuationPolicy.requiresSingleStep(name))
    }
    for name in ["", "发送", "提交并发布", "Delete File", "Send", "支付", "卸载并删除"] {
      precondition(ContinuationPolicy.requiresSingleStep(name))
    }
    control.listening = true
    control.receive("停止操作", final: false)
    precondition(!control.listening && !control.active)
    print(
      "PASS: Host Keychain isolation, automatic execution, single-step classification and immediate stop"
    )
  }
}
