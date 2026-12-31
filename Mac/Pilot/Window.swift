import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

struct WindowRef: Identifiable, Equatable {
  let id: CGWindowID
  let pid: pid_t
  let box: CGRect
  let name: String
  let bundle: String
  var label: String { "\(name) · \(id)" }
  static func supported(_ id: String) -> Bool {
    ![
      "password", "keychain", "securityagent", "systempreferences", "terminal", "iterm",
      "wallet", "bitwarden", "keepass", "1password",
    ].contains(where: id.lowercased().contains)
  }
  static func list(includingProtected: Bool = false) -> [Self] {
    let rows =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return rows.compactMap { row in
      guard row[kCGWindowLayer as String] as? Int == 0,
        let pid = row[kCGWindowOwnerPID as String] as? pid_t,
        pid != ProcessInfo.processInfo.processIdentifier,
        let id = row[kCGWindowNumber as String] as? CGWindowID,
        let raw = row[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: raw),
        rect.width > 110, rect.height > 80, let app = NSRunningApplication(processIdentifier: pid),
        app.activationPolicy == .regular, let name = app.localizedName,
        let bundle = app.bundleIdentifier,
        includingProtected || Self.supported(bundle)
      else { return nil }
      return Self(id: id, pid: pid, box: rect, name: name, bundle: bundle)
    }
  }
  // Include minimized windows and other Spaces so surfacing an old document
  // cannot be mistaken for a newly created window.
  func windowIDs() -> Set<CGWindowID>? {
    guard
      let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]]
    else { return nil }
    let ids = Set(
      rows.compactMap { row -> CGWindowID? in
        guard row[kCGWindowOwnerPID as String] as? pid_t == pid else { return nil }
        return row[kCGWindowNumber as String] as? CGWindowID
      })
    return ids.contains(id) ? ids : nil
  }
  // Follow only a window that did not exist immediately before our
  // navigation in this very process. Never jump to another open document.
  // New windows can appear after the first render or while a model is thinking.
  // A delayed handoff needs an uninterrupted input epoch; a return also needs
  // the previously verified parent and evidence that the child disappeared.
  func follows(_ next: Self, existing: Set<CGWindowID>, elapsed: Duration,
    uninterrupted: Bool, parent: Self?, childGone: Bool) -> Bool {
    guard uninterrupted, elapsed >= .zero, elapsed < .seconds(8), next.pid == pid,
      next.bundle == bundle, next.id != id, Self.supported(bundle) else { return false }
    if existing.contains(next.id) { return childGone && parent?.sameWindow(as: next) == true }
    return true
  }
  func sameWindow(as other: Self) -> Bool {
    id == other.id && pid == other.pid && bundle == other.bundle
  }
  func unchanged() -> Bool { Self.list().contains(self) }
  static func point(_ raw: String, in bounds: CGRect) throws -> CGPoint {
    guard raw.utf8.count < 100,
      let pair = try? JSONDecoder().decode([Int].self, from: Data(raw.utf8)), pair.count == 2
    else { throw LabError("模型未能定位目标。没有执行点击。") }
    return try point(pair[0], pair[1], in: bounds)
  }
  static func point(_ x: Int, _ y: Int, in bounds: CGRect) throws -> CGPoint {
    guard (1...999).contains(x), (1...999).contains(y) else {
      throw LabError("模型未能定位目标。没有执行点击。")
    }
    return CGPoint(
      x: bounds.minX + CGFloat(x) * bounds.width / 1000,
      y: bounds.minY + CGFloat(y) * bounds.height / 1000)
  }
}

