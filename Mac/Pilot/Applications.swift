import AppKit
import CoreServices

struct Launch: Equatable, Hashable {
  let rawValue: String
  let path: String?
  static let pad = Launch(rawValue: "白板", path: nil)

  static func key(_ s: String) -> String {
    s.folding(
      options: [.widthInsensitive, .caseInsensitive, .diacriticInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    )
    .lowercased().filter { $0.isLetter || $0.isNumber || $0 == "+" }
  }
  struct Entry {
    let app: Launch
    let names: Set<String>
    let category: String
  }

  // Read the same metadata for every bundle, including when Pilot and Finder use
  // different preferred languages. Never load executable code from the bundle.
  static func inspect(_ url: URL, runningName: String? = nil) -> Entry? {
    let fm = FileManager.default
    let base = url.deletingPathExtension().lastPathComponent
    guard url.pathExtension == "app", let b = Bundle(url: url),
      let id = b.bundleIdentifier, id != Bundle.main.bundleIdentifier,
      b.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true,
      b.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true,
      ![
        "terminal", "iterm", "iterm2", "scripteditor", "automator", "shortcuts", "keychainaccess",
        "passwords",
      ].contains(key(base)),
      WindowRef.supported(id)
    else { return nil }
    var names = Set<String>()
    func add(_ value: Any?) {
      if let name = value as? String, !name.isEmpty, name.count <= 100,
        name.rangeOfCharacter(from: .controlCharacters) == nil
      {
        names.insert(name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
      }
    }
    add(base)
    add(runningName)
    add(fm.displayName(atPath: url.path))
    let md = MDItemCreateWithURL(nil, url as CFURL)
    let display = md.flatMap { MDItemCopyAttribute($0, kMDItemDisplayName) as? String }
    add(display)
    if let md,
      let others = MDItemCopyAttribute(md, "kMDItemAlternateNames" as CFString) as? [String]
    {
      for value in others { add(value) }
    }
    for field in ["CFBundleDisplayName", "CFBundleName"] {
      add(b.infoDictionary?[field])
      add(b.object(forInfoDictionaryKey: field))
    }
    if let res = b.resourceURL {
      for lang in Set(b.localizations + ["zh-Hans", "zh_CN", "zh-CN", "en", "Base"])
      where lang.hasPrefix("zh") || lang.hasPrefix("en") || lang == "Base"
        || b.preferredLocalizations.contains(lang)
      {
        let file = res.appendingPathComponent(lang + ".lproj/InfoPlist.strings")
        guard let data = try? Data(contentsOf: file), data.count < 1_000_000,
          let strings = try? PropertyListSerialization.propertyList(from: data, format: nil)
            as? [String: Any]
        else { continue }
        add(strings["CFBundleDisplayName"])
        add(strings["CFBundleName"])
      }
    }
    guard !names.isEmpty else { return nil }
    let first =
      [display, runningName, base].compactMap { $0 }.first(where: names.contains)
      ?? names.sorted()[0]
    let category =
      (b.infoDictionary?["LSApplicationCategoryType"] as? String)?.split(separator: ".").last.map(
        String.init) ?? ""
    return Entry(
      app: Launch(rawValue: first, path: url.path), names: names,
      category: String(category.prefix(40)))
  }

  struct Catalog {
    var entries = [Entry]()
    var names = [String: Set<Launch>]()
    var shorthand = [String: Set<Launch>]()
    private var abbreviated = [String: Set<Launch>]()
    private var prefixes = [String: Set<Launch>]()
    var hints = [String]()
    init(_ items: [Entry], browser: URL? = nil) {
      entries = items.sorted {
        $0.app.rawValue.localizedStandardCompare($1.app.rawValue) == .orderedAscending
      }
      for entry in entries + [
        Entry(app: .pad, names: ["白板", "画板", "写字板", "Pilot白板"], category: "")
      ] {
        for name in entry.names {
          let k = key(name)
          guard !k.isEmpty else { continue }
          names[k, default: []].insert(entry.app)
          // Spoken Han prefixes are valid only in the application slot.
          // Never expand an arbitrary label, dictation or model target.
          if entry.app.path != nil, (4...16).contains(k.count),
            k.allSatisfy({ String($0).wholeMatch(of: #/\p{Script=Han}/#) != nil })
          {
            for count in max(3, k.count - 4)..<k.count {
              prefixes[String(k.prefix(count)), default: []].insert(entry.app)
            }
          }
          // A spoken Chinese product name may omit an interior character.
          // Keep at least two characters on each side. Resolve only for an
          // explicit launch, never for a window title or text to be typed.
          if entry.app.path != nil, (5...16).contains(k.count),
            k.allSatisfy({ String($0).wholeMatch(of: #/\p{Script=Han}/#) != nil })
          {
            for i in k.indices.dropFirst(2).dropLast(2) {
              var short = k
              short.remove(at: i)
              abbreviated[short, default: []].insert(entry.app)
            }
          }
          let words = name.split { !$0.isLetter && !$0.isNumber }
          guard words.count >= 2 else { continue }
          // Derive initials, partial names and mixed forms from product words.
          for i in 1..<words.count {
            let prefix = words.prefix(i)
            let initials = String(prefix.compactMap(\.first))
            for short in [
              prefix.joined(), words.dropFirst(i).joined(),
              initials + words.dropFirst(i).joined(), initials + String(words[i].prefix(1)),
            ] {
              let alias = key(short)
              if alias.count >= 3 { shorthand[alias, default: []].insert(entry.app) }
            }
          }
        }
      }
      if let browser, let app = items.first(where: { $0.app.path == browser.path })?.app {
        for n in ["浏览器", "默认浏览器"] { names[n] = [app] }
      }
      let commands = ["白板", "字幕", "最小化", "切到最前面", "点击星标", "向下滚动", "停止操作", "改成后天"]
      hints = Array((commands + entries.map(\.app.rawValue)).prefix(90))
    }
    func matches(_ name: String) -> Set<Launch> {
      let k = key(name)
      return names[k] ?? shorthand[k] ?? []
    }
    // Expose only names with an unambiguous installed match in a spoken
    // application slot. Quoted material, filenames and UI text are not slots.
    func mentioned(in speech: String) -> [String] {
      let words = Spoken.unquoted(speech)
      var names = [String]()
      var seen = Set<Launch>()
      let slots = words.matches(of: #/(?:打开|启动|进入|切换到|转到|切到|换到|回到|返回|移到|放进|放入|粘进|写入|填入|贴进|插入|切换至|转至|发给|去|到|给|用|从|向|在|往|进|至|\b(?i:in|to|open|launch|into|using)\s+)\s*/#)
      var positions = [words.startIndex] + slots.map({ $0.range.upperBound })
      // A list is a set of application candidates only when the speaker
      // explicitly asks for a distributed operation.
      if ["分别", "各写", "各粘贴", "都写入", "各填", "每个都"].contains(where: words.contains) {
        positions += words.matches(of: #/(?:和|以及|还有|、)\s*/#).map { $0.range.upperBound }
      }
      for start in positions.sorted() {
        let rest = words[start...].prefix(80).prefix { c in
          c.isLetter || c.isNumber || c == " " || c == "+" || c == "-" || c == "_"
        }
        guard rest.count >= 2 else { continue }
        for i in rest.indices.dropFirst().reversed() {
          let c = rest[i]
          guard !c.isWhitespace else { continue }
          let next = rest.index(after: i)
          if next < words.endIndex {
            let r = words[next]
            if r == "." || r == "/" || (c.isASCII && r.isASCII && (r.isLetter || r.isNumber)) {
              continue
            }
          }
          let name = String(rest[...i])
          guard let candidates = self.names[Launch.key(name)] else { continue }
          if candidates.count == 1, let app = candidates.first, app.path != nil,
            seen.insert(app).inserted { names.append(name) }
          break
        }
      }
      return names
    }
    func openingMatches(_ name: String, allowPrefix: Bool = true) -> Set<Launch> {
      let full = matches(name)
      if !full.isEmpty { return full }
      let k = key(name)
      return (abbreviated[k] ?? []).union(allowPrefix ? (prefixes[k] ?? []) : [])
    }
    func suggestions(_ query: String) -> [Launch] {
      let q = key(query)
      guard (2...64).contains(q.count) else { return [] }
      let exact = matches(query)
      if !exact.isEmpty { return exact.sorted { ($0.path ?? "") < ($1.path ?? "") } }
      // Only propose incomplete or approximate matches. Never execute them silently.
      var scores = [Launch: Int]()
      for (word, apps) in names where word.count >= 2 {
        var rank = 0
        if word.contains(q) {
          rank = word.hasPrefix(q) ? 90 : 75
        } else if q.contains(word) && word.count >= 3 {
          rank = 65
        } else if q.count >= 4 && abs(word.count - q.count) <= 1
          && word.difference(from: q).count <= 2
        {
          rank = 55
        }
        if rank > 0 {
          for app in apps { scores[app] = max(scores[app] ?? 0, rank) }
        }
      }
      return scores.keys.sorted {
        scores[$0] == scores[$1] ? $0.rawValue < $1.rawValue : scores[$0]! > scores[$1]!
      }
    }
  }

  static var roots: [String] {
    var roots = [
      "/Applications", "/System/Applications",
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path,
    ]
    #if PILOT_TEST
      if let path = ProcessInfo.processInfo.environment["PILOT_PROBE_PATH"] {
        roots.append(URL(fileURLWithPath: path).deletingLastPathComponent().path)
      }
    #endif
    return roots
  }
  static var catalog = Catalog([])
  private static var loaded = false
  static func reload() { install(scan()) }
  static func install(_ result: Catalog) {
    catalog = result
    loaded = true
  }
  static func scan() -> Catalog {
    let fm = FileManager.default
    var found = [String: Entry]()
    for path in roots {
      let root = URL(fileURLWithPath: path)
      let prefix = root.resolvingSymlinksInPath().path + "/"
      guard
        let walker = fm.enumerator(
          at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
          options: [.skipsHiddenFiles, .skipsPackageDescendants])
      else { continue }
      for case let url as URL in walker {
        if url.pathExtension == "app" {
          walker.skipDescendants()
          guard url.resolvingSymlinksInPath().path.hasPrefix(prefix) else { continue }
          found[url.path] = inspect(url)
        } else if walker.level >= 5 || url.lastPathComponent == "Utilities" {
          walker.skipDescendants()
        }
      }
    }
    for proc in NSWorkspace.shared.runningApplications where proc.activationPolicy == .regular {
      guard let url = proc.bundleURL, found[url.path] == nil, !proc.isTerminated else { continue }
      found[url.path] = inspect(url, runningName: proc.localizedName)
    }
    return Catalog(
      Array(found.values),
      browser: NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.org")!))
  }
  static var hints: [String] {
    if !loaded { reload() }
    return catalog.hints
  }
  static func matches(_ name: String) -> Set<Launch> {
    if !loaded { reload() }
    return catalog.matches(name)
  }
  static func resolve(_ name: String) -> Launch? {
    let found = matches(name)
    return found.count == 1 ? found.first : nil
  }
  static func openingMatches(_ name: String) -> Set<Launch> {
    if !loaded { reload() }
    return catalog.openingMatches(name)
  }
  static func parse(_ input: String) -> (Launch, String)? {
    if let literal = Spoken.launchName(Command.trim(input)), let match = resolve(literal) {
      return (match, "")
    }
    let s = Spoken.clean(input)
    guard let name = Spoken.launchName(s) else { return nil }
    let candidates = openingMatches(name)
    if candidates.count > 1 { return nil }
    if let app = candidates.first { return (app, "") }
    // A transcription may fuse the product name with an unrestricted
    // instruction. Match the longest unambiguous installed name at a word
    // boundary, including catalog-derived initials, without a verb whitelist.
    return leadingApplication(name, opening: true)
  }

  static func leadingApplication(_ clause: String, opening: Bool = false) -> (Launch, String)? {
    if !loaded { reload() }
    let prefix = String(clause.prefix(100))
    for i in prefix.indices.reversed() {
      let name = String(prefix[..<i])
      guard let left = name.last, left.isLetter || left.isNumber || left == "+" else { continue }
      let right = prefix[i]
      if left.isASCII && (left.isNumber || left.isLetter) && right.isASCII
        && (right.isLetter || right.isNumber)
      {
        continue
      }
      let k = key(name)
      guard k.count >= 2 else { continue }
      let exact = catalog.matches(name)
      let rest = Command.trim(String(clause.dropFirst(name.count)))
      let found: Set<Launch>
      if !exact.isEmpty {
        found = exact
      } else if [
        "里", "中", "上", "帮我", "给我", "搜", "查找", "切到", "切换", "点击", "然后", "打开", "播放", "新建", "找", "去",
      ].contains(where: rest.hasPrefix) || right.isPunctuation || right.isWhitespace {
        found = catalog.openingMatches(name)
      } else if opening {
        found = catalog.openingMatches(name, allowPrefix: false)
      } else {
        continue
      }
      if found.count > 1 { return nil }
      guard let app = found.first else { continue }
      if !rest.isEmpty { return (app, rest) }
    }
    return nil
  }
}

enum Spoken {
  static func reportsPriorAttempt(_ raw: String) -> Bool {
    let text = unquoted(raw)
    guard text.range(of: #"刚才|刚刚|之前|上次|刚让|刚叫"#, options:.regularExpression) != nil,
      text.range(of: #"一直|反复|不停|没能|没成功|失败|报错|怎么回事|又停了|卡住"#, options:.regularExpression) != nil,
      text.range(of: #"我让|我刚让|我刚叫|我叫|我说|我发现|你一直|它一直|他一直"#, options:.regularExpression) != nil
    else { return false }
    return text.range(of: #"现在请|现在帮我|再试|重新|再来一次|再帮我|接着做|继续执行"#, options:.regularExpression) == nil
  }

  // Quoted content has no authority. An incomplete quotation extends to EOF.
  static func unquoted(_ raw: String) -> String {
    var result = ""
    var closing: Character?
    let pairs: [Character: Character] = ["“":"”", "「":"」", "『":"』", "\"":"\"", "'":"'", "‘":"’", "《":"》", "`":"`"]
    for c in raw {
      if let terminator = closing {
        if c == terminator { closing = nil }
      } else if let match = pairs[c] {
        closing = match
        result.append("•")
      } else {
        result.append(c)
      }
    }
    return result
  }
  static func strip(_ text: String, _ prefixes: [String]) -> String {
    var s = Command.trim(text)
    while let p = prefixes.first(where: s.hasPrefix) {
      s = Command.trim(String(s.dropFirst(p.count)))
    }
    return s
  }
  static func clean(_ input: String) -> String {
    var s = strip(
      input,
      [
        "你好", "麻烦你", "麻烦", "请问", "能不能", "你能不能", "你可不可以", "能否", "你能否", "你可以", "你能", "可以", "可以请",
        "可否", "请", "你", "帮我", "给我", "替我", "为我", "我想让你", "我想", "现在", "先", "一下", "能",
      ])
    for end in ["可以吗", "好不好", "好吗", "行吗", "一下吧", "一下", "吗", "嘛", "呗", "吧", "呢", "呀", "啊", "啦", "了"]
    where s.hasSuffix(end) {
      s = Command.trim(String(s.dropLast(end.count)))
    }
    return s
  }
  static func launchName(_ s: String) -> String? {
    guard
      let verb = ["打开", "启动", "运行", "切换到", "切到", "开启", "调出", "唤起", "开一下", "开下"].first(
        where: s.hasPrefix)
    else { return nil }
    let t = strip(
      String(s.dropFirst(verb.count)),
      [
        "一下", "一个", "这个", "那个", "我的电脑上的", "我电脑上的", "我这台电脑上的", "电脑上的", "这台电脑上的", "本机的", "我的",
        "Mac上的", "桌面上的", "应用程序", "软件", "应用",
      ])
    return t.isEmpty ? nil : t
  }
  static func negated(_ s: String) -> Bool {
    ["不要", "别打开", "不打开", "别启动", "不用", "取消", "别把", "别给", "别最小化", "不要再", "别动", "别帮我"].contains(
      where: s.contains)
  }
}

enum WindowVerb: Equatable { case minimize, front }
struct WindowOrder: Equatable {
  let verb: WindowVerb
  let name: String
  static func sequence(_ raw: String) -> [Command]? {
    guard !["输入", "记下", "记录", "写", "打字", "键入", "点击", "字幕"].contains(where: raw.contains) else {
      return nil
    }
    let parts = raw.replacingOccurrences(of: "然后", with: "，").replacingOccurrences(
      of: "接着", with: "，"
    ).replacingOccurrences(of: "再把", with: "，把").split(whereSeparator: { "，,。；".contains($0) }).map
    { Command.trim(String($0)) }.filter { !$0.isEmpty }
    guard (2...5).contains(parts.count) else { return nil }
    var orders = [Command]()
    for part in parts {
      switch Command.parse(Spoken.strip(part, ["再", "接下来"])) {
      case .launch(let app): orders.append(.launch(app))
      case .window(let w): orders.append(.window(w))
      default: return nil
      }
    }
    return orders
  }
  static func parse(_ raw: String) -> Self? {
    var s = Spoken.strip(Spoken.clean(raw), ["把", "将", "给", "再", "然后"])
    guard !Spoken.negated(s), !["输入", "点击", "写", "记录", "键入"].contains(where: s.hasPrefix) else {
      return nil
    }
    for (verb, words) in [
      (WindowVerb.minimize, ["最小化", "缩到程序坞", "缩到Dock", "缩小到程序坞", "缩到坞栏"]),
      (
        .front,
        [
          "切换到桌面最顶部", "切到桌面最顶部", "切到桌面最顶端", "切到桌面最上面", "带到最前面", "放在最上面", "放到最上面", "切到桌面最前面",
          "提到最前面", "调到最前面", "切到桌面顶部", "放到桌面最顶部", "移到最前面", "放到最前面", "切换到最前面", "切到最前面", "切到前台",
          "切到最上面", "显示在最前面", "移到最前", "切到最前", "置于顶层", "置于最前", "调到前台", "置顶", "前置", "恢复窗口", "恢复", "还原",
          "调出来", "切回来",
        ]
      ),
    ] {
      for phrase in words {
        if s.hasSuffix(phrase) {
          s = String(s.dropLast(phrase.count))
        } else if s.hasPrefix(phrase) {
          s = String(s.dropFirst(phrase.count))
        } else {
          continue
        }
        s = Spoken.strip(
          s,
          ["一下", "帮我", "把", "将", "我的电脑上的", "我电脑上的", "电脑上的", "我的", "刚才的", "这个", "那个", "当前的", "当前"])
        for suffix in ["的窗口", "窗口", "给我", "给", "程序", "软件"] where s.hasSuffix(suffix) {
          s = Command.trim(String(s.dropLast(suffix.count)))
        }
        return Self(verb: verb, name: ["它", "他", "她", "这个应用", "刚才那个", "应用"].contains(s) ? "" : s)
      }
    }
    return nil
  }
}

// Keep a reference to the exact minimized window for a subsequent “把它切回来”.
@MainActor final class WindowManager {
  var recent: Launch?
  func remember(_ ref: WindowRef?) {
    if let ref, let path = NSRunningApplication(processIdentifier: ref.pid)?.bundleURL?.path {
      recent =
        Launch.catalog.entries.first(where: { $0.app.path == path })?.app
        ?? Launch(rawValue: ref.name, path: path)
    } else {
      recent = .pad
    }
  }
  var minimized = [Launch: (pid_t, AXUIElement)]()
  func running(_ app: Launch) -> NSRunningApplication? {
    guard let path = app.path else { return nil }
    let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return NSWorkspace.shared.runningApplications.first {
      !$0.isTerminated
        && ($0.bundleURL?.path == path || $0.bundleURL?.resolvingSymlinksInPath().path == resolved)
    }
  }
  func change(_ app: Launch, verb: WindowVerb, pad: Pad) async throws -> String {
    try Task.checkCancellation()
    if app == .pad {
      if verb == .minimize {
        guard pad.window.isVisible else { throw LabError("白板还没打开。") }
        pad.window.miniaturize(nil)
      } else {
        pad.window.deminiaturize(nil)
        pad.window.makeKeyAndOrderFront(nil)
      }
    } else {
      guard let process = running(app) else { throw LabError("\(app.rawValue) 还没运行。") }
      guard AXIsProcessTrusted() else { throw LabError("请点「辅助功能」，允许 Pilot 控制窗口后再试。") }
      let root = AXUIElementCreateApplication(process.processIdentifier)
      AXUIElementSetMessagingTimeout(root, 0.25)
      let wins = PilotAX.attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
      let saved = minimized[app]
      let prior = saved.flatMap { pid, window in
        pid == process.processIdentifier && wins.contains(where: { CFEqual(window, $0) })
          ? window : nil
      }
      let focused =
        WindowDriver.element(root, kAXFocusedWindowAttribute)
        ?? WindowDriver.element(root, kAXMainWindowAttribute)
      guard
        let win = (verb == .front ? prior : nil) ?? focused
          ?? wins.first(where: {
            PilotAX.attr($0, kAXSubroleAttribute) as? String == "AXStandardWindow"
          })
      else {
        throw LabError("没有找到\(app.rawValue)的文稿窗口。")
      }
      let mini = verb == .minimize
      if PilotAX.attr(win, kAXMinimizedAttribute) as? Bool != mini {
        guard
          AXUIElementSetAttributeValue(
            win, kAXMinimizedAttribute as CFString, mini ? kCFBooleanTrue : kCFBooleanFalse)
            == .success
        else { throw LabError("这个窗口没有接受\(mini ? "最小化":"恢复")操作。") }
      }
      if mini {
        minimized[app] = (process.processIdentifier, win)
      } else {
        process.unhide()
        NSApp.yieldActivation(to: process)
        process.activate(options: [])
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
      }
      for _ in 0..<16 {
        try Task.checkCancellation()
        if PilotAX.attr(win, kAXMinimizedAttribute) as? Bool == mini
          && (mini
            || (process.isActive
              && WindowDriver.element(root, kAXFocusedWindowAttribute).map { CFEqual($0, win) }
                == true))
        {
          if !mini { minimized.removeValue(forKey: app) }
          return mini ? "已最小化 \(app.rawValue)" : "已把 \(app.rawValue) 切到最前面"
        }
        try await Task.sleep(for: .milliseconds(45))
      }
      throw LabError("没能确认\(app.rawValue)的窗口状态。")
    }
    return verb == .minimize ? "已最小化白板" : "已把白板切到最前面"
  }
}
