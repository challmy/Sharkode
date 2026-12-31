import AppKit
import Carbon.HIToolbox

@MainActor final class MacSurface: DesktopSurface, PilotInAppSurface {
  private(set) var driver: WindowDriver
  var name: String { driver.ref.name }
  let withImage: Bool
  private let userGoal: String
  private struct SearchFocus {
    let point: CGPoint
    let hit: AXUIElement
    let window: WindowRef
    let time: ContinuousClock.Instant
    let input: [UInt32]
    var query: String?
  }
  private struct Dialog {
    let root: AXUIElement
    let labels: [PilotFrame.Item]
    let buttons: [Int: AXUIElement]
  }
  private var dialog: Dialog?
  private var confirmedDialog: AXUIElement?

  private func inspectDialog(_ root: AXUIElement) throws -> Dialog {
    var queue = [root]
    var labels = [PilotFrame.Item]()
    var buttons = [Int: AXUIElement]()
    var seen = Set<AXUIElement>()
    let limit = ContinuousClock.now.advanced(by: .milliseconds(500))
    while !queue.isEmpty {
      try Task.checkCancellation()
      guard queue.count + seen.count <= 140, ContinuousClock.now < limit else {
        throw LabError("弹窗内容仍在变化，未点击")
      }
      let element = queue.removeFirst()
      guard seen.insert(element).inserted else { continue }
      guard !AX.secure(element) else { throw LabError("请手动处理受保护的弹窗") }
      let role = AX.attr(element, kAXRoleAttribute) as? String ?? ""
      let isButton = role == "AXButton"
      if isButton || role == "AXStaticText" || CFEqual(element, root) {
        var label = AX.name(element)
        if role == "AXStaticText", let value = AX.attr(element, kAXValueAttribute) as? String {
          label = value
        }
        guard label.count < 600 else { throw LabError("未能完整核对弹窗内容") }
        if !label.isEmpty {
          let id = labels.count + 1
          let enabled = isButton && AX.attr(element, kAXEnabledAttribute) as? Bool == true
          labels.append(.init(id: id, role: enabled ? "AXButton" : "text", label: label))
          if enabled { buttons[id] = element }
        }
      }
      if !isButton {
        let nodes = AX.attr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        queue.append(contentsOf: nodes.prefix(141))
      }
    }
    guard !buttons.isEmpty else { throw LabError("无法确认弹窗中的可用按钮") }
    return Dialog(root: root, labels: labels, buttons: buttons)
  }