@MainActor final class WindowDriver {
  let ref: WindowRef
  let app: NSRunningApplication
  let root: AXUIElement
  let window: AXUIElement
  typealias AX = PilotAX
  static func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? { AX.attr(e, key) }
  static func element(_ e: AXUIElement, _ key: String) -> AXUIElement? {
    guard let obj = attr(e, key), CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
    return (obj as! AXUIElement)
  }
  static func name(_ e: AXUIElement) -> String {
    for k in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
      if let s = attr(e, k) as? String, !s.isEmpty { return s }
    }
    return ""
  }
  // WindowServer may publish a splash window before the accessibility
  // hierarchy exists. Require stable geometry and focus before the first read.
  static func launched(from first: WindowRef) async throws -> WindowDriver {
    guard let app = NSRunningApplication(processIdentifier: first.pid),
      app.bundleIdentifier == first.bundle
    else { throw LabError("目标应用已变化。") }
    let start = ContinuousClock.now
    var observed: WindowRef?
    var hadFocus = false
    repeat {
      try Task.checkCancellation()
      guard !app.isTerminated, !hadFocus || app.isActive else { throw LabError("目标应用已切换。") }
      hadFocus = hadFocus || app.isActive
      let candidate = WindowRef.list().first { $0.pid == first.pid && $0.bundle == first.bundle }
      if let candidate, candidate == observed, app.isActive,
        let driver = try? WindowDriver(candidate), driver.valid()
      {
        return driver
      }
      observed = candidate
      try await Task.sleep(for: .milliseconds(75))
    } while start.duration(to: .now) < .seconds(2)
    throw LabError("应用已打开，暂时未找到稳定的前台窗口。")
  }
  init(_ ref: WindowRef) throws {
    guard AXIsProcessTrusted() else { throw LabError("外部窗口需要辅助功能权限。点「辅助功能」后在系统设置中授权。") }
    guard ref.unchanged(), let app = NSRunningApplication(processIdentifier: ref.pid),
      app.bundleIdentifier == ref.bundle
    else { throw LabError("窗口已变化，请重新选择。") }
    self.app = app
    let root = AXUIElementCreateApplication(ref.pid)
    AXUIElementSetMessagingTimeout(root, 0.2)
    self.root = root
    let wins = Self.attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
    // WindowServer can expose an attached sheet as its own topmost
    // window. Keep the actual document as the binding in that case.
    let matches = wins.filter { (try? AX.frame($0, limit: 32768)) == ref.box }
    let parents = matches.isEmpty || matches.contains(where: { Self.attr($0, kAXRoleAttribute) as? String == "AXSheet" })
      ? wins.filter { parent in
        Self.sheets(parent).contains { (try? AX.frame($0, limit: 32768)) == ref.box }
      } : []
    if parents.count == 1, let parent = parents.first,
      let rect = try? AX.frame(parent, limit: 32768) {
      let owners = WindowRef.list().filter { $0.pid == ref.pid && $0.box == rect }
      if owners.count == 1, let owner = owners.first {
        self.ref = owner
        window = parent
        return
      }
    }
    self.ref = ref
    guard matches.count == 1, let win = matches.first else {
      throw LabError("未能唯一匹配窗口，请分开重叠的窗口或重新选择。")
    }
    window = win
  }
  static func sheets(_ parent: AXUIElement) -> [AXUIElement] {
    if let value = attr(parent, "AXSheets") as? [AXUIElement] { return value }
    let children = attr(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return children.prefix(32).filter { attr($0, kAXRoleAttribute) as? String == "AXSheet" }
  }

  // Only allow an explicit AX relationship to this document, never a
  // similarly named, overlapping or cross-process panel.
  func dialog() -> AXUIElement? {
    guard app.isActive, !app.isTerminated, WindowRef.supported(ref.bundle),
      let focused = Self.element(root, kAXFocusedWindowAttribute) else { return nil }
    let sheets = Self.sheets(window)
    let dialog: AXUIElement
    if sheets.count == 1, let sheet = sheets.first {
      dialog = sheet
    } else if sheets.isEmpty, Self.attr(window, "AXModal") as? Bool == true,
      Self.attr(window, kAXSubroleAttribute) as? String == "AXDialog" {
      dialog = window
    } else { return nil }
    var pid: pid_t = 0
    guard CFEqual(focused, window) || CFEqual(focused, dialog),
      AXUIElementGetPid(dialog, &pid) == .success, pid == ref.pid,
      let rect = try? AX.frame(dialog, limit: 32768),
      let first = WindowRef.list(includingProtected: true).first(where: { $0.pid == ref.pid }),
      first == ref || first.box == rect, ref.unchanged()
    else { return nil }
    return dialog
  }

  // Only realtime surfaces may use the single-window fallback. On some
  // accessibility tree rebuilds AXFocusedWindow is briefly unavailable.
  var realtimeBinding=false
  // A background accessory can own activation while its parent owns the front window.
  static func companionOwner(_ front:NSRunningApplication)->WindowRef? {
    guard front.activationPolicy == .accessory,let helper=front.bundleIdentifier,
          let top=WindowRef.list(includingProtected:true).first,WindowRef.supported(top.bundle),
          helper.hasPrefix(top.bundle+"."), top.pid != front.processIdentifier else{return nil}
    let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],0) as? [[String:Any]] ?? []
    guard let first=rows.first(where:{$0[kCGWindowLayer as String] as? Int == 0}),
          first[kCGWindowNumber as String] as? CGWindowID == top.id else{return nil}
    return top
  }
  var companionActive:Bool {
    guard realtimeBinding,let front=NSWorkspace.shared.frontmostApplication else{return false}
    return Self.companionOwner(front)==ref
  }
  func prepareLiveInput() async throws {
    guard !app.isActive,companionActive else{return}
    try Task.checkCancellation()
    _ = app.activate(options:[])
    for _ in 0..<10 where !app.isActive {try await Task.sleep(for:.milliseconds(30))}
    guard app.isActive, valid() else {throw Reobserve(reason:"前台正在切换，请观察新图。")}
  }
  func valid() -> Bool {
    if realtimeBinding, app.isActive, !app.isTerminated, Self.sheets(window).isEmpty,
       (try? AX.frame(window,limit:32768)) == ref.box,
       Self.element(root,kAXFocusedWindowAttribute) == nil,
       WindowRef.list().filter({$0.pid == ref.pid}) == [ref],
       let wins=Self.attr(root,kAXWindowsAttribute) as? [AXUIElement],
       wins.count==1,CFEqual(wins[0],window) {return true}
    return !app.isTerminated && (app.isActive || companionActive) && (try? AX.frame(window, limit: 32768)) == ref.box
      && Self.element(root, kAXFocusedWindowAttribute).map { CFEqual($0, window) } == true
      && Self.sheets(window).isEmpty
      && WindowRef.list().first(where: { $0.pid == ref.pid }) == ref
  }
  func activate() async throws {
    try Task.checkCancellation()
    guard ref.unchanged(), !app.isTerminated else { throw LabError("窗口已经变化，请重新选择。") }
    if valid() || dialog() != nil { return }
    NSApp.yieldActivation(to: app)
    app.activate(options: [])
    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    for _ in 0..<12 {
      try await Task.sleep(for: .milliseconds(30))
      if valid() || dialog() != nil { return }
    }
    throw LabError("无法锁定所选窗口。请关闭弹窗并重试。")
  }
  static func isEditor(_ e: AXUIElement) -> Bool {
    guard !secure(e), let role = attr(e, kAXRoleAttribute) as? String,
      attr(e, kAXEnabledAttribute) as? Bool != false,
      attr(e, "AXEditable") as? Bool != false
    else { return false }
    return ["AXTextField", "AXTextArea", "AXComboBox"].contains(role)
      || (["AXGroup", "AXWebArea"].contains(role) && attr(e, "AXEditable") as? Bool == true)
  }

  func focusedEditor() throws -> AXUIElement? {
    guard valid() else { throw LabError("窗口已切换，已暂停输入。") }
    guard let f = Self.element(root, kAXFocusedUIElementAttribute) else { return nil }
    if Self.secure(f) { throw LabError("这是受保护的输入框，请手动填写。") }
    guard Self.isEditor(f) else { return nil }
    guard let parent = Self.element(f, kAXWindowAttribute), CFEqual(parent, window) else {
      throw LabError("无法核对输入框所在的窗口，已暂停输入。")
    }
    if let selection = Self.attr(f, kAXSelectedTextRangeAttribute),
      CFGetTypeID(selection) == AXValueGetTypeID()
    {
      var range = CFRange()
      guard AXValueGetValue(selection as! AXValue, .cfRange, &range), range.location >= 0 else {
        throw LabError("应用没有提供有效的输入位置。")
      }
      guard range.length == 0 else { throw LabError("有文字被选中，已暂停以免覆盖。") }
    } else {
      // Some editors expose the selection as text instead of a range.
      guard let selected = Self.attr(f, kAXSelectedTextAttribute) as? String else {
        throw LabError("这个编辑器没有提供光标位置，无法安全输入。")
      }
      guard selected.isEmpty else { throw LabError("有文字被选中，已暂停以免覆盖。") }
    }
    return f
  }
  func field() throws -> AXUIElement {
    guard let field = try focusedEditor() else { throw LabError("还没有找到可以输入的位置。") }
    return field
  }
  static func secure(_ e: AXUIElement) -> Bool {
    let sub = attr(e, kAXSubroleAttribute) as? String ?? ""
    return sub.localizedCaseInsensitiveContains("secure")
      || attr(e, "AXProtectedContent") as? Bool == true
  }
  func locate(_ label: String) async throws -> CGPoint? {
    let limit = ContinuousClock.now.advanced(by: .seconds(1))
    var queue = [window]
    var index = 0
    var matches = [CGPoint]()
    while index < queue.count && index < 650 && ContinuousClock.now < limit {
      let obj = queue[index]
      index += 1
      if index % 16 == 0 {
        await Task.yield()
        try Task.checkCancellation()
      }
      if Self.secure(obj) { continue }
      if let r = Self.attr(obj, kAXRoleAttribute) as? String,
        [
          "AXButton", "AXCheckBox", "AXTextField", "AXRadioButton", "AXLink", "AXMenuButton",
          "AXPopUpButton", "AXStaticText", "AXTab",
        ].contains(r)
      {
        var title = Self.name(obj)
        if title.isEmpty && r == "AXStaticText" {
          title = Self.attr(obj, kAXValueAttribute) as? String ?? ""
        }
        if Command.trim(title).caseInsensitiveCompare(label) == .orderedSame,
          let rect = try? AX.frame(obj)
        {
          let p = CGPoint(x: rect.midX, y: rect.midY)
          if ref.box.contains(p) && !matches.contains(p) { matches.append(p) }
        }
      }
      if let children = Self.attr(obj, kAXChildrenAttribute) as? [AXUIElement] {
        queue.append(contentsOf: children.prefix(700))
      }
    }
    guard matches.count <= 1 else { throw LabError("有多个同名控件，已停止。请改用看图定位。") }
    return index == queue.count ? matches.first : nil
  }
  // Ignore only our own pass-through panels. Never click through another
  // app, an interactive Host window, a sheet, or a different document.
  static func topTarget(first: Int, belowPassive: (Int) -> Int?) -> Int {
    var current = first
    var skipped = Set<Int>()
    while current > 0, skipped.count < 8, skipped.insert(current).inserted {
      guard let next = belowPassive(current) else { return current }
      current = next
    }
    return 0
  }
  func exposed(_ p: CGPoint) -> Bool { visibleWindow(at: p) == Int(ref.id) }

  func dialogExposed(at point: CGPoint, bounds: CGRect) -> Bool {
    let top = visibleWindow(at: point)
    if top == Int(ref.id) { return true }
    // A sheet may be above layer zero. Verify this single window rather
    // than broadening the app's normal list of controllable documents.
    guard let number = CGWindowID(exactly: top), number != 0,
      let rows = CGWindowListCopyWindowInfo([.optionIncludingWindow], number) as? [[String: Any]],
      let item = rows.first, item[kCGWindowOwnerPID as String] as? pid_t == ref.pid,
      item[kCGWindowNumber as String] as? CGWindowID == number,
      let raw = item[kCGWindowBounds as String] as? NSDictionary,
      let rect = CGRect(dictionaryRepresentation: raw)
    else { return false }
    return rect == bounds
  }

  func visibleWindow(at p: CGPoint) -> Int {
    let point = Self.screen(p)
    let top = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
    return Self.topTarget(first: top) { number in
      guard let panel = NSApp.window(withWindowNumber: number), panel.ignoresMouseEvents
      else { return nil }
      return NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: number)
    }
  }
  func hit(_ p: CGPoint) throws -> AXUIElement {
    guard valid() else { throw LabError("目标窗口已切换，请回到刚才的窗口。") }
    guard ref.box.insetBy(dx: 2, dy: 2).contains(p) else {
      throw Reobserve(reason: "位置在窗口边缘，请改选控件内部。")
    }
    guard exposed(p) else { throw Reobserve(reason: "目标位置被其他窗口覆盖。") }
    // Ask the verified foreground app directly. A system-wide AX lookup
    // can hit our own transparent cursor even when mouse events pass through.
    var value: AXUIElement?
    let status = AXUIElementCopyElementAtPosition(root, Float(p.x), Float(p.y), &value)
    guard status == .success, let obj = value else {
      throw Reobserve(reason: "应用暂时未返回该位置的控件。")
    }
    guard !Self.secure(obj) else { throw LabError("不能操作受保护的输入框。") }
    guard Self.attr(obj, kAXEnabledAttribute) as? Bool != false else {
      throw Reobserve(reason: "该控件尚未启用，请等待或选择其他入口。")
    }
    // Web views sometimes omit AXWindow on a leaf but expose it on a parent.
    var node = obj
    for _ in 0..<12 {
      if CFEqual(node, window) { return obj }
      if Self.secure(node) { throw LabError("不能操作受保护的输入框。") }
      if let owner = Self.element(node, kAXWindowAttribute) {
        if CFEqual(owner, window) { return obj }
        break
      }
      guard let parent = Self.element(node, kAXParentAttribute), !CFEqual(parent, node) else {
        break
      }
      node = parent
    }
    throw Reobserve(reason: "控件所属窗口尚未确定。")
  }
  // Retry only before mouse-down. A delivered press must never be repeated.
  func readyHit(_ p: CGPoint) async throws -> AXUIElement {
    for delay in [45, 105] {
      try Task.checkCancellation()
      do { return try hit(p) } catch is Reobserve {
        try await Task.sleep(for: .milliseconds(delay))
      }
    }
    try Task.checkCancellation()
    return try hit(p)
  }
  private var doubleBuffer = false
  // Cache window metadata, never a pre-release image or a previous AX map.
  private var captureSource: (SCWindow, ContinuousClock.Instant)?
  private func source() async throws -> SCWindow {
    if let (window, time) = captureSource, time.duration(to: .now) < .seconds(1),
      window.frame == ref.box, window.windowID == ref.id, window.owningApplication?.processID == ref.pid {
      return window
    }
    let windows = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows
    try Task.checkCancellation()
    guard let window = windows.first(where: {
      $0.windowID == ref.id && $0.owningApplication?.processID == ref.pid && $0.frame == ref.box
    }), valid() else { throw LabError("无法读取目标窗口。") }
    captureSource = (window, .now)
    return window
  }
  func prepareCapture() async {
    guard !Task.isCancelled, CGPreflightScreenCaptureAccess(), valid() else { return }
    _ = try? await source()
  }
  func capture() async throws -> Data { try await snapshot().png }
  func snapshot(retry: Bool = true) async throws -> PilotSnapshot {
    guard valid() else { throw LabError("窗口已改变。") }
    if let f = Self.element(root, kAXFocusedUIElementAttribute), Self.secure(f) {
      throw LabError("请离开密码框。")
    }
    let w = try await source()
    try Task.checkCancellation()
    let config = SCStreamConfiguration()
    let filter = SCContentFilter(desktopIndependentWindow: w)
    let ratio = min(CGFloat(filter.pointPixelScale), 1.5, 1280 / max(ref.box.width, ref.box.height))
    config.scalesToFit = true
    config.captureResolution = .best
    config.ignoreGlobalClipSingleWindow = true
    let scale = doubleBuffer ? 2 : 1
    config.width = Int(ref.box.width * ratio) * scale
    config.height = Int(ref.box.height * ratio) * scale
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    let stamp = PilotSnapshot.Stamp()
    let raw: CGImage
    do {
      raw = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    } catch {
      captureSource = nil
      try Task.checkCancellation()
      guard retry, valid() else { throw error }
      return try await snapshot(retry: false)
    }
    try Task.checkCancellation()
    if let f = Self.element(root, kAXFocusedUIElementAttribute), Self.secure(f) {
      throw LabError("请离开密码框。")
    }
    let img = Self.contentImage(raw)
    let cropped = img.width < raw.width
    if cropped != doubleBuffer {
      doubleBuffer = cropped
      if retry { return try await snapshot(retry: false) }
    }
    guard valid(),
      let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    else { throw LabError("无法生成窗口预览。") }
    return PilotSnapshot(png: png, stamp: stamp)
  }
  // A display scale transition can leave a 1x surface anchored in the
  // bottom left of a 2x buffer. Only remove proven transparent padding,
  // never a solid margin or part of a normal application window.
  static func contentImage(_ image: CGImage) -> CGImage {
    let w = image.width
    let h = image.height
    guard w >= 160, h >= 120 else { return image }
    var rgba = [UInt8](repeating: 0, count: 64 * 64 * 4)
    let ok = rgba.withUnsafeMutableBytes { data -> Bool in
      guard
        let ctx = CGContext(
          data: data.baseAddress, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      ctx.interpolationQuality = .none
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
      return true
    }
    guard ok else { return image }
    let grid = (0..<(64 * 64)).map { rgba[$0 * 4 + 3] }
    guard grid[48 * 64 + 16] > 240, grid[16 * 64 + 16] < 8, grid[48 * 64 + 48] < 8 else {
      return image
    }
    var outside = 0
    for y in 0..<64 {
      for x in 0..<64 {
        if y < 31 || x > 32 {
          if grid[y * 64 + x] > 8 { outside += 1 }
        } else if (35...60).contains(y) && (3...28).contains(x) && grid[y * 64 + x] < 235 {
          return image
        }
      }
    }
    guard outside < 20 else { return image }
    return image.cropping(to: CGRect(x: 0, y: h / 2, width: w / 2, height: h - h / 2)) ?? image
  }
  static func screen(_ point: CGPoint) -> CGPoint {
    CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - point.y)
  }
  static func wheel(at p: CGPoint, delta: Int) throws -> CGEvent {
    guard let value = Int32(exactly: delta), value != 0,
      let event = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
        wheel1: value, wheel2: 0, wheel3: 0)
    else { throw LabError("无法生成滚动事件。") }
    event.location = p
    event.flags = []
    return event
  }
  // A drawn surface may not expose any controls. Dispatch a complete
  // pointer sequence at the unobscured front window in Quartz coordinates.
  // The overlay animation alone never changes a web view's hover target.
  func click(_ p: CGPoint, hit element: AXUIElement) async throws {
    // Last guard for local pointer paths without a model action.
    if PilotClickProbe.shared.enabled {
      try await PilotClickProbe.shared.preview(.local(p, source: "本机定位"), driver: self)
    }
    let role = Self.attr(element, kAXRoleAttribute) as? String ?? ""
    guard ["AXWindow", "AXGroup", "AXScrollArea", "AXWebArea", "AXUnknown"].contains(role) else {
      try mouse(p)
      PilotEvent.log("click.native")
      return
    }
    func event(_ kind: CGEventType) throws -> CGEvent {
      guard
        let event = CGEvent(
          mouseEventSource: nil, mouseType: kind, mouseCursorPosition: p, mouseButton: .left)
      else { throw LabError("无法生成鼠标事件。") }
      event.flags = []
      event.setIntegerValueField(.mouseEventClickState, value: kind == .mouseMoved ? 0 : 1)
      return event
    }
    let move = try event(.mouseMoved)
    let down = try event(.leftMouseDown)
    let up = try event(.leftMouseUp)
    // Only restore a stationary pointer. Do not undo physical mouse movement.
    let origin = CGEvent(source: nil)?.location
    guard exposed(p)
    else { throw Reobserve(reason: "目标位置被其他窗口覆盖。") }
    move.post(tap: .cghidEventTap)
    defer {
      if let origin, let current = CGEvent(source: nil)?.location, abs(current.x - p.x) < 2,
        abs(current.y - p.y) < 2, NSEvent.pressedMouseButtons == 0
      {
        CGWarpMouseCursorPosition(origin)
      }
    }
    try await Task.sleep(for: .milliseconds(22))
    try Task.checkCancellation()
    guard valid(), ref.unchanged(), NSEvent.pressedMouseButtons == 0 else {
      throw LabError("窗口已切换，已取消点击。")
    }
    _ = try hit(p)
    down.timestamp = DispatchTime.now().uptimeNanoseconds
    guard exposed(p),
      CGEventSource.flagsState(.hidSystemState).intersection([
        .maskCommand, .maskShift, .maskAlternate, .maskControl,
      ]).isEmpty
    else { throw LabError("目标已切换，未点击。") }
    down.post(tap: .cghidEventTap)
    // Always pair an already dispatched down, including cancellation.
    try? await Task.sleep(for: .milliseconds(35))
    up.timestamp = DispatchTime.now().uptimeNanoseconds
    up.post(tap: .cghidEventTap)
    PilotJournal.current?.clicked(p, driver: self)
    PilotEvent.log("click.surface")
    try Task.checkCancellation()
  }
  // The model owns the hit point. Check window ownership, never infer an AX control.
  func livePointer(_ point:CGPoint,verb:String) async throws {
    func validate() throws {
      try Task.checkCancellation()
      guard valid(),ref.box.contains(point),exposed(point),!IsSecureEventInputEnabled(),
        NSEvent.pressedMouseButtons==0,
        CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty
      else {throw Reobserve(reason:"画面或输入状态已变化，请参考新图。")}
    }
    let right=verb=="right"
    func event(_ type:CGEventType,_ count:Int) throws -> CGEvent {
      guard let e=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:point,mouseButton:right ? .right:.left)
      else {throw LabError("未能创建鼠标事件")}
      e.flags=[]
      e.setIntegerValueField(.mouseEventClickState,value:Int64(count))
      return e
    }
    try validate()
    try event(.mouseMoved,0).post(tap:.cghidEventTap)
    if verb=="move" {return}
    for count in 1...(verb=="double" ? 2:1) {
      try await Task.sleep(for:.milliseconds(count==1 ? 25:55))
      try validate()
      let up=try event(right ? .rightMouseUp:.leftMouseUp,count)
      try event(right ? .rightMouseDown:.leftMouseDown,count).post(tap:.cghidEventTap)
      try? await Task.sleep(for:.milliseconds(28))
      up.timestamp=DispatchTime.now().uptimeNanoseconds
      up.post(tap:.cghidEventTap)
    }
    try Task.checkCancellation()
  }
  func drag(_ start: CGPoint, _ end: CGPoint) async throws {
    func validate(_ point: CGPoint) throws {
      try Task.checkCancellation()
      guard valid(), ref.unchanged(), exposed(point), !IsSecureEventInputEnabled(),
        CGEventSource.flagsState(.hidSystemState).intersection([
          .maskCommand, .maskControl, .maskAlternate, .maskShift,
        ]).isEmpty
      else { throw LabError("窗口或输入状态变化，已中止拖动") }
    }
    func event(_ kind: CGEventType, _ point: CGPoint) throws -> CGEvent {
      guard
        let e = CGEvent(
          mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)
      else { throw LabError("无法生成拖动事件") }
      e.flags = []
      e.setIntegerValueField(.mouseEventClickState, value: 1)
      return e
    }
    _ = try hit(start)
    _ = try hit(end)
    let up = try event(.leftMouseUp, start)
    try validate(start)
    guard NSEvent.pressedMouseButtons == 0, hypot(end.x - start.x, end.y - start.y) > 5 else {
      throw LabError("请松开鼠标或调整拖动范围")
    }
    try event(.leftMouseDown, start).post(tap: .cghidEventTap)
    defer {
      up.timestamp = DispatchTime.now().uptimeNanoseconds
      up.post(tap: .cghidEventTap)
    }
    for step in 1...16 {
      try await Task.sleep(for: .milliseconds(15))
      let t = CGFloat(step) / 16
      let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
      try validate(p)
      try event(.leftMouseDragged, p).post(tap: .cghidEventTap)
      up.location = p
    }
  }
  func selectSearchText() throws {
    try Task.checkCancellation()
    guard valid(), !IsSecureEventInputEnabled(), NSEvent.pressedMouseButtons == 0,
      CGEventSource.flagsState(.hidSystemState).intersection([
        .maskCommand, .maskAlternate, .maskControl, .maskShift,
      ]).isEmpty,
      let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
    else { throw LabError("无法选中原搜索词。") }
    for e in [down, up] {
      e.flags = [.maskCommand]
      e.postToPid(ref.pid)
    }
  }
  func mouse(_ p: CGPoint, delta: Int = 0) throws {
    if delta != 0 {
      guard valid(), ref.box.contains(p), ref.unchanged() else {
        throw LabError("滚动区域已改变，已停止。")
      }
      _ = try hit(p)
      try Task.checkCancellation()
      try Self.wheel(at: p, delta: delta).postToPid(ref.pid)
      return
    }
    let relative = Self.screen(CGPoint(x: p.x - ref.box.minX, y: p.y - ref.box.minY))
    // Same window-relative coordinates as Mac/Desktop.swift. Do not warp the user's mouse.
    func make(_ kind: NSEvent.EventType) throws -> CGEvent {
      guard
        let e = NSEvent.mouseEvent(
          with: kind, location: relative, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(ref.id), context: nil,
          eventNumber: 0, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0)?.cgEvent?.copy()
      else { throw LabError("生成窗口鼠标事件失败。") }
      e.flags = []
      return e
    }
    let down = try make(.leftMouseDown)
    let up = try make(.leftMouseUp)
    down.postToPid(ref.pid)
    up.postToPid(ref.pid)
    PilotJournal.current?.clicked(p, driver: self)
  }
  static func caret(_ field: AXUIElement) -> Int? {
    guard let raw = attr(field, kAXSelectedTextRangeAttribute),
      CFGetTypeID(raw) == AXValueGetTypeID()
    else { return nil }
    var range = CFRange()
    guard AXValueGetValue(raw as! AXValue, .cfRange, &range), range.location >= 0, range.length == 0
    else { return nil }
    return range.location
  }
  // Compare just the inserted span locally. Never include editor contents in
  // a model request for this check, and never replay an uncertain write.
  func hasInsertion(_ text: String, in field: AXUIElement, at start: Int) -> Bool {
    guard start >= 0, start <= Int.max - text.utf16.count, let current = try? self.field(),
      CFEqual(current, field), Self.caret(field) == start + text.utf16.count
    else { return false }
    var span = CFRange(location: start, length: text.utf16.count)
    guard let range = AXValueCreate(.cfRange, &span) else { return false }
    var result: CFTypeRef?
    if AXUIElementCopyParameterizedAttributeValue(
      field, kAXStringForRangeParameterizedAttribute as CFString, range, &result) == .success,
      let inserted = result as? String
    {
      return inserted == text
    }
    guard let content = Self.attr(field, kAXValueAttribute) as? String else { return false }
    return Self.matchesInsertion(text, at: start, in: content)
  }
  static func matchesInsertion(_ text: String, at start: Int, in content: String) -> Bool {
    let n = text.utf16.count
    guard start >= 0, !text.isEmpty, start <= content.utf16.count - n,
      let range = Range(NSRange(location: start, length: n), in: content)
    else { return false }
    return content[range] == text
  }
  func type(_ string: String, into field: AXUIElement) async throws {
    let singleLine = Command.allowedTyping(string)
    guard
      singleLine
        || (Command.allowedDocument(string)
          && Self.attr(field, kAXRoleAttribute) as? String == "AXTextArea")
    else { throw LabError("请在支持多行输入的正文区域写入长文本。") }
    var writable = DarwinBoolean(false)
    let attribute = kAXSelectedTextAttribute as CFString
    if Self.caret(field) != nil,
      AXUIElementIsAttributeSettable(field, attribute, &writable) == .success, writable.boolValue
    {
      try Task.checkCancellation()
      guard CFEqual(try self.field(), field), NSEvent.pressedMouseButtons == 0,
        CGEventSource.flagsState(.hidSystemState).intersection([
          .maskCommand, .maskAlternate, .maskControl, .maskShift,
        ]).isEmpty
      else { throw LabError("输入焦点或键盘状态已变化。") }
      // A collapsed selection inserts at the caret without the clipboard.
      let result = AXUIElementSetAttributeValue(field, attribute, string as CFString)
      if result == .success { return }
      guard result == .attributeUnsupported || result == .notImplemented else {
        throw LabError("编辑器未能回报输入结果，请查看内容，未重复写入。")
      }
    }
    guard singleLine else { throw LabError("这个编辑器不支持直接写入整段正文，未发送回车。") }
    try await sendCharacters(string) {
      guard CFEqual(try self.field(), field) else { throw LabError("输入焦点已变化。") }
    }
  }
  func sendCharacters(_ string: String, validate: () throws -> Void) async throws {
    for c in string {
      try Task.checkCancellation()
      try validate()
      guard NSEvent.pressedMouseButtons == 0,
        CGEventSource.flagsState(.hidSystemState).intersection([
          .maskCommand, .maskAlternate, .maskControl, .maskShift,
        ]).isEmpty
      else { throw LabError("焦点或键盘状态改变，已停止输入。") }
      let units = Array(String(c).utf16)
      guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
      else { throw LabError("无法构造键盘事件。") }
      for e in [down, up] {
        e.flags = []
        e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        e.postToPid(ref.pid)
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}

enum PilotEvent {
  static func log(_ event: StaticString) {
    PilotJournal.current?.event("系统事件", String(describing: event))
    guard Bundle.main.bundleIdentifier == "org.example.community.host.pilotdev" else { return }
    FileHandle.standardOutput.write(Data("Pilot event=\(event)\n".utf8))
  }
}

// A local output tool. No model, shell, prompt-supplied path or upload.
struct PilotCapture {
  let window: Bool
  let clipboard: Bool
  static func parse(_ raw: String) -> Self? {
    let text = Spoken.strip(Spoken.clean(raw), ["把","将","给","对","为"])
      .replacingOccurrences(of: " ", with: "")
    guard !Spoken.negated(raw), text.range(of:
      #"^(?:(?:当前|这个|整个|整块|主|全)?(?:窗口|屏幕|桌面|页面)(?:的|上)?|全屏)?(?:截图|截屏|截(?:一)?(?:下|张|个)(?:图|屏)|截取)(?:一下|一张)?(?:(?:当前|这个|整个|整块|主|全)?(?:窗口|屏幕|桌面|页面)(?:截图)?)?[，,]?(?:(?:并|然后)?(?:复制|存|保存|放|拷贝)?(?:在|到|至)?(?:桌面|剪贴板|剪切板)(?:上)?)?$"#,
      options: .regularExpression) != nil, !text.hasSuffix("截取") else { return nil }
    return Self(window: text.contains("窗口") || text.contains("页面"), clipboard: text.contains("剪"))
  }
  @MainActor func save(on screen: NSScreen?, driver: WindowDriver?) async throws -> String {
    guard CGPreflightScreenCaptureAccess(), !IsSecureEventInputEnabled() else {
      throw LabError("请检查屏幕录制授权，并离开受保护的输入框")
    }
    let data: Data
    if window {
      guard let driver, driver.valid(), driver.dialog() == nil else { throw LabError("当前窗口不可用") }
      data = try await driver.snapshot().png
      guard driver.valid() else { throw LabError("窗口已变化，未保存") }
    } else {
      guard let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
        let display = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays.first(where: { $0.displayID == id })
      else { throw LabError("没有找到要截取的显示器") }
      let filter = SCContentFilter(display: display, excludingWindows: [])
      let config = SCStreamConfiguration()
      config.width = Int(CGFloat(display.width) * CGFloat(filter.pointPixelScale))
      config.height = Int(CGFloat(display.height) * CGFloat(filter.pointPixelScale))
      config.showsCursor = false
      let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
      guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
      else { throw LabError("未能生成截图") }
      data = png
    }
    try Task.checkCancellation()
    guard !IsSecureEventInputEnabled() else { throw LabError("已进入受保护输入，未保存截图") }
    if clipboard {
      let board = NSPasteboard.general
      board.clearContents()
      guard board.setData(data, forType: .png) else { throw LabError("未能复制截图") }
      return "截图已复制到剪贴板"
    }
    let desktop = try FileManager.default.url(for: .desktopDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
    let url = try Self.write(data, to: desktop)
    return "截图已保存到桌面 · " + url.lastPathComponent
  }
  static func write(_ data: Data, to folder: URL) throws -> URL {
    let url = folder.appendingPathComponent("Pilot-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).png")
    try data.write(to: url, options: .withoutOverwriting)
    guard try Data(contentsOf: url) == data else { throw LabError("未能核对已保存的截图") }
    return url
  }
}

import ScreenCaptureKit
import CoreImage
import Carbon.HIToolbox

final class PilotDisplayStream:NSObject,SCStreamOutput,SCStreamDelegate,@unchecked Sendable {
    private let ci=CIContext(options:[.cacheIntermediates:false])
    private var stream:SCStream?
    let frames:AsyncStream<Data>
    private let sink:AsyncStream<Data>.Continuation
    let display=CGMainDisplayID()
    let bounds=CGDisplayBounds(CGMainDisplayID())
    override init(){
        (frames,sink)=AsyncStream.makeStream(bufferingPolicy:.bufferingNewest(1))
        super.init()
    }
    func start() async throws {
        let content=try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:false)
        guard let monitor=content.displays.first(where:{$0.displayID==display}) else{throw LabError("没有主屏幕")}
        let skip=content.applications.filter{$0.processID==getpid() || !WindowRef.supported($0.bundleIdentifier)}
        let filter=SCContentFilter(display:monitor,excludingApplications:skip,exceptingWindows:[])
        let cfg=SCStreamConfiguration()
        cfg.width=1280;cfg.height=Int((1280*bounds.height/bounds.width/2).rounded())*2
        cfg.minimumFrameInterval=CMTime(value:1,timescale:4);cfg.queueDepth=3;cfg.showsCursor=true
        let s=SCStream(filter:filter,configuration:cfg,delegate:self)
        try s.addStreamOutput(self,type:.screen,sampleHandlerQueue:DispatchQueue(label:"shark.pilot.rtc.frame",qos:.userInitiated))
        try await s.startCapture()
        stream=s
        if Task.isCancelled {stop();throw CancellationError()}
    }
    func stop(){sink.finish();if let s=stream{stream=nil;Task{try? await s.stopCapture()}}}
    func stream(_ stream:SCStream,didStopWithError error:Error){sink.finish()}
    func stream(_ stream:SCStream,didOutputSampleBuffer sample:CMSampleBuffer,of type:SCStreamOutputType){
        guard type == .screen,sample.isValid,let pixel=sample.imageBuffer,
              let meta=(CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false) as? [[SCStreamFrameInfo:Any]])?.first,meta[.status] as? Int == SCFrameStatus.complete.rawValue else{return}
        if display != CGMainDisplayID() || bounds != CGDisplayBounds(display){sink.finish();return}
        autoreleasepool{
            let image=CIImage(cvPixelBuffer:pixel)
            if let bytes=ci.jpegRepresentation(of:image,colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!,options:[kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption:0.82]){
                sink.yield(bytes)
            }
        }
    }
}
@MainActor enum PilotMainDisplay {
    static func snapshot() async throws ->Data {
        let list=try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:false)
        guard let screen=list.displays.first(where:{$0.displayID==CGMainDisplayID()}) else{throw LabError("主屏幕不可用")}
        let skip=list.applications.filter{$0.processID==getpid() || !WindowRef.supported($0.bundleIdentifier)}
        let filter=SCContentFilter(display:screen,excludingApplications:skip,exceptingWindows:[])
        let cfg=SCStreamConfiguration();cfg.width=1280;cfg.height=Int((1280*screen.frame.height/screen.frame.width).rounded());cfg.showsCursor=true
        let image=try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:cfg)
        guard let data=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else{throw LabError("主屏幕截图失败")}
        return data
    }
    static func pointer(_ verb:String,_ value:String,in bounds:CGRect) async throws {
        try Task.checkCancellation()
        guard bounds==CGDisplayBounds(CGMainDisplayID()),!IsSecureEventInputEnabled(),NSEvent.pressedMouseButtons==0,
              CGEventSource.flagsState(.hidSystemState).intersection([.maskCommand,.maskControl,.maskAlternate,.maskShift]).isEmpty
        else {throw Reobserve(reason:"显示器或键鼠状态已变化，请根据新画面继续")}
        let args=value.split(separator:",").map{String($0).trimmingCharacters(in:.whitespaces)}
        func point(_ input:String)throws->CGPoint{
            guard let xy=LiveTools.coordinates(input) else{throw LabError("请用整屏千分比 x,y")}
            return try WindowRef.point(xy[0],xy[1],in:bounds)
        }
        func allowed(_ p:CGPoint)throws {
            try Task.checkCancellation()
            guard bounds==CGDisplayBounds(CGMainDisplayID()),!IsSecureEventInputEnabled() else{throw CancellationError()}
            if let w=WindowRef.list(includingProtected:true).first(where:{$0.box.contains(p)}),!WindowRef.supported(w.bundle){throw LabError("受保护窗口需要手动处理")}
        }
        if verb=="scroll" {
            guard [1,4].contains(args.count),["up","down"].contains(args[0]) else{throw LabError("请给滚动方向")}
            let p=try point(args.count==1 ? "500,500":args[1]+","+args[2])
            try allowed(p)
            let scale=args.count==4 ? Int(args[3]) ?? 40:40
            try WindowDriver.wheel(at:p,delta:(args[0]=="up" ? 1:-1)*Int(bounds.height*CGFloat(min(100,max(1,scale)))/100)).post(tap:.cghidEventTap)
            return
        }
        let drag=verb=="drag",right=verb=="right"
        let start=try point(drag ? args.prefix(2).joined(separator:","):value)
        let end=try drag ? point(args.dropFirst(2).joined(separator:",")):start
        try allowed(start);try allowed(end)
        func event(_ type:CGEventType,_ p:CGPoint,_ count:Int)throws->CGEvent {
            guard let e=CGEvent(mouseEventSource:nil,mouseType:type,mouseCursorPosition:p,mouseButton:right ? .right:.left) else{throw LabError("鼠标事件生成失败")}
            e.flags=[];e.setIntegerValueField(.mouseEventClickState,value:Int64(count));return e
        }
        try event(.mouseMoved,start,0).post(tap:.cghidEventTap)
        if verb=="move"{return}
        for n in 1...(verb=="double" ? 2:1){
            try await Task.sleep(for:.milliseconds(n==1 ? 24:55))
            try allowed(start)
            let up=try event(right ? .rightMouseUp:.leftMouseUp,start,n)
            try event(right ? .rightMouseDown:.leftMouseDown,start,n).post(tap:.cghidEventTap)
            defer {up.timestamp=DispatchTime.now().uptimeNanoseconds;up.post(tap:.cghidEventTap)}
            if drag{
                for i in 1...16{
                    try await Task.sleep(for:.milliseconds(15))
                    let t=CGFloat(i)/16,p=CGPoint(x:start.x+(end.x-start.x)*t,y:start.y+(end.y-start.y)*t)
                    try allowed(p)
                    try event(.leftMouseDragged,p,1).post(tap:.cghidEventTap);up.location=p
                }
            }else{try await Task.sleep(for:.milliseconds(26))}
        }
    }
}
