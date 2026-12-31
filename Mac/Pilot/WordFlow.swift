import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

struct WordOrder {
  var create = false
  var text: String?
  var draft: String?
  var desktop = false
  var filename: String?
  var recipient: String?
  static func quotedCreation(_ raw: String) -> Bool {
    guard
      let marker = raw.range(
        of: #"(?:输入|写入|写上|添加|写下|键入|打上)[：:，,\s]*[“「"]"#, options: .regularExpression)
    else { return false }
    let prefix = String(raw[..<marker.lowerBound]).lowercased()
    return ["新建", "创建", "建一个", "建一份"].contains(where: prefix.contains)
      && ["wps", "word", "文字文档"].contains(where: prefix.contains)
  }

  static func parse(_ raw: String, continuing: Bool) -> Self? {
    guard raw.count <= 1600 else { return nil }
    // Remove the quoted body from the action grammar before normalizing the
    // application name, negations, delimiters or delivery clauses.
    guard
      let marker = raw.range(
        of: #"(?:输入|写入|写上|添加|写下|键入|打上)[：:，,\s]*[“「"]"#, options: .regularExpression),
      let quote = raw[marker].last
    else { return parseActions(raw, continuing: continuing) }
    let closing: Character = quote == "“" ? "”" : quote == "「" ? "」" : quote
    let rest = raw[marker.upperBound...]
    guard let end = rest.firstIndex(of: closing) else { return nil }
    let body = String(rest[..<end])
    let tail = String(rest[rest.index(after: end)...])
    guard Command.allowedDocument(body), !body.contains(quote),
      !tail.contains(closing) || tail.contains("命名为")
    else { return nil }
    let token = UUID().uuidString
    let prefix = raw[..<raw.index(before: marker.upperBound)]
    guard var cmd = parseActions(String(prefix) + token + tail, continuing: continuing),
      cmd.text == token
    else { return nil }
    cmd.text = body
    return cmd
  }

  private static func parseActions(_ raw: String, continuing: Bool) -> Self? {
    let clean = Spoken.clean(raw)
    guard clean.count <= 1600 else { return nil }
    if continuing,
      let marker = raw.range(
        of:
          #"^(?:再|在|往|向|请|给我|帮我|里面|里|中|上|面|这个|该|这份|(?i:word)|文档|[，,。\s])*(?:输入|写入|写上|添加|写下|键入|打上)"#,
        options: .regularExpression)
    {
      let body = String(raw[marker.upperBound...]).trimmingCharacters(
        in: CharacterSet(charactersIn: " ：:，,“”「」\""))
      guard Command.allowedDocument(body) else { return nil }
      if ["一些内容", "点内容", "一些文字", "一段文字"].contains(Command.trim(body)) {
        return Self(draft: "一段简短的日常办公示例文字")
      }
      return Self(text: body)
    }
    guard !Spoken.negated(clean),
      !["别发", "不对", "等一下", "算了", "说错了", "改成别"].contains(where: clean.contains)
    else { return nil }
    var s = clean.replacingOccurrences(
      of: "(?i)w\\s*p\\s*s", with: "WPS", options: .regularExpression
    )
    .replacingOccurrences(of: "(?i)w\\s*o\\s*r\\s*d", with: "Word", options: .regularExpression)
    var cmd = Self()
    func match(_ pattern: String) -> Range<String.Index>? {
      s.range(of: pattern, options: .regularExpression)
    }
    let create = match(
      #"^(?:打开|启动|用|在|进入|切到|去|WPS|Office|办公|软件|里|上|面|中|帮我|然后|再|给我|为我|[，,。\s])*(?:新建|创建|建)(?:一个|一份|一篇|个|份|新的|空白|的|\s)*(?:Word(?:\s*文档)?|文字文档|文档)"#
    )
    if let create {
      guard
        s[create].contains("Word") || s[create].contains("WPS") || s[create].contains("文字文档")
          || continuing
      else { return nil }
      cmd.create = true
      s = String(s[create.upperBound...])
    } else if !continuing {
      return nil
    }
    // Extract only a separate explicit delivery clause, never quoted body text.
    let bodyPrefix =
      #"^(?:再|然后|在|往|向|请|给我|帮我|里面|里|中|上|面|这个|该|这份|Word|文档|[，,。\s])*(?:输入|写入|写上|添加|写下|键入|打上)"#
    if let send = match(
      #"(?:^|[，,。]|然后|接着|再)(?:然后|再|帮我|请|把|将|这个|这份|刚才的|刚刚的|保存的|刚才保存的|该|它|Word|文档|文件|通过|用|到|[，,\s])*微信(?:上|里|把|这个|这份|文档|文件|它|帮我|\s)*(?:转发给|发送给|发给)\s*[a-zA-Z0-9\p{Han}_\- ]{1,32}$"#
    ) {
      guard !cmd.create || s[..<send.lowerBound].contains("桌面") else { return nil }
      let clause = String(s[send])
      guard let to = clause.range(of: "给", options: .backwards) else { return nil }
      let name = Command.trim(String(clause[to.upperBound...]))
      guard !name.isEmpty,
        !["某个人", "某人", "他", "她", "对方", "谁", "一个人", "他们", "她们", "那个群", "他俩", "当前联系人", "那个人", "这个人"]
          .contains(name),
        !["然后", "并且", "之后", "以及", "和", "或者", "再发", "别", "撤回", "取消", "等等"].contains(
          where: name.contains)
      else { return nil }
      cmd.recipient = ["我", "自己", "我自己"].contains(name) ? "文件传输助手" : name
      s = String(s[..<send.lowerBound])
    }
    if let save = match(
      #"(?:^|[，,。]|然后|接着|再)(?:然后|并|再|帮我|请|把|将|这个|这份|该|它|Word|文档|文件|[，,\s])*(?:另存为|另存|保存|存)(?:在|至|到|电脑|我的|的|\s)*桌面(?:上)?(?:[，,。\s]*(?:命名为|文件名叫|名字叫|叫做|叫|取名为)[^/:\n]{1,55})?[，,。\s]*$"#
    ) {
      let clause = String(s[save])
      if let n = clause.range(of: "命名为|文件名叫|名字叫|叫做|叫|取名为", options: .regularExpression) {
        cmd.filename = Command.trim(String(clause[n.upperBound...])).trimmingCharacters(
          in: CharacterSet(charactersIn: "《》“”「」\""))
      }
      cmd.desktop = true
      s = String(s[..<save.lowerBound])
    }
    if let body = match(bodyPrefix) {
      let value = String(s[body.upperBound...]).trimmingCharacters(
        in: CharacterSet(charactersIn: " ：:，,“”「」\""))
      guard Command.allowedDocument(value) else { return nil }
      if ["一些内容", "点内容", "一些文字", "内容", "一段文字"].contains(value) {
        cmd.draft = "一段简短的日常办公示例文字"
      } else {
        cmd.text = value
      }
    } else if let draft = match(#"^(?:再|然后|在|里面|里|中|这个|Word|文档|帮我|给我|[，,。\s])*写(?:一篇|一段|一份)"#) {
      cmd.draft = String(s[draft.upperBound...])
    } else if !Command.trim(s).isEmpty {
      return nil
    }
    return cmd.create || cmd.desktop || cmd.recipient != nil || cmd.draft != nil || cmd.text != nil
      ? cmd : nil
  }
}

@MainActor final class WordFlow {
  private(set) var file: URL?
  private var application: URL?
  private var last = ContinuousClock.now
  private var saved = false
  private var attempted = false
  private var lastDelivery: (String, ContinuousClock.Instant)?
  private var contents: Data?
  var recent: Bool { file != nil && last.duration(to: .now) < (.seconds(600)) }
  struct Output {
    let url: URL
    let bytes: Data
    let app: URL
    let time: ContinuousClock.Instant
  }
  private var history = [Output]()
  private func rememberCurrent() {
    guard recent, saved, let file, let application, let contents else { return }
    history.removeAll { $0.url == file || $0.time.duration(to: .now) >= .seconds(600) }
    history.insert(Output(url: file, bytes: contents, app: application, time: last), at: 0)
    history = Array(history.prefix(5))
  }
  func forget() {
    history.removeAll()
    clearActive()
  }
  private func clearActive() {
    file = nil
    application = nil
    contents = nil
    saved = false
    attempted = false
  }
  static func document(_ text: String) throws -> Data {
    let body = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
    return try body.data(
      from: NSRange(location: 0, length: body.length),
      documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
  }
  static func write(_ data: Data, to folder: URL, named: String?) throws -> URL {
    let name = (named ?? "新建文档").replacingOccurrences(
      of: "(?i)\\.docx$", with: "", options: .regularExpression)
    guard !name.isEmpty, name.count < 64, !name.hasPrefix("."), !name.contains("/"),
      !name.contains(":")
    else { throw LabError("请换一个简短的文档名") }
    for index in 1...100 {
      let url = folder.appendingPathComponent(name + (index == 1 ? "" : " \(index)") + ".docx")
      do {
        try data.write(to: url, options: .withoutOverwriting)
        return url
      } catch CocoaError.fileWriteFileExists { continue }
    }
    throw LabError("存在过多同名文档，请换个名字")
  }
  func open(_ url: URL, with app: URL) async throws -> WindowDriver {
    try Task.checkCancellation()
    let running = try await NSWorkspace.shared.open(
      [url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    for _ in 0..<50 {
      try await Task.sleep(for: .milliseconds(120))
      guard let ref = WindowRef.list().first(where: { $0.pid == running.processIdentifier }),
        let d = try? WindowDriver(ref), d.valid(), Self.matches(d, url)
      else { continue }
      return d
    }
    throw LabError("已保存文件，未确认编辑器已打开 " + url.lastPathComponent)
  }
  static func matches(_ driver: WindowDriver, _ url: URL) -> Bool {
    let title = WindowDriver.name(driver.window)
    if let path = WindowDriver.attr(driver.window, kAXDocumentAttribute) as? String,
      let actual = URL(string: path), actual.isFileURL
    {
      return actual.standardizedFileURL == url.standardizedFileURL
    }
    return title == url.lastPathComponent || [" - ", " — ", " – "].contains(where: { title.hasPrefix(url.lastPathComponent + $0) })
      || title == url.deletingPathExtension().lastPathComponent
  }
  func run(
    _ command: WordOrder, cursor: VirtualCursor, service: () -> Service?, progress: (String) -> Void
  ) async throws -> String {
    guard command.create || recent else { throw LabError("文档记录已过期，请重新选择文件") }
    if command.create, let sent = lastDelivery, sent.0 == command.recipient,
      sent.1.duration(to: .now) < (.seconds(45))
    {
      throw LabError("刚刚已尝试向这个联系人发送，请先核对微信")
    }
    let fm = FileManager.default
    var body = command.text
    if let draft = command.draft {
      guard !draft.isEmpty else { throw LabError("想在文档中写什么？请说出正文或主题") }
      guard let api = service() else { throw LabError("请先配置写作模型") }
      progress("正在起草正文")
      body = try await ModelAPI.ask(
        api, prompt: "只写一段可直接放入 Word 的中文纯文本正文，不要解释，不超过 350 字。主题为「" + draft + "」。")
      guard let body, Command.allowedDocument(body) else { throw LabError("正文过长，请缩短主题") }
    }
    try Task.checkCancellation()
    if command.create {
      guard
        let app = NSWorkspace.shared.urlForApplication(
          withBundleIdentifier: "com.kingsoft.wpsoffice.mac")
      else { throw LabError("未找到 WPS Office") }
      progress("正在生成并核对 Word 文档")
      let folder: URL
      if command.desktop {
        folder = .desktopDirectory
      } else {
        folder = fm.temporaryDirectory.appendingPathComponent(
          "Pilot-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(
          at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
      let url = try createVerified(
        body ?? "", in: folder,
        named: command.desktop ? command.filename : "文档-" + String(UUID().uuidString.prefix(5)),
        app: app, desktop: command.desktop)
      body = nil
      try Task.checkCancellation()
      _ = try await open(url, with: app)
    }
    guard let src = file, let app = application, let contents
    else { throw LabError("文档已变更，请先检查文件") }
    try Self.validate(src, expected: contents)
    if let body {
      guard src.pathExtension == "docx" else { throw LabError("请先创建 WPS 文档") }
      guard let ref = WindowRef.list().first(where: { $0.bundle == "com.kingsoft.wpsoffice.mac" }),
        let driver = try? WindowDriver(ref), driver.valid(), Self.matches(driver, src)
      else { throw LabError("请切回刚才创建的文档") }
      progress("正在输入正文")
      try await Task.sleep(for: .milliseconds(260))
      try await driver.paste([body as NSString])
      guard Self.matches(driver, src) else { throw LabError("编辑窗口已切换") }
      try driver.command(1)
      for _ in 0..<22 {
        try await Task.sleep(for: .milliseconds(120))
        guard let changed = try? Data(contentsOf: src), changed != contents,
          let read = try? NSAttributedString(
            data: changed, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
            documentAttributes: nil),
          read.string.contains(body)
        else { continue }
        self.contents = changed
        break
      }
      if self.contents == contents { throw LabError("没有确认正文已保存，请检查 WPS 文档") }
    }
    if command.desktop && !saved {
      try Task.checkCancellation()
      progress("正在保存到桌面")
      guard let data = self.contents else {
        throw LabError("文档已更改")
      }
      try Self.validate(src, expected: data)
      let url = try Self.write(data, to: URL.desktopDirectory, named: command.filename)
      try Self.validate(url, expected: data)
      last = .now
      file = url
      saved = true
      _ = try await open(url, with: app)
    }
    if let name = command.recipient {
      guard saved, let file, let data = self.contents else { throw LabError("请先将文档保存到桌面") }
      guard !attempted else { throw LabError("这份文档已尝试发送，请在微信核对") }
      progress("正在查找微信联系人 " + name)
      let chat = try await ContactPicker.find(name, cursor: cursor)
      try Task.checkCancellation()
      try Self.validate(file, expected: data)
      attempted = true
      lastDelivery = (name, .now)
      progress("正在核对附件")
      return try await ContactPicker.attach(
        file, expected: data, to: name, in: chat, cursor: cursor)
    }
    return command.desktop
      ? "已保存到桌面 · " + (file?.lastPathComponent ?? "") : body != nil ? "正文已写入" : "已新建 Word 文档"
  }
}

extension WindowDriver {
  func command(_ key: CGKeyCode) throws {
    try Task.checkCancellation()
    guard valid(), !IsSecureEventInputEnabled(), NSEvent.pressedMouseButtons == 0,
      Self.element(root, kAXFocusedUIElementAttribute).map({ !Self.secure($0) }) ?? true
    else { throw LabError("窗口焦点已变化") }
    for down in [true, false] {
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else {
        throw LabError("按键不可用")
      }
      event.flags = .maskCommand
      event.postToPid(ref.pid)
    }
  }
  func paste(_ items: [NSPasteboardWriting]) async throws {
    let board = NSPasteboard.general
    let prior = (board.pasteboardItems ?? []).map { item in
      let copy = NSPasteboardItem()
      for type in item.types {
        if let data = item.data(forType: type) { copy.setData(data, forType: type) }
      }
      return copy
    }
    try Task.checkCancellation()
    board.clearContents()
    guard board.writeObjects(items) else {
      board.writeObjects(prior)
      throw LabError("未能准备剪贴板")
    }
    let revision = board.changeCount
    defer {
      if board.changeCount == revision {
        board.clearContents()
        board.writeObjects(prior)
      }
    }
    try command(9)
    try await Task.sleep(for: .milliseconds(360))
  }
}

@MainActor enum ContactPicker {
  typealias Label = LocalVision.Label
  static let bundle = "com.tencent.xinWeChat"
  static func same(_ a: String, _ b: String) -> Bool {
    a.trimmingCharacters(in: .whitespacesAndNewlines).compare(
      b, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
  }
  static func contact(_ name: String, in labels: [Label]) -> Label? {
    guard
      let header = labels.first(where: {
        $0.x < 460 && (name == "文件传输助手" ? ["功能"] : ["联系人", "Contacts"]).contains($0.title)
      })
    else { return nil }
    let stop =
      labels.filter {
        $0.y > header.y && $0.x < 460
          && ["群聊", "聊天记录", "公众号", "小程序", "搜索", "Groups", "Chat History"].contains($0.title)
      }.map(\.y).min() ?? 1000
    let names = labels.filter {
      $0.y > header.y && $0.y < stop && $0.x < 760 && same($0.title, name)
    }
    guard names.count == 1,
      !labels.contains(where: { $0.y > header.y && $0.y < stop && $0.title.contains("更多") })
    else { return nil }
    return names.first
  }
  static func header(_ name: String, _ labels: [Label]) -> Bool {
    labels.contains { (290...790).contains($0.x) && $0.y < 110 && same($0.title, name) }
  }
  struct Layer {
    let id: CGWindowID
    let frame: CGRect
    let labels: [Label]
    @MainActor func click(
      _ label: Label, driver: WindowDriver, cursor: VirtualCursor, verify: () throws -> Void = {}
    ) async throws {
      let point = CGPoint(
        x: frame.minX + CGFloat(label.x) * frame.width / 1000,
        y: frame.minY + CGFloat(label.y) * frame.height / 1000)
      let screen = WindowDriver.screen(point)
      try await cursor.move(screen)
      try Task.checkCancellation()
      guard driver.app.isActive,
        NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == Int(id),
        CGWindowListCopyWindowInfo(.optionIncludingWindow, id).flatMap({ $0 as? [[String: Any]] })?
          .first?[kCGWindowOwnerPID as String] as? pid_t == driver.ref.pid
      else { throw LabError("微信浮层已变化，已停止") }
      try verify()
      for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
        guard
          let e = CGEvent(
            mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)
        else { throw LabError("无法点击微信浮层") }
        e.flags = []
        e.setIntegerValueField(.mouseEventClickState, value: 1)
        e.post(tap: .cghidEventTap)
      }
      cursor.clicked()
    }
  }
  static func layers(_ d: WindowDriver) async throws -> [Layer] {
    let all = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    var result = [Layer]()
    for w in all.windows
    where w.owningApplication?.processID == d.ref.pid && w.windowID != d.ref.id
      && w.frame.intersects(d.ref.box) && w.frame.width >= 180 && w.frame.width <= 700
      && w.frame.height >= 70 && w.frame.height < 1100
    {
      try Task.checkCancellation()
      let config = SCStreamConfiguration()
      config.width = Int(w.frame.width * 2)
      config.height = Int(w.frame.height * 2)
      config.ignoreShadowsSingleWindow = true
      config.showsCursor = false
      let raw = try await SCScreenshotManager.captureImage(
        contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: config)
      guard
        let data = NSBitmapImageRep(cgImage: WindowDriver.contentImage(raw)).representation(
          using: .png, properties: [:])
      else { continue }
      result.append(
        Layer(id: w.windowID, frame: w.frame, labels: try await LocalVision.labels(data)))
    }
    return result
  }
  static func find(_ name: String, cursor: VirtualCursor) async throws -> WindowDriver {
    guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
      throw LabError("未找到微信")
    }
    let running = try await NSWorkspace.shared.openApplication(
      at: app, configuration: NSWorkspace.OpenConfiguration())
    try await Task.sleep(for: .milliseconds(350))
    guard
      let ref = WindowRef.list().first(where: {
        $0.pid == running.processIdentifier && $0.box.width > 600
      })
    else { throw LabError("请先登录微信并打开主窗口") }
    let d = try await WindowDriver.launched(from: ref)
    try d.command(3)
    try await Task.sleep(for: .milliseconds(250))
    // Search opens an app-owned floating result list. Never replace the
    // chat composer if Cmd-F was intercepted or the search did not open.
    guard d.valid(),
      try await layers(d).contains(where: {
        $0.frame.minX < ref.box.midX && $0.frame.minY < ref.box.minY + 110
      })
    else { throw LabError("未进入微信搜索框") }
    try d.selectSearchText()
    try await d.sendCharacters(name) { guard d.valid() else { throw LabError("微信窗口已切换") } }
    for _ in 0..<4 {
      try await Task.sleep(for: .milliseconds(370))
      let main = try await LocalVision.labels(d.capture())
      guard main.contains(where: { $0.x < 340 && $0.y < 135 && same($0.title, name) }) else {
        continue
      }
      let hits = try await layers(d).compactMap { layer -> (Layer, Label)? in
        guard layer.frame.minX < ref.box.midX, let found = contact(name, in: layer.labels) else {
          return nil
        }
        return (layer, found)
      }
      guard hits.count == 1, let (layer, item) = hits.first else { continue }
      try await layer.click(item, driver: d, cursor: cursor)
      try await Task.sleep(for: .milliseconds(500))
      guard header(name, try await LocalVision.labels(d.capture())), try await layers(d).isEmpty
      else { throw LabError("未确认对话标题，未粘贴附件") }
      return d
    }
    throw LabError("没有找到唯一匹配的微信联系人，请核对备注名")
  }
  static func attach(
    _ url: URL, expected: Data, to name: String, in chat: WindowDriver, cursor: VirtualCursor
  )
    async throws -> String
  {
    guard chat.ref.bundle == bundle, header(name, try await LocalVision.labels(chat.capture())),
      try await layers(chat).isEmpty
    else { throw LabError("未确认聊天窗口") }
    let before = try await LocalVision.labels(chat.capture())
    guard header(name, before), !before.contains(where: { $0.x > 330 && $0.y > 738 }) else {
      throw LabError("微信输入区有草稿，请先处理")
    }
    try WordFlow.validate(url, expected: expected)
    try await chat.paste([url as NSURL])
    try await Task.sleep(for: .milliseconds(220))
    let panels = try await layers(chat)
    if panels.isEmpty {
      let preview = try await LocalVision.labels(chat.capture())
      guard ready(preview, name: name, file: url.lastPathComponent), chat.valid(),
        try await layers(chat).isEmpty
      else {
        throw LabError("未确认微信附件和收件人，请检查输入区")
      }
      try Task.checkCancellation()
      try WordFlow.validate(url, expected: expected)
      try chat.navigationKey("return")
      try await Task.sleep(for: .milliseconds(640))
      let result = try await LocalVision.labels(chat.capture())
      guard header(name, result), !ready(result, name: name, file: url.lastPathComponent),
        result.contains(where: { same($0.title, url.lastPathComponent) && $0.x > 560 && $0.y < 730 }
        )
      else {
        throw LabError("已按发送键，请在微信确认结果，不会重发")
      }
      return "已在微信提交给 " + name
    }
    guard panels.count == 1, let sheet = panels.first,
      let send = confirmation(sheet.labels, name: name, file: url.lastPathComponent)
    else {
      throw LabError("请在微信核对收件人和附件，未点击发送")
    }
    try await sheet.click(send, driver: chat, cursor: cursor) {
      try WordFlow.validate(url, expected: expected)
    }
    try await Task.sleep(for: .milliseconds(460))
    guard try await layers(chat).isEmpty, header(name, try await LocalVision.labels(chat.capture()))
    else { throw LabError("已点击发送，请在微信核对结果") }
    return "已在微信点击发送给 " + name
  }
  static func ready(_ labels: [Label], name: String, file: String) -> Bool {
    let matches = labels.filter {
      same($0.title, file) && (300...700).contains($0.x) && (685...950).contains($0.y)
    }
    return header(name, labels) && matches.count == 1
  }
  static func confirmation(_ labels: [Label], name: String, file: String) -> Label? {
    let buttons = labels.filter { ["发送", "Send"].contains($0.title) && $0.y > 540 }
    guard buttons.count == 1, labels.contains(where: { same($0.title, name) }),
      labels.contains(where: { same($0.title, file) }),
      labels.contains(where: { ["取消", "Cancel"].contains($0.title) })
    else { return nil }
    return buttons.first
  }
}

// Only resolve explicit references to the document created by this session.
// Never transfer coordinates, chat text or a recipient from a previous window.
enum SavedOrder: Equatable {
  case open, reveal, path, copy, trash
  case send(String)
  case clarify
  static func parse(_ raw: String, filename: String?, inWeChat: Bool, genericOnly: Bool = false)
    -> Self?
  {
    guard raw.count < 160 else { return nil }
    // A reversible file operation is bound exclusively by the user's entire
    // utterance. No model reply, pronoun, partial name or compound command.
    if !genericOnly, let filename, !filename.isEmpty, !Spoken.negated(raw) {
      let order = Spoken.strip(Command.trim(raw), ["请", "麻烦你", "帮我", "给我", "把", "将"])
      let references = [filename, "刚才保存的" + filename, "刚才的" + filename, "刚刚保存的" + filename]
      if references.contains(where: { ref in
        ["删除" + ref, "删掉" + ref, ref + "删掉", ref + "删除", ref + "移到废纸篓", ref + "放进废纸篓"].contains(order)
      }) { return .trash }
    }
    // A spoken suffix may be part of a contact name. Never silently shorten a recipient.
    var s = Spoken.strip(raw, ["请", "帮我", "麻烦你", "给我", "我想让你", "能不能", "你能不能"])
    if !s.contains("发") { s = Spoken.clean(s) }
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !["输入", "写上", "键入", "搜索", "告诉", "记录", "打字", "说"].contains(where: s.hasPrefix) else {
      return nil
    }
    s = Spoken.strip(s, ["然后", "接着", "再", "请", "帮我", "把", "将"])
    var wechat = inWeChat
    for prefix in ["通过微信", "用微信", "在微信里", "在微信上", "微信里", "微信上"] where s.hasPrefix(prefix) {
      wechat = true
      s = Spoken.strip(String(s.dropFirst(prefix.count)), ["把", "将", "帮我"])
      break
    }
    var verb = ""
    if let p = ["重新打开", "打开", "找一下", "找到", "定位", "显示", "复制", "发送", "发"].first(where: s.hasPrefix) {
      verb = p
      s = String(s.dropFirst(p.count))
    }
    let historical = ["刚才", "刚刚", "之前", "上一步", "上次", "刚"].contains(where: s.hasPrefix)
    let pronoun = ["这份文件", "这份文档", "这个文档", "这个文件", "它", "那份文档", "那个文件"].contains(where: s.hasPrefix)
    var names = ["文件", "文档"]
    if let filename, !genericOnly {
      let name = filename
      let stem = (name as NSString).deletingPathExtension
      if name.lowercased().hasSuffix(".txt") {
        names += ["TXT", "TXT文件", "文本文件", "纯文本文件", "txt", "txt文件"]
      }
      if name.lowercased().hasSuffix(".docx") {
        names += ["Word文档", "word文档", "WPS文档", "Word版", "Word文件", "WPS文件", "DOCX文件", "word文件"]
      }
      names += [name, stem, "《" + stem + "》", "“" + stem + "”", stem + "文档", stem + "文件"]
    }
    let prefix =
      #"^(?:刚才|刚刚|刚|之前|上一步|上次|我们|我|你|帮我|给我|在|用WPS|新建|创建|生成|写好|保存|存入|存好|存|到|桌面|上|的|那份|那个|这个|这份|那一个|这一份|一份|叫做|叫|名为)*"#
    guard let r = s.range(of: prefix, options: .regularExpression) else { return nil }
    let rest = String(s[r.upperBound...])
    let candidates = names.sorted { $0.count > $1.count } + (pronoun ? ["它"] : [])
    guard let noun = candidates.first(where: rest.hasPrefix) else {
      return historical && ["文件", "文档", "保存", "存入", "发给"].contains(where: s.contains)
        ? .clarify : nil
    }
    let named =
      filename.map {
        let stem = ($0 as NSString).deletingPathExtension
        return [$0, stem, "《" + stem + "》", "“" + stem + "”", stem + "文档", stem + "文件"].contains(
          noun)
      } ?? false
    guard historical || named || (filename != nil && pronoun) else { return nil }
    guard filename != nil else { return .clarify }
    var tail = String(rest.dropFirst(noun.count))
    for p in ["通过微信", "用微信", "在微信里", "微信", "到微信"] where tail.hasPrefix(p) {
      wechat = true
      tail = String(tail.dropFirst(p.count))
      break
    }
    let action = verb + tail
    switch action {
    case "打开", "重新打开", "打开看看", "打开一下": return .open
    case "找一下", "找到", "定位", "显示", "在哪", "在哪里", "放在哪", "在哪儿", "在访达中显示", "打开所在文件夹", "的所在文件夹":
      return .reveal
    case "复制路径", "复制的路径", "的路径复制到剪贴板", "路径复制到剪贴板", "复制文件路径": return .path
    case "复制", "复制到剪贴板": return .copy
    default: break
    }
    if let p = ["发给", "发送给", "转发给", "发送到", "发到"].first(where: action.hasPrefix) {
      guard noun != "它" else { return .clarify }
      var person = String(action.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
      if ["自己吧", "我自己吧", "文件传输助手吧"].contains(person) { person.removeLast() }
      if person.hasPrefix("微信的") {
        wechat = true
        person.removeFirst(3)
      }
      if person == "微信文件传输助手" { person = "文件传输助手" }
      if ["我自己", "自己", "我"].contains(person), wechat { person = "文件传输助手" }
      guard wechat || person == "文件传输助手",
        person.range(of: #"^[a-zA-Z0-9\p{Han}_\-]{1,32}$"#, options: .regularExpression) != nil,
        ![
          "他", "她", "对方", "这个人", "那个人", "他们", "谁", "某人", "某个人", "他俩", "她们", "那个群", "一个人", "他吧",
          "她吧", "当前联系人", "刚才那个人", "这个群", "那个人吧",
        ].contains(person),
        ![
          "然后", "再发", "并且", "不要", "别发", "和他", "取消", "之后", "或者", "以及", "和", "撤回", "算了", "不对", "别",
          "不要", "再给",
        ].contains(where: person.contains)
      else { return .clarify }
      return .send(person)
    }
    return historical || named || action.contains("发") ? .clarify : nil
  }
}

extension WordFlow {
  @discardableResult
  func createVerified(_ text: String, in directory: URL, named: String?, app: URL, desktop: Bool)
    throws -> URL
  {
    try Task.checkCancellation()
    let bytes = try Self.document(text)
    let read = try NSAttributedString(
      data: bytes, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML],
      documentAttributes: nil)
    func canonical(_ text: String) -> String {
      text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(
        of: "\u{2028}", with: "\n")
    }
    let actual = canonical(read.string)
    let expected = canonical(text)
    guard actual == expected || actual == expected + "\n" else { throw LabError("文档回读与正文不一致，未保存") }
    try Task.checkCancellation()
    let url = try Self.write(bytes, to: directory, named: named)
    try adoptReport(url, app: app, expected: bytes)
    saved = desktop
    return url
  }
  func adoptReport(_ url: URL, app: URL, expected data: Data) throws {
    try Self.validate(url, expected: data)
    rememberCurrent()
    clearActive()
    saved = true
    last = .now
    application = app
    file = url
    contents = data
  }
  var recentName: String? { recent && saved ? file?.lastPathComponent : nil }

  static func validate(_ url: URL, expected: Data) throws {
    // URL resource values can be cached after the user replaces a file.
    let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    let changed = LabError("文件已移动或更改，请重新核对文档")
    guard descriptor >= 0 else { throw changed }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
      metadata.st_size == expected.count, try handle.read(upToCount: expected.count + 1) == expected
    else { throw changed }
  }

  struct Selection {
    let order: SavedOrder
    let output: Output?
    @MainActor func checked() throws -> Output {
      guard order != .clarify, let output, output.time.duration(to: .now) < .seconds(600) else {
        throw LabError("请确认近期文件名和格式，例如「打开刚才的周报.docx」")
      }
      try WordFlow.validate(output.url, expected: output.bytes)
      return output
    }
  }

  func selection(_ text: String, inWeChat: Bool) -> Selection? {
    let current: Output?
    if recent, saved, let file, let contents, let application {
      current = Output(url: file, bytes: contents, app: application, time: last)
    } else {
      current = nil
    }
    let available =
      [current].compactMap { $0 }
      + history.filter { $0.time.duration(to: .now) < .seconds(600) && $0.url != current?.url }
    let fallback = SavedOrder.parse(text, filename: recentName, inWeChat: inWeChat)
    if let generic = SavedOrder.parse(
      text, filename: recentName ?? "", inWeChat: inWeChat, genericOnly: true), generic != .clarify
    {
      return Selection(order: current == nil ? .clarify : generic, output: current)
    }
    let matches = available.compactMap { item -> Selection? in
      guard
        let order = SavedOrder.parse(
          text, filename: item.url.lastPathComponent, inWeChat: inWeChat), order != .clarify
      else { return nil }
      return Selection(order: order, output: item)
    }
    if matches.count == 1, let chosen = matches.first {
      if case .send = chosen.order, chosen.output?.url != current?.url {
        return Selection(order: .clarify, output: nil)
      }
      return chosen
    }
    if !matches.isEmpty || fallback != nil { return Selection(order: .clarify, output: nil) }
    return nil
  }

  // The caller must bind a unique, recent file before moving anything.
  // Never replace a failed Trash operation with a permanent delete.
  func trash(_ selection: Selection, move: (URL) throws -> Void) throws -> String {
    try Task.checkCancellation()
    guard selection.order == .trash else { throw LabError("只允许移除明确点名的文件") }
    let item = try selection.checked()
    guard (saved && file == item.url && contents == item.bytes && last == item.time)
      || history.contains(where: { $0.url == item.url && $0.time == item.time && $0.bytes == item.bytes })
    else { throw LabError("文件已不属于当前会话，未操作") }
    try move(item.url)
    guard !FileManager.default.fileExists(atPath:item.url.path) else {
      throw LabError("未确认文件已移入废纸篓，未再次操作")
    }
    if item.url == file { clearActive() }
    history.removeAll(where: { $0.url == item.url })
    return "已移到废纸篓 · " + item.url.lastPathComponent
  }

  func use(_ selection: Selection, cursor: VirtualCursor, progress: (String) -> Void) async throws
    -> String
  {
    try Task.checkCancellation()
    let record = try selection.checked()
    let file = record.url
    let application = record.app
    let order = selection.order
    switch order {
    case .trash:
      return try trash(selection) { try FileManager.default.trashItem(at:$0,resultingItemURL:nil) }
    case .send(let name):
      guard self.file == file, self.contents == record.bytes, saved else {
        throw LabError("待发送的文件已变化")
      }
      return try await run(
        WordOrder(recipient: name), cursor: cursor, service: { nil }, progress: progress)
    case .open:
      _ = try await open(file, with: application)
      return "已打开 " + file.lastPathComponent
    case .reveal:
      NSWorkspace.shared.activateFileViewerSelecting([file])
      return "已请求在访达显示 " + file.lastPathComponent
    case .path, .copy:
      let board = NSPasteboard.general
      board.clearContents()
      let ok =
        order == .path
        ? board.setString(file.path, forType: .string) : board.writeObjects([file as NSURL])
      guard ok else { throw LabError("未能写入剪贴板") }
      return order == .path ? "已复制文件路径" : "已复制 " + file.lastPathComponent
    case .clarify: throw LabError("请说明要操作的文档")
    }
  }
}
