import AppKit

@MainActor enum ConversationCheck {
  static func spokenLaunchChecks() async throws {
    let suite = "PilotPreview-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let remote = RemotePilot(defaults: defaults)
    precondition(!remote.prelaunch)
    remote.setPrelaunch(true)
    precondition(RemotePilot(defaults: defaults).prelaunch)
    remote.setPrelaunch(false)
    precondition(!RemotePilot(defaults: defaults).prelaunch)
    let saved = Launch.catalog
    defer { Launch.install(saved) }
    if let installed = saved.entries.first(where: {
      $0.app.path == "/Applications/NeteaseMusic.app"
    })?.app {
      for raw in ["为我打开网易音乐", "为我打开网易云音乐", "请为我打开网易音乐。", "打开网易音乐", "打开网易云"] {
        let target = VisualRoute.decide(raw, target: .automatic, followUp: nil, demo: false)
        precondition(target == .open(installed))
      }
      if ProcessInfo.processInfo.environment["PILOT_RUN_MUSIC_LAUNCH"] == "1" {
        let prior = NSWorkspace.shared.frontmostApplication
        let live = LiveControl()
        defer {
          if live.manager.running(installed)?.isActive == true { prior?.activate(options: []) }
          live.teardown()
        }
        try live.configure(
          PilotProfile(
            address: "http://127.0.0.1:1", model: "fixture-never", key: "mock-credential",
            wire: .chat, stream: true))
        live.setCloudListening(true)
        live.followFront()
        live.selected = WindowRef(
          id: 1, pid: 999999, box: .zero, name: "ChatGPT", bundle: "org.test.mock")
        live.listening = true
        live.mic.onClipStarted?()
        live.mic.onWords?("为我打开网易", false)
        live.mic.onWords?("为我打开网易音乐", true)
        for _ in 0..<200 {
          if live.manager.running(installed)?.isActive == true && live.manager.recent == installed
            && !live.active
          {
            break
          }
          try await Task.sleep(for: .milliseconds(20))
        }
        precondition(
          !live.error && live.manager.recent == installed
            && live.manager.running(installed)?.isActive == true)
        print(
          "PASS: synthetic transcript from unrelated target activated installed music app with offline model"
        )
      }
    }
    let a = Launch(rawValue: "星河云画册", path: "/Applications/A.app")
    let b = Launch(rawValue: "星河图画册", path: "/Applications/B.app")
    let c = Launch(rawValue: "星河画册", path: "/Applications/C.app")
    func catalog(_ apps: [Launch]) {
      Launch.install(
        Launch.Catalog(apps.map { .init(app: $0, names: [$0.rawValue], category: "") }))
    }
    catalog([a])
    precondition(Launch.parse("打开星河云")?.0 == a)
    precondition(Launch.parse("打开星河") == nil)
    precondition(VisualRoute.scopedApplication("在星河云里搜索晴天") == a)
    precondition(VisualRoute.scopedApplication("输入打开星河云") == nil)
    precondition(VisualRoute.scopedApplication("帮我用星河云放一下《月光》") == a)
    precondition(VisualRoute.scopedApplication("输入「帮我用星河云放一下」") == nil)
    let other = Launch(rawValue: "星河云空间", path: "/Applications/D.app")
    catalog([a, other])
    precondition(VisualRoute.scopedApplication("帮我用星河云放一下《月光》") == nil)
    precondition(Launch.parse("打开星河云") == nil && Launch.openingMatches("星河云").count == 2)
    catalog([a])
    print(
      "PASS: spoken prefixes for launch and scoped actions, ambiguous and dictated names excluded")
    precondition(
      VisualRoute.decide("为我打开星河画册", target: .automatic, followUp: nil, demo: false) == .open(a))
    precondition(
      VisualRoute.decide("请为我打开星河画册，然后找相片", target: .automatic, followUp: nil, demo: false)
        == .task(a))
    precondition(
      VisualRoute.decide("不要为我打开星河画册", target: .automatic, followUp: nil, demo: false) == .pause)
    precondition(Command.parse("输入为我打开星河画册") == .type("为我打开星河画册"))
    precondition(Launch.parse("为我打开星河画") == nil && Launch.parse("为我打开星河新画册") == nil)
    precondition(Launch.resolve("星河画册") == nil && AppQuestion().answer("星河画册") == a)
    catalog([a, b])
    precondition(
      VisualRoute.decide("为我打开星河画册", target: .automatic, followUp: nil, demo: false)
        == .chooseApp([a, b]))
    catalog([a, b, c])
    for command in ["打开星河云画册，不对，是星河图画册", "打开星河云画册说错了改成星河图画册"] {
      precondition(
        VisualRoute.decide(command, target: .automatic, followUp: nil, demo: false) == .open(b))
    }
    precondition(
      VisualRoute.decide("输入打开星河云画册，不对，是星河图画册", target: .automatic, followUp: nil, demo: false)
        == .task(nil))
    precondition(
      VisualRoute.decide(
        "打开星河云画册，不对，是星河图画册，然后把右侧的图移到上方", target: .automatic, followUp: nil, demo: false) == .task(b)
    )
    print("PASS: corrected application wins before launch, dictated examples never launch")
    precondition(
      VisualRoute.decide("为我打开星河画册", target: .automatic, followUp: nil, demo: false) == .open(c))
    print(
      "PASS: polite requests, unambiguous shortened Chinese launch, exact precedence, ambiguity and content isolation"
    )
  }
  static func run() async throws {
    let flow=WordOrder.parse("打开WPS，新建一个Word文档，然后在文档中输入明天见，然后另存到桌面，然后把这个文档通过微信发给DEMO",continuing:false)
    precondition(flow?.create == true && flow?.desktop == true && flow?.text == "明天见" && flow?.recipient == "DEMO")
    precondition(WordOrder.parse("不要打开WPS新建Word文档",continuing:false) == nil)
    precondition(WordOrder.parse("把这个文档通过微信发给DEMO",continuing:false) == nil)
    precondition(WordOrder.parse("输入你好，然后把这个文档通过微信发给DEMO",continuing:true)?.recipient == nil)
    precondition(WordOrder.parse("把这个Word文档另存到桌面",continuing:true)?.desktop == true)
    precondition(WordOrder.parse("把这个文档通过微信发给DEMO",continuing:true)?.recipient == "DEMO")
    let doc=try WordFlow.document("你好 Pilot")
    let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer {try? FileManager.default.removeItem(at:folder)}
    let one=try WordFlow.write(doc,to:folder,named:"测试")
    let two=try WordFlow.write(doc,to:folder,named:"测试")
    precondition(one != two && (try? Data(contentsOf:one)) == doc)
    let first=LocalVision.Label(title:"Demo",x:260,y:114)
    let people=[LocalVision.Label(title:"联系人",x:136,y:45),first]
    precondition(ContactPicker.contact("DEMO",in:people) != nil)
    precondition(ContactPicker.contact("DEMO",in:people+[first]) == nil)
    precondition(ContactPicker.contact("DEMO",in:[.init(title:"群聊",x:136,y:45),first]) == nil)
    let attachmentPreview=[LocalVision.Label(title:"Demo",x:376,y:55),.init(title:"测试.docx",x:447,y:770)]
    precondition(ContactPicker.ready(attachmentPreview,name:"DEMO",file:"测试.docx"))
    precondition(!ContactPicker.ready(attachmentPreview,name:"DEMO",file:"其他.docx"))
    precondition(!ContactPicker.ready(attachmentPreview,name:"TY",file:"测试.docx"))
    precondition(MediaActions.parse("我想看歌词") == .lyrics && MediaActions.parse("切换下一首") == .next)
    let songs=[LocalVision.Label(title:"秋日",x:270,y:130),.init(title:"单曲＞",x:245,y:440),.init(title:"▶ 播放",x:312,y:440),.init(title:"秋日",x:325,y:500),.init(title:"歌手",x:340,y:535)]
    precondition(MediaActions.result(songs,name:nil) == nil && MediaActions.result(songs,name:"秋日") == nil && MediaActions.result(songs,name:"别的") == nil)
    print("PASS: Word round trip and non-overwrite, scoped recipient and file, music result selection")
    let start = ContinuousClock.now
    Launch.reload()
    print("App index", start.duration(to: .now))
    try await spokenLaunchChecks()
    let installedSuite = "/Applications/wpsoffice.app"
    if FileManager.default.fileExists(atPath: installedSuite) {
      for phrase in ["打开WPS新建一个Excel", "帮我打开 WPS，新建一个 Excel", "打开WPS Office。新建一张空白表格"] {
        guard
          case .task(let app?) = VisualRoute.decide(
            phrase, target: .automatic, followUp: nil, demo: false),
          app.path == installedSuite, let (_, tail) = Launch.parse(phrase), tail.hasPrefix("新建")
        else {
          print("FAIL compound", phrase, Launch.parse(phrase) as Any)
          exit(1)
        }
      }
      print("PASS: installed suite, compound goal with and without separators")
    }
    let names = [
      ("你能帮我打开我电脑上的Navicat吗？", "Navicat Premium Lite"), ("帮我打开vs code", "Visual Studio Code"),
      ("请帮我打开 V S Code。", "Visual Studio Code"), ("能帮我打开备忘录吗？", "Notes"),
      ("打开 Microsoft Excel", "Microsoft Excel"), ("能帮我打开 Chrome 吗", "Google Chrome"),
      ("帮我打开网易云音乐", "NeteaseMusic"),
    ]
    var count = 0
    for (s, file) in names {
      let path = (file == "Notes" ? "/System/Applications/" : "/Applications/") + file + ".app"
      guard FileManager.default.fileExists(atPath: path) else { continue }
      guard case .launch(let app) = Command.parse(s), app.path == path else {
        print("FAIL resolve", s, Command.parse(s))
        exit(1)
      }
      count += 1
    }
    precondition(Command.parse("不要打开 VS Code") == .unknown)
    precondition(Command.parse("输入打开 VS Code") == .type("打开 VS Code"))
    precondition(Command.parse("输入把字幕改成红色") == .type("把字幕改成红色"))
    precondition(
      Command.parse("帮我把vs code最小化") == .window(WindowOrder(verb: .minimize, name: "vs code")))
    precondition(
      Command.parse("帮我把vs code切到桌面最顶部") == .window(WindowOrder(verb: .front, name: "vs code")))
    precondition(Command.parse("把它切回来") == .window(WindowOrder(verb: .front, name: "")))
    precondition(WindowOrder.sequence("打开白板，然后把它最小化，再把它切到最前面")?.count == 3)
    precondition(WindowOrder.sequence("打开白板，输入打开备忘录") == nil)
    let local = ContinuousClock.now
    for _ in 0..<100 {
      for (s, _) in names { _ = Command.parse(s) }
    }
    print(
      "PASS: installed apps", count, names.count * 100, "local parses", local.duration(to: .now))
    try await discovery()
    let live = LiveControl()
    live.interpret = true
    live.writer.address = "http://127.0.0.1:1"
    live.writer.model = "fixture-never"
    defer { live.teardown() }
    func command(_ raw: String) async throws {
      live.receive(raw, final: true)
      for _ in 0..<150 where live.active { try await Task.sleep(for: .milliseconds(10)) }
      if live.error || live.active {
        print("FAIL", raw, live.status)
        exit(1)
      }
    }
    try await command("能产生字幕吗")
    precondition(
      live.captionsOn && live.captions.panel.isVisible && live.captions.panel.frame.height > 30)
    precondition(live.captions.panel.sharingType == .none)
    live.captions.display = "$main-display"
    precondition(live.captions.panel.sharingType == .readOnly && live.captions.screen != nil)
    let mark = try SketchOrder.decode(#"{"x":50,"y":50,"size":30,"paths":[{"color":"蓝","points":[[1,1],[50,80],[60,20]]}]}"#)
    for _ in 0..<2 {
      _ = live.captions.sketch.apply(.add(mark),on:live.captions.screen!,shared:true)
    }
    precondition(live.captions.sketch.panel.isVisible && live.captions.sketch.panel.ignoresMouseEvents)
    precondition(live.captions.sketch.marks.count == 2)
    try await command("撤销上一笔")
    precondition(live.captions.sketch.marks.count == 1)
    try await command("清除涂鸦")
    precondition(!live.captions.sketch.panel.isVisible && live.captions.sketch.marks.isEmpty)
    precondition(SketchOrder.parse("不要画爱心") == nil && SketchOrder.parse("输入画一个星星") == nil)
    print("PASS: remote shared captions, non-interactive sketches, undo, clear, dictation isolation")
    try await command("你能把这个字幕调成什么颜色吗？")
    precondition(live.status.contains("黄色") || live.status.contains("可以选"))
    try await command("把这个字幕调成黄色")
    precondition(live.captions.ink == .yellow)
    try await command("把字幕调到24号")
    precondition(live.captions.size == 24)
    try await command("字号能放大一些吗？")
    precondition(live.captions.size == 28)
    try await command("再大一点")
    precondition(live.captions.size == 32)
    try await command("换成蓝色")
    precondition(live.captions.ink == .blue)
    try await command("把字幕换成白色，字号二十五")
    precondition(live.captions.ink == .white && live.captions.size == 25)
    try await command("关闭字幕")
    precondition(!live.captionsOn && !live.captions.panel.isVisible)
    live.pad.window.setFrameOrigin(NSPoint(x: -3650, y: -3200))
    try await command("打开白板")
    try await command("把它最小化")
    try await Task.sleep(for: .milliseconds(490))
    guard live.pad.window.isMiniaturized else {
      print("FAIL minimize", live.status)
      exit(1)
    }
    try await command("把它切到桌面最顶部")
    try await Task.sleep(for: .milliseconds(490))
    precondition(!live.pad.window.isMiniaturized)
    print(
      "PASS: subtitles, followups, font, colors and local window actions with model unreachable")
  }
  static func discovery() async throws {
    guard let path = ProcessInfo.processInfo.environment["PILOT_PROBE_PATH"],
      let localName = ProcessInfo.processInfo.environment["PILOT_PROBE_NAME"]
    else { return }
    let original = Launch.catalog
    defer { Launch.install(original) }
    guard let sample = original.entries.first(where: { $0.app.path == path }),
      let target = Launch.resolve(localName), target == sample.app
    else {
      print(
        "FAIL", Launch.roots.last!, URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
        Launch.inspect(URL(fileURLWithPath: path)) as Any,
        original.entries.filter { $0.app.path?.contains("Quartz") == true })
      exit(1)
    }
    for goal in [localName + "给我切到下一项", "在" + localName + "里面找右边的图案", "让" + localName + "帮我把图形缩小"] {
      precondition(
        VisualRoute.decide(goal, target: .automatic, followUp: nil, demo: false) == .task(target))
      precondition(
        VisualRoute.decide(goal, target: .pinned, followUp: nil, demo: false) == .task(nil))
    }
    precondition(VisualRoute.scopedApplication("输入" + localName + "给我切到下一项") == nil)
    print("PASS: randomized application subject, pinned scope and typing isolation")
    for tail in ["新建一个空白表格", "，绘制两条线", "。做个分栏的文件", "建一个空白的，不要套模板"] {
      let command = "帮我打开" + localName + tail
      precondition(Launch.parse(command)?.1 == Command.trim(tail))
      precondition(
        VisualRoute.decide(command, target: .automatic, followUp: nil, demo: false) == .task(target)
      )
    }
    for cancel in ["，不要打开了", "，别打开", "，不用了"] {
      precondition(
        VisualRoute.decide(
          "打开" + localName + cancel, target: .automatic, followUp: nil, demo: false) == .pause)
    }
    let lead = "打开" + localName
    let more = lead + "。然后在右侧创建空白项目"
    precondition(VoicePreparation.launchClause(committed: lead, current: more) == target)
    for text in [lead, lead + "，不要打开", lead + "然后算了", "输入" + lead + "然后", "别打开" + localName] {
      precondition(VoicePreparation.launchClause(committed: lead, current: text) == nil)
    }
    let preview = LiveControl()
    try preview.configure(
      PilotProfile(
        address: "http://127.0.0.1:1", model: "fixture-never",
        key: "mock-credential", wire: .chat, stream: true))
    preview.setCloudListening(true)
    preview.listening = true
    preview.mic.onClipStarted?()
    preview.mic.onWords?(lead, false)
    for _ in 0..<60 where preview.preparingName.isEmpty {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(
      preview.preparingName == target.rawValue && preview.manager.running(target) == nil
        && !preview.active)
    preview.mic.onCommitted?(lead + "。")
    preview.mic.onWords?(more, false)
    for _ in 0..<100 where preview.manager.recent != target {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(preview.manager.recent == target && !preview.active && preview.hasPendingSpeech)
    preview.mic.onWords?("停止操作", false)
    preview.teardown()
    print(
      "PASS: partial speech preflight, stable launch while second clause is still provisional, no premature task"
    )
    let alias = Launch(rawValue: "QZX Editor", path: "/Applications/Synthetic.app")
    Launch.install(Launch.Catalog([Launch.Entry(app: alias, names: ["QZX Editor"], category: "")]))
    precondition(Launch.parse("打开QZX做一个空白项目")?.0 == alias)
    precondition(Launch.parse("打开QZXother做一个项目") == nil)
    precondition(Launch.parse("打开QZX Editor做一个空白项目")?.1 == "做一个空白项目")
    Launch.install(original)
    let other = Launch(rawValue: "Quartz Extra", path: "/not-a-real-app.app")
    let pair = Launch.Catalog([
      sample, Launch.Entry(app: other, names: [localName, "Quartz Extra"], category: ""),
    ])
    precondition(pair.matches(localName).count == 2)
    let choices = AppQuestion([other, target])
    precondition(choices.answer("第二个") == target && choices.answer("别打开") == nil)
    precondition(choices.answer("第一个", now: choices.at.advanced(by: .seconds(30))) == nil)
    precondition(Command.parse("帮我打开那个写代码的软件") == .unknown)
    let scene = AppScene(entries: [sample], windows: [], running: [:], recent: nil)
    let parsed = try IntentModel.decode(
      ##"{"action":"move","value":"搜索","target":"#1"}"##, scene: scene)
    precondition(parsed == .targeted(target, .move("搜索")))
    precondition(Command.parse("在" + localName + "里点击搜索") == .targeted(target, .click("搜索")))
    for bad in [
      ##"{"action":"open","value":"#2"}"##, ##"{"action":"open","value":"/Applications/X.app"}"##,
      ##"{"action":"click","value":"购买","target":"#1"}"##,
    ] {
      precondition((try? IntentModel.decode(bad, scene: scene)) == nil)
    }
    let live = LiveControl()
    defer { live.teardown() }
    live.interpret = true
    live.writer.address = "http://127.0.0.1:1"
    live.writer.model = "fixture-never"
    func send(_ phrase: String) async throws {
      live.receive(phrase, final: true)
      for _ in 0..<300 where live.active { try await Task.sleep(for: .milliseconds(10)) }
      if live.error || live.active {
        print("FAIL scene", live.status)
        exit(1)
      }
    }
    Launch.install(pair)
    try await send("打开" + localName)
    precondition(live.question?.options.count == 2 && live.manager.recent == nil)
    live.stop()
    precondition(live.question == nil)
    Launch.install(original)
    try await send("帮我打开一个应用")
    precondition(live.question != nil)
    try await send(localName)
    for _ in 0..<80 where live.selected == nil { try await Task.sleep(for: .milliseconds(25)) }
    guard let win = live.selected, win.pid == live.manager.running(target)?.processIdentifier,
      live.manager.recent == target
    else {
      print("FAIL launch", live.status)
      exit(1)
    }
    print("PASS: randomized app, two utterances, verified real window", win.id, "and PID", win.pid)
    if CommandLine.arguments.count > 1 {
      live.writer.address = CommandLine.arguments[1]
      live.writer.key = "mock-credential"
      live.writer.model = "fixture-scene"
      live.includeApps = true
      Launch.install(Launch.Catalog([sample]))
      try await send("我想用刚才那个测试工具")
      precondition(live.manager.recent == target && live.selected?.pid == win.pid)
      live.writer.model = "fixture-missing-target"
      try await send("在另一个没打开的应用里点击搜索")
      precondition(live.question != nil)
      live.stop()
      if let browser = original.entries.first(where: {
        $0.app.path == "/Applications/Google Chrome.app"
      }) {
        Launch.install(original)
        let svc = try Service(
          address: live.writer.address, model: "fixture-browser", key: live.writer.key, wire: .chat)
        let raw = try await ModelAPI.ask(svc, prompt: IntentModel.prompt("打开谷歌浏览器"))
        let result = try IntentModel.decode(raw)
        precondition(result == .launch(browser.app))
      }
      print(
        "PASS: semantic selection with mock relay, scoped commands, ambiguous candidates, stale choices, invalid IDs"
      )
    }
    func image(_ duplicate: Bool, _ label: String = "Find Device") -> Data {
      let image = NSImage(size: NSSize(width: 680, height: 320))
      image.lockFocus()
      NSColor.white.setFill()
      NSRect(x: 0, y: 0, width: 680, height: 320).fill()
      let text = label as NSString
      let style: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 33), .foregroundColor: NSColor.black,
      ]
      text.draw(at: NSPoint(x: 100, y: 228), withAttributes: style)
      if duplicate { text.draw(at: NSPoint(x: 100, y: 32), withAttributes: style) }
      image.unlockFocus()
      return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(
        using: .png, properties: [:])!
    }
    let box = CGRect(x: -720, y: 100, width: 680, height: 320)
    let p = try await LocalVision.locate("Find Device", png: image(false), bounds: box)
    let repeated = try await LocalVision.locate("Find Device", png: image(true), bounds: box)
    guard let p, (-560 ... -480).contains(p.x), (140...210).contains(p.y), repeated == nil else {
      print("FAIL OCR", p as Any, repeated as Any)
      exit(1)
    }
    let cn = try await LocalVision.locate("添加设备", png: image(false, "添加设备"), bounds: box)
    guard let cn, box.contains(cn) else {
      print("FAIL OCR zh")
      exit(1)
    }
    print("PASS: on-device English and Chinese Vision OCR and duplicate rejection", p, cn)
  }
}