  private func pressDialog(_ step: DesktopStep, in frame: PilotFrame) async throws {
    try Task.checkCancellation()
    guard case .click(let id) = step, frame.window == driver.ref, let observed = dialog,
      frame.items == observed.labels, let button = observed.buttons[id],
      let root = driver.dialog(), CFEqual(root, observed.root),
      confirmedDialog.map({ !CFEqual($0, root) }) ?? true,
      !IsSecureEventInputEnabled(), NSEvent.pressedMouseButtons == 0
    else { throw LabError("确认框或焦点已变化，未执行") }
    let fresh = try inspectDialog(root)
    let item = try frame.item(id)
    let details = fresh.labels.filter { $0.role == "text" }.map(\.label).joined(separator: "\n")
    guard fresh.labels == observed.labels, fresh.buttons[id].map({ CFEqual(button, $0) }) == true,
      fresh.labels.filter({ $0.role == "AXButton" && $0.label == item.label }).count == 1,
      ContinuationPolicy.allowsDialog(item.label, details: details, goal: userGoal)
    else { throw LabError("未核对到与你指令一致的弹窗操作，未点击") }
    let rect = try PilotAX.frame(button, limit: 32768)
    let bounds = try PilotAX.frame(root, limit: 32768)
    let point = CGPoint(x: rect.midX, y: rect.midY)
    var pid: pid_t = 0
    guard bounds.contains(point), AXUIElementGetPid(button, &pid) == .success, pid == driver.ref.pid,
      driver.dialogExposed(at: point, bounds: bounds), driver.dialog().map({ CFEqual(root, $0) }) == true
    else { throw LabError("确认框被其他窗口覆盖或已变化，未点击") }
    try Task.checkCancellation()
    // Never send a coordinate click or Return to a document behind a sheet.
    beginNavigation()
    confirmedDialog = root
    guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
      throw LabError("应用未确认接收弹窗操作，未重试")
    }
    for _ in 0..<10 {
      try await Task.sleep(for: .milliseconds(60))
      guard driver.dialog().map({ CFEqual(root, $0) }) == true else { return }
    }
    throw LabError("已点击确认，窗口还在处理，未重复操作")
  }

  private var searchGoal:String {userGoal}
  private var search: SearchFocus?
  private var searchWritten = false
  private static func activity() -> [UInt32] {
    [CGEventType.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel].map {
      CGEventSource.counterForEventType(.hidSystemState, eventType: $0)
    }
  }
  private func checkSearch(_ focus: SearchFocus) throws {
    try ready()
    guard driver.ref == focus.window, !IsSecureEventInputEnabled(),
      focus.time.duration(to: .now) < .seconds(30), Self.activity() == focus.input,
      AX.element(driver.root, kAXFocusedUIElementAttribute) == nil,
      CFEqual(try driver.hit(focus.point), focus.hit)
    else { throw LabError("搜索框焦点已变化，已停止。") }
  }
  private func enterSearch(_ text: String, focus: SearchFocus) async throws {
    guard !searchWritten, SearchField.permits(text, goal: searchGoal) else {
      throw LabError("未能核对原指令中的搜索词，未输入。")
    }
    try checkSearch(focus)
    var fresh = focus
    searchWritten = true
    try driver.selectSearchText()
    try await Task.sleep(for: .milliseconds(45))
    try checkSearch(focus)
    try await driver.sendCharacters(text) { try self.checkSearch(focus) }
    try checkSearch(focus)
    PilotEvent.log("search.replaced")
    fresh.query = text
    search = fresh
  }
  // Narrow fast path. Only a uniquely identified search widget can
  // replace its old contents. Never clear a generic text editor or clipboard.
  static func searchEditor(_ field: AXUIElement) -> Bool {
    guard AX.isEditor(field), AX.attr(field, kAXRoleAttribute) as? String == "AXTextField" else {
      return false
    }
    if AX.attr(field, kAXSubroleAttribute) as? String == "AXSearchField" { return true }
    let name = Self.title(field).lowercased()
    return ["搜索", "搜索框", "查找", "search", "find"].contains(name)
  }
  private func replaceNativeSearch(_ text: String) async throws -> Bool {
    guard SearchField.permits(text, goal: searchGoal), !searchWritten, !IsSecureEventInputEnabled(),
      let field = AX.element(driver.root, kAXFocusedUIElementAttribute), Self.searchEditor(field),
      let parent = AX.element(field, kAXWindowAttribute), CFEqual(parent, driver.window),
      let prior = AX.attr(field, kAXValueAttribute) as? String
    else { return false }
    func check() throws {
      try ready()
      guard !IsSecureEventInputEnabled(),
        let now = AX.element(driver.root, kAXFocusedUIElementAttribute),
        CFEqual(now, field), Self.searchEditor(now)
      else { throw LabError("搜索焦点已变化。") }
    }
    try check()
    searchWritten = true
    if prior != text {
      try driver.selectSearchText()
      try await Task.sleep(for: .milliseconds(45))
      try check()
      if !prior.isEmpty {
        guard let raw = AX.attr(field, kAXSelectedTextRangeAttribute),
          CFGetTypeID(raw) == AXValueGetTypeID()
        else { throw LabError("未能核实选中的搜索词。") }
        var r = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &r), r.location == 0,
          r.length == prior.utf16.count
        else { throw LabError("未能选中原搜索词。") }
      }
      try await driver.sendCharacters(text, validate: check)
    }
    for _ in 0..<6 {
      try await Task.sleep(for: .milliseconds(40))
      try check()
      if AX.attr(field, kAXValueAttribute) as? String == text {
        lastEntry = (field, text, 0)
        PilotEvent.log("search.native")
        return true
      }
    }
    throw LabError("未能核对搜索框内容，未按回车。")
  }
  func reveal(_ item: PilotFrame.Item, in frame: PilotFrame) async throws {
    try ready()
    guard frame.window == driver.ref, driver.ref.unchanged(), driver.dialog() == nil,
      item.center?.count == 2, !IsSecureEventInputEnabled(), NSEvent.pressedMouseButtons == 0
    else { throw LabError("窗口或输入状态已变化，未悬停") }
    let p = try WindowRef.point(item.cx,item.cy,in:driver.ref.box)
    _ = try await driver.readyHit(p)
    try Task.checkCancellation()
    guard driver.valid(), driver.ref.unchanged(), driver.exposed(p), NSEvent.pressedMouseButtons == 0,
      let move = CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:p,mouseButton:.left)
    else { throw LabError("目标不可见，未悬停") }
    move.flags = []
    move.post(tap:.cghidEventTap)
    PilotEvent.log("item.hover")
    try await Task.sleep(for:.milliseconds(180))
  }

  func submitLocal(_ query: String, in frame: PilotFrame) async throws -> Bool {
    guard frame.window == driver.ref, driver.ref.unchanged(), driver.dialog() == nil,
      !searchWritten, menuRoot == nil else { return false }
    return try await searchOnce(query) != nil
  }

  func searchOnce(_ query: String) async throws -> String? {
    guard withImage, SearchField.permits(query, goal: searchGoal), !IsSecureEventInputEnabled() else {
      return nil
    }
    guard !searchWritten else { return nil }
    // Only scan native controls, then inspect a single toolbar crop when needed.
    // No full-window OCR, model upload or caret sampling for a literal search.
    _ = try await readOnce(nativeOnly: true)
    let inputs = nodes.values.filter { Self.searchEditor($0.obj) }
    if completeScan, inputs.count == 1, let field = inputs.first {
      let p = CGPoint(x: field.rect.midX, y: field.rect.midY)
      guard let hit = try? driver.hit(p),
        CFEqual(hit, field.obj) || Self.belongs(hit, to: field.obj)
      else { return nil }
      if PilotClickProbe.shared.enabled {
        try await previewClick(.local(p, source: "系统控件", label: field.name, window: driver.ref))
      }
      try await click(p, expected: field)
      for delay in [40, 70, 120, 180] {
        try await Task.sleep(for: .milliseconds(delay))
        try ready()
        if let now = AX.element(driver.root, kAXFocusedUIElementAttribute), CFEqual(field.obj,now) { break }
      }
      guard let now = AX.element(driver.root, kAXFocusedUIElementAttribute),
        CFEqual(field.obj, now), try await replaceNativeSearch(query)
      else { throw LabError("未能确认搜索框焦点。") }
    } else {
      guard inputs.isEmpty else { return nil }
      let image = try await driver.snapshot()
      guard let unit = try await SearchField.toolbar(image.png) else {
        PilotEvent.log("search.noUniqueLens")
        return nil
      }
      let box = driver.ref.box
      let p = CGPoint(x: box.minX + unit.x * box.width, y: box.minY + unit.y * box.height)
      guard let hit = try? driver.hit(p), let role = AX.attr(hit, kAXRoleAttribute) as? String,
        ["AXWindow", "AXGroup", "AXWebArea", "AXScrollArea"].contains(role)
      else { return nil }
      if PilotClickProbe.shared.enabled {
        try await previewClick(.local(p, source: "本机图标识别", label: "搜索框",
          window: driver.ref, snapshot: image))
      }
      try await click(p, toolbarSearch: true, original: image.png)
      // A custom toolbar may mount a native editor only after the first click.
      try await Task.sleep(for: .milliseconds(70))
      try ready()
      if let field = AX.element(driver.root,kAXFocusedUIElementAttribute) {
        search = nil
        guard Self.searchEditor(field), let rect = try? PilotAX.frame(field,limit:32768),
          rect.insetBy(dx:-12,dy:-8).contains(p), try await replaceNativeSearch(query)
        else { throw LabError("未能确认点击位置的搜索框，未提交。") }
      } else {
        guard let focus = search else { throw LabError("搜索框未取得焦点。") }
        try await enterSearch(query, focus: focus)
        guard let confirmed = search, confirmed.query == query else { throw LabError("未确认搜索词。") }
        try checkSearch(confirmed)
        search = nil
      }
    }
    try ready()
    try driver.navigationKey("return")
    PilotEvent.log("search.submitted")
    return "已提交搜索"
  }
  let cursor: VirtualCursor
  private struct Node {
    let obj: AXUIElement
    let rect: CGRect
    let name: String
  }
  private let followsNewWindows: Bool
  private var parents = [WindowRef]()
  private var transition: (known: Set<CGWindowID>, time: ContinuousClock.Instant, input: [UInt32])?
  private func beginNavigation() {
    guard followsNewWindows else { return }
    transition = driver.ref.windowIDs().map { ($0, .now, Self.activity()) }
  }
  private var completeScan = false
  private var lastEntry: (AXUIElement, String, Int?)?
  func verifyInsertion(_ text: String) async throws -> Bool {
    // Dispatch to a custom view is not proof that its editor accepted text.
    if search != nil { return false }
    guard let (field, value, offset) = lastEntry, value == text, let offset else { return false }
    for delay in [35, 75, 140] {
      try await Task.sleep(for: .milliseconds(delay))
      if driver.hasInsertion(text, in: field, at: offset) { return true }
    }
    return false
  }
  func verifyForm(_ values: [String: String], in frame: PilotFrame) throws -> Bool {
    try ready()
    let result = Self.matchesForm(values, in: frame) { nodes[$0]?.obj }
    try ready()
    return result
  }
  static func matchesForm(
    _ values: [String: String], in frame: PilotFrame, node: (Int) -> AXUIElement?
  ) -> Bool {
    for (label, value) in values {
      let matches = frame.items.filter { $0.isFormEditor && $0.label == label }
      guard matches.count == 1, let item = matches.first, let field = node(item.id),
        !AX.secure(field), AX.isEditor(field), Self.title(field) == label,
        AX.attr(field, kAXValueAttribute) as? String == value
      else { return false }
    }
    return !values.isEmpty
  }
  // WebKit may expose the same cells via rows, columns and the header group.
  // Deduplicate the AX references before the traversal budget is charged.
  static func appendChildren(
    _ obj: AXUIElement, to queue: inout [AXUIElement], seen: inout Set<AXUIElement>
  ) -> Bool {
    guard let children = AX.attr(obj, kAXChildrenAttribute) as? [AXUIElement] else { return true }
    for child in children {
      if !seen.insert(child).inserted { continue }
      guard queue.count < 1000 else { return false }
      queue.append(child)
    }
    return true
  }

  private static func headerText(_ cell: AXUIElement) -> String? {
    guard AX.attr(cell, kAXRoleAttribute) as? String == "AXCell",
      let texts = AX.attr(cell, kAXChildrenAttribute) as? [AXUIElement],
      texts.count == 1, let label = texts.first,
      AX.attr(label, kAXRoleAttribute) as? String == "AXStaticText",
      let text = AX.attr(label, kAXValueAttribute) as? String,
      !text.isEmpty, text.count <= 48
    else { return nil }
    return text
  }

  private static func columnTitle(_ element: AXUIElement, fallback: String) -> String {
    guard fallback.isEmpty || ParameterGrid.column(fallback) != nil,
      let cell = AX.element(element, kAXParentAttribute),
      AX.attr(cell, kAXRoleAttribute) as? String == "AXCell",
      let headers = AX.attr(cell, "AXColumnHeaderUIElements") as? [AXUIElement],
      !headers.isEmpty
    else { return fallback }
    guard headers.count == 1, let header = headers.first,
      let title = headerText(header), let kind = ParameterGrid.column(title),
      fallback.isEmpty || ParameterGrid.column(fallback) == kind
    else { return "" }
    return fallback.isEmpty ? title : fallback
  }

  static func allRows(_ rows: [AXUIElement], in table: AXUIElement) -> Bool {
    guard let all = AX.attr(table, kAXRowsAttribute) as? [AXUIElement],
      rows.allSatisfy({ r in all.contains(where: { CFEqual($0, r) }) })
    else { return false }
    if all.count == rows.count { return true }
    // A missing data row, including a virtualized offscreen row, is never
    // equivalent to a header. Only discount an explicitly linked static row.
    guard all.count == rows.count + 1, let first = all.first,
      !rows.contains(where: { CFEqual($0, first) }),
      let headers = AX.attr(table, "AXColumnHeaderUIElements") as? [AXUIElement],
      let cells = AX.attr(first, kAXChildrenAttribute) as? [AXUIElement],
      cells.count == headers.count, (2...12).contains(cells.count),
      cells.allSatisfy({ cell in
        headerText(cell) != nil && headers.contains(where: { CFEqual($0, cell) })
      })
    else { return false }
    return true
  }

  // Only pair fields with a common AXRow in the same named table. Never
  // derive row membership from the onscreen order of repeated labels.
  static func parameters(_ items: [PilotFrame.Item], node: (Int) -> AXUIElement?) -> ParameterGrid?
  {
    var table: AXUIElement?
    var rows = [AXUIElement]()
    var keys = [Int: (Int, String)]()
    var values = [Int: (Int, String)]()
    for item in items where item.isFormEditor {
      if ParameterGrid.named(item.label) { return nil }
      guard let column = ParameterGrid.column(item.label) else { continue }
      guard let element = node(item.id), !AX.secure(element), AX.isEditor(element),
        title(element) == item.label
      else { return nil }
      var parent = element
      var row: AXUIElement?
      var owner: AXUIElement?
      for _ in 0..<7 {
        guard let ancestor = AX.element(parent, kAXParentAttribute) else { break }
        parent = ancestor
        let role = AX.attr(parent, kAXRoleAttribute) as? String
        if role == "AXRow" {
          if row != nil { return nil }
          row = parent
        }
        if role == "AXTable" {
          owner = parent
          break
        }
        if role == "AXWindow" { break }
      }
      guard let row, let owner, ParameterGrid.named(AX.name(owner)),
        table.map({ CFEqual($0, owner) }) ?? true,
        let text = AX.attr(element, kAXValueAttribute) as? String
      else { return nil }
      table = owner
      let index = rows.firstIndex(where: { CFEqual($0, row) }) ?? rows.count
      if index == rows.count { rows.append(row) }
      if column == .key {
        guard keys[index] == nil else { return nil }
        keys[index] = (item.id, text)
      } else {
        guard values[index] == nil else { return nil }
        values[index] = (item.id, text)
      }
    }
    guard let table, (1...12).contains(rows.count),
      allRows(rows, in: table)
    else { return nil }
    var result = [ParameterGrid.Row]()
    for i in rows.indices {
      guard let k = keys[i], let v = values[i] else { return nil }
      result.append(.init(keyID: k.0, valueID: v.0, key: k.1, value: v.1))
    }
    return ParameterGrid(rows: result)
  }

  func newTurn() {
    dialog = nil
    transition = nil
    lastEntry = nil
    search = nil
    searchWritten = false
  }
  // Only the host can rebind a surface, after verifying the application the
  // user named. Discard every object whose identity belonged to the old view.
  func replaceDriver(_ next: WindowDriver) throws {
    try Task.checkCancellation()
    guard followsNewWindows, next.valid() || next.dialog() != nil, WindowRef.supported(next.ref.bundle) else {
      throw LabError("没有确认新的前台窗口，已停止")
    }
    parents.removeAll()
    newTurn()
    nodes.removeAll()
    menus.removeAll()
    menuRoot = nil
    visualTargets.removeAll()
    navigationGroups.removeAll()
    cachedVisual = nil
    lastEncoded = nil
    completeScan = false
    driver = next
  }

  func selectedText() throws -> String {
    try ready()
    guard !IsSecureEventInputEnabled(),
      let field = AX.element(driver.root, kAXFocusedUIElementAttribute), !AX.secure(field),
      let parent = AX.element(field, kAXWindowAttribute), CFEqual(parent, driver.window),
      let selection = AX.attr(field, kAXSelectedTextAttribute) as? String, !selection.isEmpty
    else { throw LabError("无法取得这个窗口中的选中文字") }
    try ready()
    return selection
  }

  func insertMaterial(_ text: String, in frame: PilotFrame) async throws {
    try ready()
    let focused = frame.items.filter { $0.role.hasSuffix(" focused") }
    guard frame.window == driver.ref, menuRoot == nil, !IsSecureEventInputEnabled(),
      focused.count == 1, let item = focused.first, let node = nodes[item.id],
      item.isWorkbenchEditor,
      let field = try driver.focusedEditor(), CFEqual(node.obj, field),
      AX.caret(field) != nil, Self.title(field) == node.name,
      try PilotAX.frame(field, limit: 32768) == node.rect,
      AX.attr(field, kAXRoleAttribute) as? String == "AXTextArea" || Command.allowedTyping(text)
    else { throw Reobserve(reason: "请先聚焦一个普通编辑区，未粘贴内容") }
    let caret = AX.caret(field)
    lastEntry = (field, text, caret)
    // Paste multiline data atomically. Never turn line breaks into key events.
    if !Command.allowedTyping(text) {
      guard CFEqual(try driver.field(), field), AX.caret(field) == caret else {
        throw LabError("输入位置变化，未写入")
      }
      try await driver.paste([text as NSString])
    } else {
      try await driver.type(text, into: field)
    }
    try Task.checkCancellation()
    guard try await verifyInsertion(text) else {
      throw LabError("已尝试写入，未能核对完整正文，不会重试或提交")
    }
  }
  private var nodes = [Int: Node]()
  private var visualTargets = [Int: LocalVision.Label]()
  private var cachedVisual: (Data, PilotLocator.Scan, [LocalVision.Label])?
  private(set) var ocrFailures = 0
  private(set) var emptyScans = 0
  private var lastEncoded: (png: Data, jpeg: Data?)?
  private var navigationGroups = [String]()
  static func menuHint(group: String, item: String) -> String? {
    guard !group.isEmpty, group.count <= 30, !item.isEmpty, item.count <= 45,
      !["窗口", "Window", "Services", "服务", "最近", "Recent"].contains(where: group.contains),
      !["最近", "Recent", "http:", "https:", "/", "@", "\n"].contains(where: item.contains),
      !ContinuationPolicy.requiresSingleStep(item), Command.allowedTyping(item)
    else { return nil }
    return group + " → " + item
  }
  // Never invalidate the executor's AX map while it is waiting for a token.
  // Sample only the authorized window. Samples remain local and never become action targets.
  func sceneChanged(since frame: PilotFrame) async throws -> Bool {
    guard let original = frame.image, frame.window == driver.ref, menuRoot == nil,
      dialog == nil, let fresh = try? await driver.snapshot(retry: false) else { return false }
    try checkWhilePlanning()
    return await Task.detached(priority: .utility) {
      PilotClickPlan.sceneChanged(original, fresh.png)
    }.value
  }

  func checkWhilePlanning() throws {
    try Task.checkCancellation()
    if let dialog {
      guard driver.dialog().map({ CFEqual($0, dialog.root) }) == true,
        !IsSecureEventInputEnabled() else { throw LabError("确认框已变化，已停止") }
      return
    }
    if driver.dialog() != nil {
      throw Reobserve(reason: "当前文稿已弹出对话框，重新读取弹窗")
    }
    guard driver.app.isActive, !driver.app.isTerminated,
      let focused = AX.element(driver.root, kAXFocusedWindowAttribute),
      CFEqual(focused, driver.window),
      (AX.attr(driver.window, "AXSheets") as? [AXUIElement] ?? []).isEmpty
    else {
      if try refreshGeometry() { throw Reobserve(reason: "同应用目标窗口已变化，重新读取") }
      throw LabError("已切换窗口，之前的操作已停下。")
    }
    if let input = AX.element(driver.root, kAXFocusedUIElementAttribute), AX.secure(input) {
      throw LabError("当前是受保护的输入框，已停下。")
    }
  }
  func discover() async throws -> [String] {
    try ready()
    let window = driver.ref
    var hints = navigationGroups
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(220))
    // Inspect available names only. Never press or open a menu to enumerate it.
    for id in menus.keys.sorted() {
      if hints.count >= 40 || ContinuousClock.now >= deadline { break }
      guard let group = menus[id],
        let submenu = (AX.attr(group, kAXChildrenAttribute) as? [AXUIElement])?.first,
        AX.attr(submenu, kAXRoleAttribute) as? String == "AXMenu"
      else { continue }
      let title = AX.name(group)
      let entries = AX.attr(submenu, kAXChildrenAttribute) as? [AXUIElement] ?? []
      var included = 0
      for entry in entries.prefix(24) {
        if included >= 6 || hints.count >= 40 || ContinuousClock.now >= deadline { break }
        try Task.checkCancellation()
        guard AX.attr(entry, kAXEnabledAttribute) as? Bool != false,
          let hint = Self.menuHint(group: title, item: AX.name(entry))
        else { continue }
        hints.append(hint)
        included += 1
      }
      await Task.yield()
    }
    try ready()
    return window == driver.ref ? hints : []
  }
  private var menuRoot: AXUIElement?
  private var menus = [Int: AXUIElement]()
  init(
    driver: WindowDriver, withImage: Bool, cursor: VirtualCursor, followsNewWindows: Bool = false,
    userGoal: String = ""
  ) {
    self.followsNewWindows = followsNewWindows
    self.driver = driver
    self.userGoal = userGoal
    self.withImage = withImage
    self.cursor = cursor
  }
  typealias AX = WindowDriver
  // Native forms often expose a separate static label instead of naming
  // the editor. Do not derive names from user-entered values or proximity.
  static func title(_ obj: AXUIElement, role knownRole: String? = nil) -> String {
    let name = AX.name(obj)
    let role = knownRole ?? AX.attr(obj, kAXRoleAttribute) as? String
    if role == "AXTextField" || role == "AXTextArea" {
      guard !AX.secure(obj) else { return "" }
      let hint = AX.attr(obj, kAXPlaceholderValueAttribute) as? String ?? ""
      let fallback = name.isEmpty ? hint : name
      guard let label = AX.element(obj, kAXTitleUIElementAttribute) else {
        return columnTitle(obj, fallback: fallback)
      }
      // Don't mask a sensitive direct name or a search field with a caption.
      guard
        [name, hint].allSatisfy({
          $0.isEmpty || $0 == "输入框"
            || PilotFrame.Item(id: 0, role: "AXTextField", label: $0).isFormEditor
        })
      else { return "" }
      var fieldPID: pid_t = 0
      var labelPID: pid_t = 0
      guard AXUIElementGetPid(obj, &fieldPID) == .success,
        AXUIElementGetPid(label, &labelPID) == .success,
        fieldPID > 0, fieldPID == labelPID, !AX.secure(label),
        AX.attr(label, kAXRoleAttribute) as? String == "AXStaticText"
      else { return "" }
      if let linked = AX.attr(label, kAXServesAsTitleForUIElementsAttribute) {
        guard let fields = linked as? [AXUIElement], fields.count == 1, CFEqual(fields[0], obj)
        else { return "" }
      }
      let raw = AX.attr(label, kAXValueAttribute) as? String ?? AX.name(label)
      let caption = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .trimmingCharacters(in: CharacterSet(charactersIn: "*＊:： "))
      guard (1...48).contains(caption.count), Command.allowedTyping(caption) else { return "" }
      if !name.isEmpty && name != "输入框" && name != hint && Launch.key(name) != Launch.key(caption) {
        return ""
      }
      return columnTitle(obj, fallback: caption)
    }
    if !name.isEmpty { return name }
    if let hint = AX.attr(obj, kAXPlaceholderValueAttribute) as? String { return hint }
    if role == "AXStaticText" {
      return AX.attr(obj, kAXValueAttribute) as? String ?? ""
    }
    return ""
  }
  private func ready() throws {
    try Task.checkCancellation()
    guard driver.valid(), driver.ref.unchanged(), NSEvent.pressedMouseButtons == 0 else {
      throw LabError("目标窗口或焦点已变化，任务已停止。")
    }
    if let f = AX.element(driver.root, kAXFocusedUIElementAttribute), AX.secure(f) {
      throw LabError("请先离开受保护的输入框。")
    }
  }
  private func refreshGeometry() throws -> Bool {
    try Task.checkCancellation()
    let old = driver.ref
    guard !driver.app.isTerminated, driver.app.isActive,
      let current = WindowRef.list().first(where: { $0.pid == old.pid }),
      current != old
    else { return false }
    let changed = !current.sameWindow(as: old)
    var returning = false
    if changed {
      returning = parents.last?.sameWindow(as: current) == true
      guard let transition, NSEvent.pressedMouseButtons == 0, !IsSecureEventInputEnabled(),
        old.follows(current, existing: transition.known, elapsed: transition.time.duration(to: .now),
          uninterrupted: transition.input == Self.activity(), parent: parents.last,
          childGone: returning && current.windowIDs()?.contains(old.id) == false)
      else {
        PilotJournal.current?.event("窗口来源未确认", transition == nil ? "没有导航记录" : "窗口来源、输入或时间不符")
        throw LabError("目标窗口已切换，任务已停止。")
      }
    }
    let updated = try WindowDriver(current)
    guard updated.valid() || updated.dialog() != nil, changed || CFEqual(updated.window, driver.window) else {
      throw LabError("无法核对新窗口，任务已停止。")
    }
    if changed {
      if returning { parents.removeLast() }
      else { parents = Array(parents.suffix(5)) + [old] }
      PilotJournal.current?.event(returning ? "回到父窗口" : "跟随同应用新窗口", current.name)
      newTurn()
      navigationGroups.removeAll()
      completeScan = false
    }
    visualTargets.removeAll()
    cachedVisual = nil
    lastEncoded = nil
    driver = updated
    menuRoot = nil
    nodes.removeAll()
    menus.removeAll()
    return true
  }
  func read() async throws -> PilotFrame { try await read(matching: nil) }
  func read(matching match: NavigationMatch?) async throws -> PilotFrame {
    // A click can replace the window while the AX scan or capture is in
    // flight. Retry only observation, never dispatch the action again.
    for delay in [50, 110, 210] {
      do { return try await readOnce(matching: match) } catch {
        try Task.checkCancellation()
        guard let transition, transition.time.duration(to: .now) < .seconds(2),
          driver.app.isActive, !driver.valid(), NSEvent.pressedMouseButtons == 0
        else { throw error }
        try await Task.sleep(for: .milliseconds(delay))
      }
    }
    return try await readOnce(matching: match)
  }
  func matchesLayout(_ layout: WindowLayout, after frame: PilotFrame) throws -> Bool {
    try ready()
    guard let window = frame.window, driver.ref.sameWindow(as: window) else { return false }
    let actual = try PilotAX.frame(driver.window, limit: 32768)
    return actual == driver.ref.box && layout.matches(actual, in: driver.visibleDisplay)
  }
  func confirm(_ label: String, after frame: PilotFrame) async throws -> Bool {
    guard let window = frame.window, driver.ref.sameWindow(as: window) else { return false }
    // For a native label do a second independent AX scan. Avoid capturing,
    // compressing and OCRing the window just to re-read the same label.
    let native = frame.items.contains { $0.label == label && $0.role != "visual" }
    let fresh = try await readOnce(nativeOnly: native)
    try Task.checkCancellation()
    guard fresh.window?.sameWindow(as: window) == true else { return false }
    if native { return fresh.items.contains { $0.label == label && $0.role != "visual" } }
    return try await fresh.shows(label)
  }
  private func readOnce(nativeOnly: Bool = false, matching match: NavigationMatch? = nil)
    async throws -> PilotFrame
  {
    try Task.checkCancellation()
    if driver.dialog() == nil { _ = try refreshGeometry() }
    if let root = driver.dialog() {
      guard !IsSecureEventInputEnabled() else { throw LabError("请手动处理受保护的弹窗") }
      let inspected = try inspectDialog(root)
      newTurn()
      menuRoot = nil
      nodes.removeAll()
      menus.removeAll()
      visualTargets.removeAll()
      navigationGroups.removeAll()
      cachedVisual = nil
      lastEncoded = nil
      dialog = inspected
      return PilotFrame(items: inspected.labels, image: nil, window: driver.ref, isDialog: true)
    }
    dialog = nil
    try ready()
    async let pixels: PilotSnapshot? = withImage && !nativeOnly && match == nil ? driver.snapshot() : nil
    nodes.removeAll()
    var list = [
      PilotFrame.Item(
        id: 1, role: "text", label: WindowLayout.describe(driver.ref.box, in: driver.visibleDisplay)
      )
    ]
    menus.removeAll()
    if let menu = menuRoot ?? AX.element(driver.root, kAXMenuBarAttribute) {
      let children = AX.attr(menu, kAXChildrenAttribute) as? [AXUIElement] ?? []
      for child in children.prefix(45) {
        let name = AX.name(child)
        guard !name.isEmpty, name.count <= 65,
          AX.attr(child, kAXEnabledAttribute) as? Bool != false,
          !["Apple", ""].contains(name)
        else { continue }
        let sub = (AX.attr(child, kAXChildrenAttribute) as? [AXUIElement])?.first
        let group = sub.map { AX.attr($0, kAXRoleAttribute) as? String == "AXMenu" } ?? false
        let id = list.count + 1
        menus[id] = child
        list.append(.init(id: id, role: group ? "menuGroup" : "menuItem", label: name))
      }
    }
    completeScan = true
    navigationGroups.removeAll(keepingCapacity: true)
    var queue = [driver.window]
    var seen: Set<AXUIElement> = [driver.window]
    // Keep the first trusted tree path for each node. The indices are
    // observation-local and don't require another AX query per control.
    var areas = [Int:PilotLocator.Area]()
    func headers(_ obj: AXUIElement, _ attribute: String) -> [String] {
      guard let elements = AX.attr(obj, attribute) as? [AXUIElement], elements.count <= 6 else { return [] }
      return elements.compactMap { h in
        guard !AX.secure(h) else { return nil }
        let text = Self.headerText(h) ?? AX.name(h)
        return !text.isEmpty && text.count <= 48 ? text : nil
      }
    }
    var ancestry: [AXUIElement: (region: Int?, row: Int?)] = [:]
    var i = 0
    // Visual planning can fall back to pixels for deep trees. Never infer a
    // unique input field from a traversal that ran out of time.
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(withImage ? 270 : 400))
    let roles: Set<String> = [
      "AXButton", "AXRadioButton", "AXLink", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXTab",
      "AXTextField", "AXTextArea", "AXStaticText", "AXComboBox", "AXRow", "AXCell", "AXMenuItem",
      "AXHeading",
    ]
    while i < queue.count && i < 950 && list.count < 110 && ContinuousClock.now < deadline {
      let obj = queue[i]
      i += 1
      if i % 16 == 0 {
        await Task.yield()
        try Task.checkCancellation()
      }
      guard !AX.secure(obj) else {
        completeScan = false
        continue
      }
      let start = queue.count
      if !Self.appendChildren(obj, to: &queue, seen: &seen) { completeScan = false }
      let role = AX.attr(obj, kAXRoleAttribute) as? String ?? ""
      var path = ancestry[obj] ?? (region: nil, row: nil)
      if ["AXTable", "AXList", "AXScrollArea", "AXOutline", "AXToolbar", "AXWebArea", "AXDocument", "AXPage", "AXGrid"].contains(role) {
        path = (i, nil)
        if let rect = try? PilotAX.frame(obj, limit: 32768) {
          let win = driver.ref.box
          let box = rect.offsetBy(dx: -win.minX, dy: -win.minY)
            .applying(CGAffineTransform(scaleX: 1000/win.width, y: 1000/win.height))
            .intersection(PilotLocator.canvas)
          if !box.isEmpty { areas[i] = .init(kind:role, box:box) }
        }
      }
      if role == "AXRow" { path.row = i }
      if path.row != nil || path.region != nil {
        for child in queue[start...] { ancestry[child] = path }
      }
      if ["AXToolbar", "AXOutline", "AXTabGroup", "AXSplitGroup"].contains(role),
        navigationGroups.count < 10,
        let rect = try? PilotAX.frame(obj, limit: 32768), rect.intersects(driver.ref.box)
      {
        let label = AX.name(obj)
        let region = rect.midX < driver.ref.box.midX ? "左侧" : "右侧"
        let group = role == "AXToolbar" ? "工具栏" : region + "导航区"
        if let hint = Self.menuHint(group: group, item: label) { navigationGroups.append(hint) }
      }
      guard roles.contains(role),
        AX.attr(obj, kAXEnabledAttribute) as? Bool != false,
        let rect = try? PilotAX.frame(obj, limit: 32768),
        driver.ref.box.contains(CGPoint(x: rect.midX, y: rect.midY))
      else { continue }
      var label = Self.title(obj, role: role)
      if role == "AXCell", label.isEmpty { label = Self.headerText(obj) ?? "" }
      let editable = ["AXTextArea", "AXTextField", "AXComboBox"].contains(role)
      guard !label.isEmpty || editable || (role == "AXCell" && path.region != nil), label.count <= 100 else {
        if editable { completeScan = false }
        continue
      }
      let id = list.count + 1
      let isText = role == "AXStaticText" || role == "AXHeading"
      var selected: Bool?
      if ["AXRow", "AXTab", "AXRadioButton", "AXCell", "AXLink", "AXButton", "AXStaticText"]
        .contains(role)
      {
        selected = AX.attr(obj, kAXSelectedAttribute) as? Bool
        if selected == nil && ["AXTab", "AXRadioButton"].contains(role) {
          selected = AX.attr(obj, kAXValueAttribute) as? Bool
        }
        if selected == nil, let parent = AX.element(obj, kAXParentAttribute),
          ["AXRow", "AXTab", "AXCell", "AXRadioButton"].contains(
            AX.attr(parent, kAXRoleAttribute) as? String ?? "")
        {
          selected = AX.attr(parent, kAXSelectedAttribute) as? Bool
        }
      }
      if !isText { nodes[id] = Node(obj: obj, rect: rect, name: label) }
      let focused =
        editable
        && AX.element(driver.root, kAXFocusedUIElementAttribute).map { CFEqual($0, obj) } == true
      list.append(
        .init(
          id: id, role: isText ? "text" : role + (focused ? " focused" : ""),
          label: label.isEmpty && editable ? "输入框" : label,
          center: [
            Int((rect.midX - driver.ref.box.minX) * 1000 / driver.ref.box.width),
            Int((rect.midY - driver.ref.box.minY) * 1000 / driver.ref.box.height),
          ], selected: selected, bounds: CGRect(
            x: (rect.minX - driver.ref.box.minX) * 1000 / driver.ref.box.width,
            y: (rect.minY - driver.ref.box.minY) * 1000 / driver.ref.box.height,
            width: rect.width * 1000 / driver.ref.box.width,
            height: rect.height * 1000 / driver.ref.box.height),
          region: path.region, row: path.row,
          columns: role == "AXCell" ? headers(obj,"AXColumnHeaderUIElements") : [],
          rowNames: role == "AXCell" ? headers(obj,"AXRowHeaderUIElements") : [],
          heading: role == "AXHeading"))
    }
    completeScan = completeScan && i == queue.count
    try ready()
    // A predicted control can be bound by the native scan alone. Keep the
    // normal screenshot/OCR fallback for incomplete or custom-drawn views.
    let snapshot: PilotSnapshot?
    if let match, withImage, !completeScan || match.target(in: list) == nil {
      snapshot = try await driver.snapshot()
    } else {
      snapshot = try await pixels
    }
    let png = snapshot?.png
    visualTargets.removeAll()
    let encoding: Task<Data?, Never>?
    if let png, lastEncoded?.png != png {
      encoding = Task.detached(priority: .userInitiated) {
        guard !Task.isCancelled, let bitmap = NSBitmapImageRep(data: png),
          let jpg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.76]),
          jpg.count < png.count
        else { return nil }
        return jpg
      }
    } else {
      encoding = nil
    }
    defer { encoding?.cancel() }
    // Custom-drawn surfaces often expose a menu bar and no actual controls.
    // Offer observed labels as local click anchors, never as instructions.
    var contextLabels = [LocalVision.Label]()
    var protectedText = [CGRect]()
    let scan = PilotLocator.scan(list, areas:areas, goal:userGoal, sparse:nodes.count < 10 || !completeScan)
    if let png, menuRoot == nil, scan != .native {
      var labels: [LocalVision.Label] = []
      if let (cached, plan, results) = cachedVisual, cached == png, plan == scan {
        labels = results
      } else {
        do {
          if case .zoom(let area) = scan {
            do { labels = try await LocalVision.zoom(png, region:area) }
            catch { try Task.checkCancellation(); ocrFailures += 1 }
          }
          if labels.isEmpty {
            labels = try await LocalVision.planningLabels(png, dense:PilotGrounding.needsText(list, goal:userGoal))
          }
          try Task.checkCancellation()
          if labels.isEmpty { emptyScans += 1 }
          cachedVisual = (png, scan, labels)
        } catch {
          try Task.checkCancellation()
          ocrFailures += 1
        }
      }
      if let match, !match.evidence, match.labels.count == 1, let name = match.labels.first,
        !labels.contains(where: { $0.confidence >= 0.5 && DirectNavigation.matchesLabel($0.title, name) && $0.x < 260 })
      {
        labels += (try? await LocalVision.sidebar(png, title: name)) ?? []
        try Task.checkCancellation()
      }
      protectedText = labels.compactMap(\.bounds)
      let firstVisual = list.count
      contextLabels = PilotGrounding.addLabels(labels, to: &list, goal: userGoal, targets: &visualTargets)
      for j in firstVisual..<list.count {
        let point = CGPoint(x:list[j].cx,y:list[j].cy)
        let containers = areas.filter { $0.value.box.contains(point) }
        let inner = containers.filter { candidate in
          containers.allSatisfy { $0.value.box.contains(candidate.value.box) }
        }
        if inner.count == 1 { list[j].region = inner.first?.key }
      }
    }
    if let png, menuRoot == nil, PlaybackGlyph.requested(userGoal) {
      let glyphs = await Task.detached(priority: .userInitiated) { PlaybackGlyph.detect(png) }.value
      try Task.checkCancellation()
      PilotGrounding.addGlyphs(glyphs, to: &list, targets: &visualTargets)
    }
    if let png, let encoding { lastEncoded = (png, await encoding.value) }
    let compressed = png == nil ? nil : lastEncoded?.jpeg
    try ready()
    guard nativeOnly || list.count > 1 || png != nil else {
      throw LabError("窗口未提供可读控件，请开启「视觉操作」后再试。")
    }
    var result = PilotFrame(items: list, image: png, upload: compressed, window: driver.ref,
                            stamp: snapshot?.stamp, contextLabels: contextLabels, protectedText: protectedText, areas: areas)
    if completeScan, userGoal.contains("=") || userGoal.contains("参数"), menuRoot == nil {
      result.grid = Self.parameters(list) { nodes[$0]?.obj }
    }
    if let search {
      try checkSearch(search)
      result.visualSearch = search.query == nil ? .focused : .written
    }
    PilotJournal.current?.observed(driver.ref, png)
    return result
  }

  // The realtime model chose keyboard events, not an AX field edit. Web
  // canvases often have no AX editor at all. Never redirect to another field.
  func liveType(_ text:String) async throws {
    try ready()
    let target=driver
    try await target.sendCharacters(text) {
      try self.ready()
      guard self.driver === target, !IsSecureEventInputEnabled() else {
        throw Reobserve(reason:"目标已变化或正在安全输入，未确认输入结果")
      }
    }
  }

  private func inputTarget(in frame: PilotFrame) async throws -> AXUIElement {
    // Focus often arrives a few run-loop iterations after a click.
    for delay in [0, 45, 90] {
      if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
      try ready()
      if let target = try driver.focusedEditor() { return target }
    }
    guard let id = frame.uniqueEditor(completeScan: completeScan), let node = nodes[id],
      AX.isEditor(node.obj), Self.title(node.obj) == node.name,
      (AX.attr(node.obj, kAXValueAttribute) as? String) == "",
      try PilotAX.frame(node.obj, limit: 32768) == node.rect,
      let hit = try? driver.hit(CGPoint(x: node.rect.midX, y: node.rect.midY)),
      CFEqual(hit, node.obj) || Self.belongs(hit, to: node.obj)
    else {
      throw Reobserve(reason: "尚未输入。先按用户意图点击目标输入框，再输入。多个输入框无法区分时只询问位置。")
    }
    // Request focus without dispatching a generic click or altering existing text.
    _ = AXUIElementSetAttributeValue(node.obj, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    for _ in 0..<5 {
      try await Task.sleep(for: .milliseconds(45))
      try ready()
      if let current = try driver.focusedEditor() {
        guard CFEqual(node.obj, current) || Self.belongs(current, to: node.obj) else {
          throw Reobserve(reason: "输入焦点已改变，尚未输入。")
        }
        return current
      }
    }
    throw Reobserve(reason: "没有取得输入焦点，请先点击目标输入框。")
  }

  func previewIfClick(_ step: DesktopStep, in frame: PilotFrame) async throws {
    if PilotClickProbe.shared.enabled {
      switch step {
      case .point(let x, let y):
        try await previewClick(PilotClickPlan.point(x, y, frame: frame))
      case .click(let id):
        let item = try frame.item(id)
        let target: CGPoint
        let source: String
        if let anchor = visualTargets[id] {
          target = try WindowRef.point(anchor.x, anchor.y, in: driver.ref.box)
          source = item.role == "visual" ? "文字锚点" : "图标锚点"
        } else if let node = nodes[id] {
          target = CGPoint(x: node.rect.midX, y: node.rect.midY)
          source = "系统控件"
        } else {
          throw LabError("点击诊断 · 已拦截菜单或弹窗操作，没有模型坐标")
        }
        try await previewClick(PilotClickPlan(source: source, label: item.label,
          association: frame.association(step), desktop: target,
          window: frame.window, original: frame.image, stamp: frame.stamp, decision: frame.decision))
      default: break
      }
    }
  }

  func perform(_ step: DesktopStep, in frame: PilotFrame) async throws {
    guard let journal = PilotJournal.current else { return try await performStep(step, in: frame) }
    let name: String
    switch step {
    case .type, .typeFinal, .fill: name = "填写（正文已隐藏）"
    default: name = (try? step.describe(frame)) ?? "操作"
    }
    let start = ContinuousClock.now
    journal.event("尝试执行", name)
    do {
      try await performStep(step, in: frame)
      journal.event("动作返回", String(describing: start.duration(to: .now)))
    } catch {
      journal.event("动作中止", (error as? Reobserve)?.reason ?? (error as? LabError)?.message ?? "已停止")
      throw error
    }
  }
  private func performStep(_ step: DesktopStep, in frame: PilotFrame) async throws {
    // Live and direct callers can enter without DesktopLoop.dispatch.
    if PilotClickProbe.shared.enabled { try await previewIfClick(step, in:frame) }
    guard frame.window == driver.ref else { throw Reobserve(reason: "操作来自旧窗口，重新读取") }
    if frame.isDialog { return try await pressDialog(step, in: frame) }
    guard dialog == nil, driver.dialog() == nil else { throw Reobserve(reason: "出现新弹窗，请重新观察") }
    if try refreshGeometry() { throw Reobserve(reason: "窗口位置或大小变化") }
    try ready()
    _ = try step.describe(frame)
    if let focus = search {
      try checkSearch(focus)
      switch step {
      case .type(let text):
        try await enterSearch(text, focus: focus)
        return
      case .key("return"), .point, .click:
        guard focus.query != nil else {
          throw Reobserve(reason: PilotFrame.SearchState.focused.prompt)
        }
      case .key("escape"): break
      default: throw Reobserve(reason: "先完成当前搜索，不能使用其他按键。")
      }
      search = nil
    }
    transition = nil
    switch step {
    case .layout(let layout):
      let next = try await driver.arrange(layout)
      driver = try WindowDriver(next)
      let bar = CGPoint(x: next.box.midX, y: next.box.minY + min(16, next.box.height / 2))
      try await cursor.move(AX.screen(bar))
      menuRoot = nil
    case .key(let name):
      try ready()
      if name == "escape" && menuRoot != nil {
        menuRoot = nil
        return
      }
      if name == "return" || name == "space" { beginNavigation() }
      try driver.navigationKey(name)
      transition?.input = Self.activity()
    case .click(let id):
      if let anchor = visualTargets[id] {
        guard try frame.item(id).label == anchor.title else { throw Reobserve(reason: "文字位置已变化") }
        try await perform(.point(anchor.x, anchor.y), in: frame)
        return
      }
      if let menu = menus[id] {
        let item = try frame.item(id)
        if item.role == "menuGroup" {
          guard let sub = (AX.attr(menu, kAXChildrenAttribute) as? [AXUIElement])?.first else {
            throw Reobserve(reason: "菜单变化")
          }
          menuRoot = sub
          return
        }
        try ready()
        beginNavigation()
        guard AX.name(menu) == item.label, AX.attr(menu, kAXEnabledAttribute) as? Bool == true,
          AXUIElementPerformAction(menu, kAXPressAction as CFString) == .success
        else { throw LabError("菜单未接受操作。") }
        menuRoot = nil
        return
      }
      menuRoot = nil
      guard let node = nodes[id] else { throw LabError("控件不可点击。") }
      let p = CGPoint(x: node.rect.midX, y: node.rect.midY)
      try await click(p, expected: node)
    case .drag(let x, let y, let a, let b):
      guard frame.image != nil, frame.window == driver.ref, menuRoot == nil else {
        throw LabError("拖动目标已变化")
      }
      let box = driver.ref.box
      let from = try WindowRef.point("[\(x),\(y)]", in: box)
      let to = try WindowRef.point("[\(a),\(b)]", in: box)
      try await driver.drag(from, to)
    case .point(let x, let y):
      guard frame.image != nil else { throw LabError("没有图像。") }
      let p = try WindowRef.point(x, y, in: driver.ref.box)
      let box = driver.ref.box
      var toolbarSearch = false
      if !searchWritten, SearchField.requested(searchGoal), let image = frame.image,
        let input = try await SearchField.toolbar(image)
      {
        let dx = p.x - (box.minX + input.x * box.width)
        toolbarSearch =
          (-8...min(140, box.width * 0.14)).contains(dx)
          && abs(p.y - box.minY - input.y * box.height) < 13
      }
      try await click(p, toolbarSearch: toolbarSearch, original: frame.image)
    case .fill(let id, let value):
      guard let node = nodes[id], try frame.item(id).isFormEditor,
        try frame.item(id).label == node.name,
        AX.isEditor(node.obj), !AX.secure(node.obj), Self.title(node.obj) == node.name,
        (AX.attr(node.obj, kAXValueAttribute) as? String) == "",
        try PilotAX.frame(node.obj, limit: 32768) == node.rect,
        let hit = try? driver.hit(CGPoint(x: node.rect.midX, y: node.rect.midY)),
        CFEqual(hit, node.obj) || Self.belongs(hit, to: node.obj)
      else { throw Reobserve(reason: "字段非空、被遮挡或已变化，不覆盖内容") }
      _ = AXUIElementSetAttributeValue(node.obj, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      for _ in 0..<5 {
        try await Task.sleep(for: .milliseconds(40))
        try ready()
        guard let field = try driver.focusedEditor(), CFEqual(node.obj, field) else { continue }
        guard !AX.secure(field), Self.title(field) == node.name,
          (AX.attr(field, kAXValueAttribute) as? String) == "", AX.caret(field) == 0
        else { throw Reobserve(reason: "字段内容已变化，不覆盖内容") }
        lastEntry = (field, value, 0)
        try await driver.type(value, into: field)
        return
      }
      throw Reobserve(reason: "无法确认指定字段的焦点，未写入")
    case .type(let text):
      if try await replaceNativeSearch(text) { return }
      let field = try await inputTarget(in: frame)
      if let (prior, value, _) = lastEntry, CFEqual(prior, field), text == value {
        throw LabError("这段文字已输入，已阻止重复输入。")
      }
      if let rect = try? PilotAX.frame(field, limit: 32768), driver.ref.box.contains(rect),
        !rect.isEmpty
      {
        // Point at the actual editor without moving the hardware mouse.
        let target = CGPoint(
          x: rect.minX + min(20, rect.width / 2), y: rect.minY + min(18, rect.height / 2))
        try await cursor.move(AX.screen(target))
      }
      try ready()
      guard CFEqual(field, try driver.field()) else { throw LabError("输入焦点已变化。") }
      lastEntry = (field, text, AX.caret(field))
      try await driver.type(text, into: field)
    case .scroll(let delta):
      let p = CGPoint(x: driver.ref.box.midX, y: driver.ref.box.midY)
      try await cursor.move(AX.screen(p))
      try driver.mouse(p, delta: delta)
    case .scrollAt(let x, let y, let percent):
      let p = try WindowRef.point("[\(x),\(y)]", in: driver.ref.box)
      let amount = Int((driver.ref.box.height * CGFloat(percent) / 100).rounded())
      try await cursor.move(AX.screen(p))
      try driver.mouse(p, delta: amount)
    default: throw LabError("不是可执行的步骤。")
    }
  }
  // Native controls must still own the hit. For visual targets compare the
  // actual row as well as the icon: scrolling can replace the item under it.
  private func click(_ point: CGPoint, toolbarSearch: Bool = false,
    expected: Node? = nil, original: Data? = nil) async throws {
    try ready()
    _ = try await driver.readyHit(point)
    try await cursor.move(AX.screen(point))
    try ready()
    if let original {
      let box = driver.ref.box
      let fresh = try await driver.snapshot()
      let stable = await Task.detached(priority: .userInitiated) {
        PilotClickPlan.stable(before: original, after: fresh.png, box: box, at: point)
      }.value
      try ready()
      guard stable else { throw Reobserve(reason: "点击前发现目标区域或所在行已变化，未点击。请重新核对目标") }
    }
    let hit = try await driver.readyHit(point)
    if let expected {
      let role = AX.attr(expected.obj, kAXRoleAttribute) as? String
      var current = Self.title(expected.obj, role: role)
      if current.isEmpty && role == "AXCell" { current = Self.headerText(expected.obj) ?? "" }
      guard current == expected.name,
        AX.attr(expected.obj, kAXEnabledAttribute) as? Bool != false,
        let bounds=try? PilotAX.frame(expected.obj,limit:32768),bounds.contains(point),
        CFEqual(hit, expected.obj) || Self.belongs(hit, to: expected.obj)
      else { throw Reobserve(reason: "原控件已移动或被替换，未点击") }
    }
    try Task.checkCancellation()
    beginNavigation()
    try await driver.click(point, hit: hit)
    transition?.input = Self.activity()
    cursor.clicked()
    search = nil
    guard toolbarSearch, !IsSecureEventInputEnabled(), !searchWritten,
      let role = AX.attr(hit, kAXRoleAttribute) as? String,
      ["AXWindow", "AXGroup", "AXWebArea", "AXScrollArea"].contains(role),
      AX.element(driver.root, kAXFocusedUIElementAttribute) == nil
    else { return }
    let focus = SearchFocus(
      point: point, hit: hit, window: driver.ref, time: .now, input: Self.activity())
    try checkSearch(focus)
    search = focus
    PilotEvent.log("search.focused")
  }
  static func belongs(_ obj: AXUIElement, to parent: AXUIElement) -> Bool {
    var node = obj
    for _ in 0..<5 {
      guard let next = AX.element(node, kAXParentAttribute) else { return false }
      if CFEqual(next, parent) { return true }
      node = next
    }
    return false
  }
}
