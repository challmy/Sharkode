import AVFAudio
import PhotosUI
import QuickLook
import UniformTypeIdentifiers
import SwiftUI
import WebKit

let gravityDesktopProvider = "Antigravity 桌面"

// One canvas for the entire mode. Updates to the conversation must not reset its clock.
private struct ChatDither: UIViewRepresentable {
  final class Coordinator: NSObject, WKNavigationDelegate {
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { ChatDither.load(webView) }
  }
  func makeCoordinator() -> Coordinator { Coordinator() }
  static func load(_ view: WKWebView) {
    guard let data = NSDataAsset(name: "ChatDither")?.data else { return }
    view.loadHTMLString(String(decoding: data, as: UTF8.self), baseURL: nil)
  }
  func makeUIView(context: Context) -> WKWebView {
    let view = WKWebView()
    view.navigationDelegate = context.coordinator
    view.isOpaque = false
    view.backgroundColor = .black
    view.isUserInteractionEnabled = false
    view.scrollView.isScrollEnabled = false
    view.scrollView.contentInsetAdjustmentBehavior = .never
    Self.load(view)
    return view
  }
  func updateUIView(_ view: WKWebView, context: Context) {}
}
private let chatAmber = Color(red: 0.8, green: 0.39, blue: 0.14)
private struct AgentEmblem: View {
  let name: String
  var size: CGFloat = 20
  var bare = false
  private var icon: String? {
    [
      "Codex": "codex", "Claude Code": "claudecode", "DeepSeek Harness": "deepseek",
      "Gemini CLI": "gemini", "OpenCode": "opencode", "Antigravity": "antigravity", "Antigravity ACP": "antigravity",
      "WorkBuddy": "workbuddy",
    ][name]
  }
  var body: some View {
    Group {
      if name.isEmpty {
        Image("PulseMark").renderingMode(.template).resizable().scaledToFit().foregroundStyle(.white)
      } else if let icon {
        Image("Agent-" + icon).renderingMode(.original).resizable().scaledToFit()
          .padding(bare ? 0 : size * 0.09)
          .background(bare ? Color.clear : .white, in: RoundedRectangle(cornerRadius: size * 0.27))
      } else {
        Image(
          systemName: name == "导入记录" ? "doc.text" : "terminal"
        )
        .font(.system(size: size * 0.74, weight: .medium))
      }
    }.frame(width: size, height: size).accessibilityHidden(true)
  }
}
private struct AgentGlass<S: Shape>: ViewModifier {
  let shape: S
  func body(content: Content) -> some View {
    if #available(iOS 26, *) {
      content.glassEffect(.regular.tint(.black.opacity(0.22)).interactive(), in: shape)
    } else {
      content.background(.regularMaterial, in: shape)
        .overlay(shape.stroke(.white.opacity(0.22), lineWidth: 0.7).allowsHitTesting(false))
    }
  }
}
private struct StationActionStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.foregroundStyle(.white).modifier(AgentGlass(shape: Capsule()))
      .scaleEffect(configuration.isPressed ? 0.97 : 1)
      .animation(.snappy(duration:0.22),value:configuration.isPressed)
  }
}

// Read pages can be snapshots, overlapping history tails or unchanged heartbeats.
// Never apply a send acknowledgement as a replacement for chat history.
enum CanvasHistory {
  static func merge(_ old: [ChatLine], _ page: ChatPage, revision: String?) -> (lines: [ChatLine], more: Bool)? {
    guard !page.lines.isEmpty else {
      if let next = page.revision, next != revision, !page.more {
        return ([], false)
      }
      return (old, page.more)
    }
    var byID = [String:ChatLine]()
    // Only the latest 20 IDs are advertised in the read request.
    for line in old.suffix(20) { byID[line.id] = line }
    var incoming = page.lines
    for i in incoming.indices {
      guard let offset = incoming[i].offset else { continue }
      guard let base = byID[incoming[i].id], base.role == incoming[i].role,
            base.text.utf8.count == offset else { return nil }
      incoming[i].text = base.text + incoming[i].text
      incoming[i].offset = nil
    }
    if !page.more && page.partialLine != true { return (incoming, false) }
    let ids = Set(incoming.map(\.id))
    guard let first = old.firstIndex(where: { ids.contains($0.id) }) else {
      return (incoming, page.more)
    }
    return (Array(old[..<first]) + incoming, page.more)
  }
}

struct CanvasReceiptChecks {
  private var attempts = 0
  private var next = Date.distantPast
  func due(_ now: Date = Date()) -> Bool { now >= next }
  mutating func deferCheck(_ state: String?, now: Date = Date()) -> Bool {
    attempts += 1
    let uncertain = attempts >= (state == "pending" ? 12 : 3)
    next = now.addingTimeInterval(uncertain ? 8 : 0.4)
    return uncertain
  }
}

@MainActor enum CanvasReminder {
    static func arm(account: CloudAccount, path: String, target: WindowTarget, token: String, options: Set<String>) async throws {
        let fields: [String: Any] = [
          "token": token, "environment": WatchNotifications.environment, "source": target.app,
          "window": target.id, "completed": options.contains("completed"), "muteApproval": !options.contains("approval"), "muteInput": !options.contains("input"),
          "muteFailure": !options.contains("failure"),
        ]
        _ = try await account.post(
          path + "arm", data: JSONSerialization.data(withJSONObject: fields))
    }
}

private extension ChatThread {
  var listPreview: String {
    [project, preview.isEmpty ? agentName : preview].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator:" · ")
  }
}

enum CanvasChronology {
  // A live window is a shortcut. The time it was discovered is not a message date.
  static func timestamp(_ row: ChatThread, now: Int) -> Int {
    guard row.liveID == nil else { return 0 }
    let seconds = row.updated >= 1_000_000_000_000 ? row.updated / 1000 : row.updated
    return seconds >= 1_000_000_000 && seconds <= now + 300 ? seconds : 0
  }

  static func ordered(_ rows: [ChatThread], now: Int = Int(Date().timeIntervalSince1970)) -> [ChatThread] {
    rows.sorted { a,b in
      if (a.liveID == nil) != (b.liveID == nil) { return a.liveID == nil }
      let left = timestamp(a,now:now), right = timestamp(b,now:now)
      return left == right ? a.id < b.id : left > right
    }
  }

  static func featured(_ ordered: [ChatThread]) -> [ChatThread] {
    ordered.filter { $0.liveID == nil && ["approval", "input_required", "running"].contains($0.phase) }
  }
}

@MainActor final class AgentInbox: ObservableObject {
  struct FileItem: Identifiable {
    let id: UUID
    let name: String
    let url: URL?
    var thumbnail: UIImage?
    var saved = false
    var sent:Int64 = 0
  }
  @Published var files = [FileItem]()
  @Published var progress = ""
  @Published var cancelledUpload = false
  @Published var capturingVoice = false
  @Published var picking = false
  @Published var models = [ChatModelChoice]()
  @Published var configuredModel: String?
  @Published var configuredEffort: String?
  var effectiveModel: ChatModelChoice? {
    selected ?? models.first { $0.id == configuredModel }
  }
  private var storedDraft = false
  @Published private(set) var restoring = false
  @Published var selected: ChatModelChoice?
  @Published var effort: String?
  @Published var optionError = ""
  @Published var ready = false
  func loadOptions() async {
    guard let item = room, item.access == nil else { return }
    let current = epoch
    do {
      let page = try await call(ChatCall(op:.read,thread:item.id,chatOptions:"models"))
      guard current == epoch, room?.id == item.id, !Task.isCancelled else { return }
      guard let list = page.models else { throw LinkError("请更新电脑端后使用模型与附件。") }
      configuredModel = page.configuredModel
      configuredEffort = page.configuredEffort
      models = list
      ready = true
      optionError = ""
    } catch { if current == epoch && !Task.isCancelled { optionError = error.localizedDescription } }
  }
  func discard(_ file: FileItem) {
    files.removeAll { $0.id == file.id }
    if let url = file.url { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
  }
  func clearFiles() {
    for item in files { discard(item) }
  }
  func add(_ source:URL) async throws {
    let current = epoch
    let id = UUID()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
    let url = dir.appendingPathComponent(source.lastPathComponent)
    let thumb = try await Task.detached(priority:.userInitiated) { () throws -> Data? in
      let scoped = source.startAccessingSecurityScopedResource()
      defer { if scoped { source.stopAccessingSecurityScopedResource() } }
      let meta = try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
      guard meta.isRegularFile == true, meta.isSymbolicLink != true else { throw LinkError("请选择普通文件。") }
      do {
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        try FileManager.default.copyItem(at:source,to:url)
        guard let image = CGImageSourceCreateWithURL(url as CFURL,nil),
          let cg = CGImageSourceCreateThumbnailAtIndex(image,0,[
            kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:140,
            kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary) else { return nil }
        return UIImage(cgImage:cg).jpegData(compressionQuality:0.8)
      } catch { try? FileManager.default.removeItem(at:dir); throw error }
    }.value
    guard current == epoch, files.count < 8, !sending, pending == nil else {
      try? FileManager.default.removeItem(at:dir)
      throw LinkError("请在当前对话中添加，最多 8 个附件。")
    }
    files.append(FileItem(id:id,name:url.lastPathComponent,url:url,thumbnail:thumb.flatMap { UIImage(data:$0) }))
  }
  func attach(_ work: @escaping () async throws -> Void) async {
    guard !picking, !sending, pending == nil, let item = room else { return }
    let current = epoch
    picking = true
    defer { if epoch == current { picking = false; progress = "" } }
    do {
      if !ready { await loadOptions() }
      guard epoch == current, room?.id == item.id else { return }
      guard ready else { throw LinkError(optionError) }
      try await work()
    } catch { if current == epoch { self.error = error.localizedDescription } }
  }
  func addPhoto(_ image:UIImage) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
    defer { try? FileManager.default.removeItem(at:url) }
    let scale = min(1,2048/max(image.size.width,image.size.height))
    let size = CGSize(width:image.size.width*scale,height:image.size.height*scale)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let data = UIGraphicsImageRenderer(size:size,format:format).jpegData(withCompressionQuality:0.86) { _ in
      image.draw(in:CGRect(origin:.zero,size:size))
    }
    try data.write(to:url)
    try await add(url)
  }
  func browse(_ folder: UUID?, cursor: String?) async throws -> ChatPage {
    guard let item = room else { throw CancellationError() }
    let page = try await call(ChatCall(op:.read,thread:item.id,chatOptions:"browse",folderID:folder,cursor:cursor))
    guard page.chosenFiles != nil else { throw LinkError("请更新电脑端后浏览文件。") }
    return page
  }
  private func upload(_ file:FileItem) async throws {
    guard let url = file.url, !file.saved else { return }
    let current = epoch
    guard let pairing = model.pairing, let instance, let account = model.account else { throw LinkError("请重新连接电脑。") }
    let handle = try FileHandle(forReadingFrom:url)
    defer { try? handle.close() }
    let size = Int64(try handle.seekToEnd())
    var offset = file.sent
    try handle.seek(toOffset:UInt64(offset))
    func part(_ op:String, _ data:Data? = nil) async throws {
      guard epoch == current else { throw CancellationError() }
      let packet = AttachmentPacket(id:file.id,instance:instance,window:"chat/"+watchKey,name:file.name,
        size:size,offset:offset,operation:op,bytes:data)
      let response = try await CloudTransport.exchange(.attachment(packet),pairing:pairing,using:account)
      guard response.instance == instance, response.attachmentResult != nil, current == epoch else {
        throw LinkError("附件传输中断，请重试。")
      }
    }
    progress = "正在上传 " + file.name
    if offset == 0 { try await part("begin") }
    while offset < size {
      try Task.checkCancellation()
      guard let data = try handle.read(upToCount:262144), !data.isEmpty else { throw LinkError("文件读取中断。") }
      try await part("write",data)
      offset += Int64(data.count)
      if let index = files.firstIndex(where:{$0.id == file.id}) { files[index].sent = offset }
      if cancelledUpload { throw LinkError("已停止上传，附件保留在当前对话。") }
      progress = file.name + " · " + String(offset*100/size) + "%"
    }
    try await part("finish")
    if let index = files.firstIndex(where:{$0.id == file.id}) { files[index].saved = true }
  }
  @Published var threads = [ChatThread]()
  @Published var room: ChatThread?
  @Published var lines = [ChatLine]()
  @Published var project = ""
  @Published var workspaces: [AgentProject] = []
  @Published var providers: [String] = []
  @Published var detected: [String] = []
  @Published var error = ""
  @Published var notice = ""
  @Published private(set) var waitingForDesktop = false
  @Published var draft = ""
  @Published var question: ChatQuestion?
  @Published var loading = false
  @Published var sending = false
  @Published var more = false
  @Published var cursor: String?
  private var receiptChecks = CanvasReceiptChecks()
  @Published var pending: UUID? {
    didSet { if oldValue != pending { receiptChecks = CanvasReceiptChecks() } }
  }
  @Published var uncertain = false
  @Published var reply = ""
  @Published var answers = [String:String]()
  struct Flight {
    let id: UUID
    let text: String
    let origin: CGRect
    let previous: String?
  }
  var composerFrame = CGRect.zero
  var textOrigin = CGRect.zero
  @Published var flight: Flight?
  var optimistic: ChatLine? {
    guard let f = flight, lines.last(where:{$0.role == "user"})?.id == f.previous else { return nil }
    return ChatLine(id:f.id.uuidString,role:"user",text:f.text)
  }
  @Published var watchOptions = Set<String>()
  @Published var watching = false
  @Published var arming = false
  private var revision: String?
  fileprivate private(set) var eventCursor: String?
  @Published fileprivate private(set) var readingSuffix = false
  private var needsSnapshot = false
  private var updateSerial = 0
  @Published private(set) var windowsHost = false
  private var instance: UUID?
  fileprivate private(set) var epoch = UUID()
  private var key = ""
  private var watchKey: String { room.map { ChatCall.watch($0.id) } ?? "" }
  private var device: String { model.pairing?.device?.uuidString.lowercased() ?? "" }
  let model: PhoneModel
  init(_ model: PhoneModel) { self.model = model }
  private func call(_ q: ChatCall) async throws -> ChatPage {
    guard let pairing = model.pairing, let account = model.account else {
      throw LinkError("请先绑定电脑。")
    }
    let current = epoch
    var command = q
    command.session = instance
    let result = try await CloudTransport.exchange(
      .chat(command), pairing: pairing, using: account, timeout: 16)
    guard current == epoch, model.pairing?.device == pairing.device, !Task.isCancelled else {
      throw CancellationError()
    }
    guard let page = result.agentPage else { throw LinkError("请更新电脑端并在「连接与隐私」中开启会话共享。") }
    windowsHost = (result.hostPlatform ?? model.snapshot?.hostPlatform) == "windows"
    instance = result.instance
    return page
  }
  func save() {
    guard !key.isEmpty, !restoring else { return }
    if draft.isEmpty && pending == nil {
      if storedDraft { try? SecureStore.remove(key); storedDraft = false }
    } else {
      storedDraft = true
      try? SecureStore.save(Stored(text: draft, request: pending), key)
    }
  }
  private struct Stored: Codable {
    let text: String
    let request: UUID?
  }
  func leave() {
    answers.removeAll(); flight = nil; textOrigin = .zero
    save()
    clearFiles()
    storedDraft = false
    restoring = false
    configuredModel = nil
    configuredEffort = nil
    picking = false
    progress = ""
    ready = false
    optionError = ""
    models = []
    selected = nil
    effort = nil
    epoch = UUID()
    room = nil
    lines = []
    error = ""
    notice = ""
    waitingForDesktop = false
    question = nil
    draft = ""
    key = ""
    pending = nil
    uncertain = false
    revision = nil
    eventCursor = nil
    readingSuffix = false
    needsSnapshot = false
    watchOptions = []
    watching = false
    arming = false
    sending = false
    loading = false
    more = false
    reply = ""
  }
  func open(_ item: ChatThread) {
    if room != nil { leave() }
    epoch = UUID()
    loading = false
    error = ""
    key = (model.historyAccount ?? "") + "/chat/" + device + "/" + item.id
    restoring = true
    room = item
  }
  func restoreDraft() async {
    guard restoring else { return }
    let current = epoch
    let storageKey = key
    let stored = await Task.detached(priority:.userInitiated) {
      SecureStore.read(Stored.self,storageKey)
    }.value
    guard current == epoch, restoring else { return }
    if let stored {
      storedDraft = true
      draft = stored.text
      pending = stored.request
    }
    restoring = false
  }
  func list(next: Bool = false, focus: String? = nil) async {
    guard !loading, room == nil else { return }
    let current = epoch
    loading = true
    defer { if current == epoch { loading = false } }
    do {
      var request = ChatCall(op: .list, cursor: next ? cursor : nil)
      if !next { request.chatOptions = "includeWindows"; request.progressiveList = true }
      var windows = [ChatThread]()
      var result = next ? threads : []
      var seen = Set(result.map(\.id))
      var visited = Set<String>()
      repeat {
        let data = try await call(request)
        guard current == epoch, !Task.isCancelled else { return }
        if request.cursor == nil {
          windows = data.liveWindows ?? []
          project = data.project
          providers = data.providers ?? ["Codex"]
          workspaces = data.workspaces ?? []
          detected = data.detected ?? []
        }
        if request.cursor?.hasPrefix("acp-page/") == true {
          providers = data.providers ?? providers
          workspaces = data.workspaces ?? workspaces
          if windowsHost { detected += data.detected ?? [] }
          else { detected = data.detected ?? [] }
        }
        let incoming = data.threads.filter { seen.insert($0.id).inserted }
        let cleaned = await Task.detached(priority:.userInitiated) {
          incoming.map { thread in
            var row = thread
            row.preview = ReplyBlock.summary(thread.preview)
            return row
          }
        }.value
        guard current == epoch, !Task.isCancelled else { return }
        result += cleaned
        if windowsHost {
          let replaced = Set(cleaned.compactMap { item -> String? in
            guard item.provider == "Antigravity ACP", item.id.hasPrefix("acp/"),
                  let id = item.replacesLocalID, id.hasPrefix("history/") else { return nil }
            return id
          })
          if !replaced.isEmpty {
            result.removeAll { $0.provider == "Antigravity" && replaced.contains($0.id) }
          }
        }
        cursor = data.cursor
        if request.cursor == nil || request.cursor?.hasPrefix("acp-page/") == true { threads = result + windows }
        else if threads.isEmpty { threads = result }
        if let focus, !focus.isEmpty, let match = cleaned.first(where: { ChatCall.watch($0.id) == focus }) {
          threads = result + windows
          open(match)
          return
        }
        guard let after = data.cursor, visited.insert(after).inserted else { break }
        request = ChatCall(op: .list, cursor: after)
      } while true
      threads = result + windows
      error = ""
      if let focus, !focus.isEmpty {
        if let found = threads.first(where: { ChatCall.watch($0.id) == focus }) {
          open(found)
        } else {
          error = "此对话可能已归档，或所在项目不在电脑的共享范围内。"
        }
      }
    } catch { if epoch == current && !Task.isCancelled { self.error = error.localizedDescription } }
  }
  func create(workspace: String? = nil, provider: String? = nil) async {
    guard !loading else { return }
    let current = epoch
    loading = true
    defer { if current == epoch { loading = false } }
    do {
      if let item = try await call(ChatCall(op: .create, workspace: workspace, provider: provider))
        .thread
      {
        open(item)
      }
    } catch {
      if current == epoch { self.error = error.localizedDescription }
    }
  }
  func read(older: Bool = false) async {
    guard let item = room, !sending, !loading else { return }
    let current = epoch
    let serial = updateSerial
    loading = true
    defer { if current == epoch { loading = false } }
    do {
      if let pending, receiptChecks.due() {
        // An unavailable receipt must not block the history refresh.
        let receipt = try? await call(ChatCall(op: .receipt, thread: item.id, id: pending)).receipt
        guard current == epoch, !Task.isCancelled, self.pending == pending, serial == updateSerial else { return }
        if receipt == "accepted" { delivered() }
        else if receipt == "rejected" { unlock() }
        else if receiptChecks.deferCheck(receipt) { uncertain = true }
      }
      var q = ChatCall(op: .read, thread: item.id)
      q.offsets = [:]
      if older {
        q.before = lines.first?.id
      } else {
        q.revision = needsSnapshot ? nil : revision
        if !needsSnapshot && pending == nil { q.eventCursor = eventCursor }
        if !needsSnapshot { q.offsets = Dictionary(
          uniqueKeysWithValues: lines.suffix(20).map { ($0.id, ChatPosition($0.text)) }) }
      }
      func readPage(_ request: ChatCall) async throws -> ChatPage {
        let page = try await call(request)
        guard page.thread == nil || page.thread?.id == item.id else {
          throw LinkError("会话已变化，请刷新列表。")
        }
        return page
      }
      var data = try await readPage(q)
      // A historical page has a fixed cursor. Complete its newest line before moving back.
      if older, var line = data.lines.last {
        while data.partialLine == true || (!windowsHost && data.revision == nil) {
          guard current == epoch, serial == updateSerial, !Task.isCancelled,
            line.text.utf8.count <= 4 * 1024 * 1024 else { throw LinkError("请重新加载历史消息。") }
          q.offsets = [line.id: ChatPosition(line.text)]
          let chunk = try await readPage(q)
          guard let last = chunk.lines.last, last.id == line.id,
            last.offset == line.text.utf8.count, !last.text.isEmpty
          else { throw LinkError("历史消息已变化，请重新加载。") }
          line.text += last.text
          data = chunk
          data.lines[data.lines.count - 1] = line
        }
      }
      guard current == epoch, !Task.isCancelled else { return }
      var pageIDs = Set<String>()
      guard data.lines.allSatisfy({ pageIDs.insert($0.id).inserted }) else {
        throw LinkError("消息编号重复，请刷新会话。")
      }
      guard !sending, serial == updateSerial else { return }
      error = ""
      if older {
        let seen = Set(lines.map(\.id))
        lines.insert(contentsOf: data.lines.filter { !seen.contains($0.id) }, at: 0)
        more = data.more
      } else {
        eventCursor = data.eventCursor
        apply(data, fromRead: true)
        readingSuffix = data.partialLine == true && !needsSnapshot && !data.lines.isEmpty
      }
    } catch { if current == epoch && serial == updateSerial && !Task.isCancelled { self.error = error.localizedDescription } }
  }
  private func apply(_ page: ChatPage, fromRead: Bool = false) {
    if let item = page.thread {
      room = item
      if let i = threads.firstIndex(where: { $0.id == item.id }) {
        if threads[i].phase != item.phase { threads[i].phase = item.phase }
        // A connected desktop bridge may change access without changing the message revision.
        if threads[i].access != item.access { threads[i].access = item.access }
        if threads[i].desktopTextOnly != item.desktopTextOnly { threads[i].desktopTextOnly = item.desktopTextOnly }
        if threads[i].canSearch != item.canSearch { threads[i].canSearch = item.canSearch }
        if item.updated > threads[i].updated { threads[i].updated = item.updated }
        if threads[i].title != item.title { threads[i].title = item.title }
      } else {
        threads.insert(item, at:0)
      }
    }
    if let choices = page.models {
      models = choices
      configuredModel = page.configuredModel
      configuredEffort = page.configuredEffort
      if let old = selected { selected = choices.first { $0.id == old.id } }
      if let key = effort, effectiveModel?.efforts.contains(key) != true { effort = nil }
      ready = true
      optionError = ""
    }
    if question?.id != page.question?.id { reply = ""; answers.removeAll() }
    if fromRead, room?.liveID != nil, let stamp = page.revision {
      if revision != stamp { lines = page.lines }
      revision = stamp
      notice = page.note ?? ""
      return
    }
    question = page.question
    // Mac 366 put the delivery status in the visible note.
    let legacy = page.note?.hasPrefix("已加入电脑队列") == true
    let waiting = page.waitingForDesktop == true || legacy
    if waitingForDesktop != waiting { waitingForDesktop = waiting }
    notice = legacy ? "" : (page.note ?? "")
    if fromRead && (!page.lines.isEmpty || (page.revision != nil && (needsSnapshot || revision != page.revision))) {
      guard let result = CanvasHistory.merge(lines, page, revision: needsSnapshot ? nil : revision) else {
        revision = nil
        needsSnapshot = true
        return
      }
      needsSnapshot = false
      let merged = result.lines
      if !result.more || lines.isEmpty || merged.first?.id != lines.first?.id { more = result.more }
      lines = merged
      if let id = room?.id, let index = threads.firstIndex(where:{$0.id == id}),
         let latest = merged.last(where:{$0.role == "assistant" || $0.role == "user"}) {
        let preview = ReplyBlock.summary(latest.text)
        if !preview.isEmpty && threads[index].preview != preview { threads[index].preview = preview }
      }
    }
    if fromRead { revision = page.revision } else { eventCursor = nil }
  }
  private func delivered() {
    if let id = flight?.id {
      Task { [weak self] in
        try? await Task.sleep(for:.seconds(5))
        if self?.flight?.id == id { self?.flight = nil }
      }
    }
    clearFiles()
    draft = ""
    pending = nil
    uncertain = false
    save()
  }
  func unlock() {
    flight = nil
    pending = nil
    uncertain = false
    save()
  }
  func forwardText(_ text:String, source:String, target:ChatThread?, workspace:String?, provider:String?) async throws {
    guard room?.id == source, !sending, pending == nil, !text.isEmpty, text.utf8.count <= 12000 else {
      throw LinkError("请检查当前会话和选中文字。")
    }
    var destination = target
    if destination == nil, let provider {
      destination = try await call(ChatCall(op:.create,workspace:workspace,provider:provider)).thread
    }
    guard let id = destination?.id, id != source else { throw LinkError("无法确认目标会话。") }
    let page = try await call(ChatCall(op:.read,thread:id))
    guard room?.id == source, let fresh = page.thread, fresh.id == id,
          fresh.turn == nil, fresh.forwardAvailable, page.question == nil else {
      throw LinkError("目标会话忙碌或不可用，未发送。")
    }
    var q = ChatCall(op:.send,thread:id,text:text)
    if fresh.liveID != nil || (windowsHost && fresh.desktopTextOnly == true) { q.revision = page.revision }
    let original = epoch
    var receipt:String?
    do { receipt = try await call(q).receipt }
    catch let failure as RemoteRejection { throw failure }
    catch { receipt = nil }
    for _ in 0..<3 where receipt != "accepted" && receipt != "rejected" {
      try await Task.sleep(for:.milliseconds(550))
      guard original == epoch, room?.id == source else { throw CancellationError() }
      receipt = try? await call(ChatCall(op:.receipt,thread:id,id:q.id)).receipt
    }
    guard receipt == "accepted" else {
      throw LinkError(receipt == "rejected" ? "电脑已拒绝发送。" : "送达状态待确认，未自动重发。")
    }
  }

  func commit(_ op: ChatCall.Operation, promptID:String? = nil) async {
    if op == .answer && (promptID == nil || question?.id != promptID) { return }
    guard let item = room, !restoring, !sending, pending == nil else { return }
    let current = epoch
    var q = ChatCall(
      op: op, thread: item.id, text: op == .send ? draft : reply,
      prompt: (op == .interrupt || op == .send) ? item.turn : question?.id)
    if op == .answer, question?.fields?.isEmpty == false { q.answers = answers }
    updateSerial += 1
    sending = true
    defer { if current == epoch { sending = false; progress = "" } }
    if op == .send {
      if !files.isEmpty {
        guard !picking else { return }
        guard item.desktopTextOnly != true, item.liveID == nil, item.agentName != "DeepSeek Harness",
              item.agentName != gravityDesktopProvider, !windowsHost || item.owned else {
          error = "当前会话不支持附件，请先移除附件。"
          return
        }
        cancelledUpload = false
        if effectiveModel?.images == false && files.contains(where:{ $0.thumbnail != nil }) {
          error = "当前模型不支持图片，请切换模型。"
          return
        }
        do {
          for file in files { try await upload(file) }
        } catch {
          if current == epoch { self.error = error.localizedDescription }
          return
        }
        guard current == epoch else { return }
        q.fileIDs = files.filter { $0.url != nil }.map(\.id)
        q.macIDs = files.filter { $0.url == nil }.map(\.id)
        if q.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { q.text = "请查看附件。" }
        progress = "正在发送…"
      }
      if item.turn == nil && item.desktopTextOnly != true { q.modelID = selected?.id; q.effort = effort }
      if item.liveID != nil || (windowsHost && item.desktopTextOnly == true) { q.revision = revision }
      flight = Flight(id:q.id,text:q.text,origin:draft.isEmpty || textOrigin.isEmpty ? composerFrame : textOrigin,previous:lines.last(where:{$0.role == "user"})?.id)
      pending = q.id
      save()
    }
    do {
      let data = try await call(q)
      guard current == epoch else { return }
      if op == .send && data.receipt == "pending" { return }
      guard data.receipt == "accepted" else { throw LinkError("暂时无法确认是否送达，请查看会话。") }
      if op == .send { delivered() }
      error = ""
      apply(data)
    } catch {
      guard current == epoch else { return }
      if op == .send { flight = nil }
      if let failure = error as? RemoteRejection {
        if failure.reason.contains("尚未收到 DeepSeek Harness 后台回执") || failure.reason.contains("未核实发送结果") || failure.reason.contains("无法确认本轮是否收到补充") { uncertain = true } else { unlock() }
      }
      let message = error.localizedDescription
      if op == .send && (message.localizedCaseInsensitiveContains("active writer") || message.contains("电脑端 Codex 正在使用")) {
        self.error = ""
        notice = "请更新电脑端后重试，草稿已保留。"
      } else {
        self.error = message
      }
    }
  }
  func questions(before: String?, query: String) async throws -> ChatPage {
    guard let room else { throw CancellationError() }
    let stamp = epoch
    let result = try await call(ChatCall(op: .read, thread: room.id, before: before, timeline: true, searchText: query.isEmpty ? nil : query))
    guard stamp == epoch, self.room?.id == room.id, result.thread == nil || result.thread?.id == room.id else { throw CancellationError() }
    guard result.cursor == (query.isEmpty ? "questions" : "matches") else { throw LinkError("请更新电脑端以使用会话搜索。") }
    return result
  }
  func watch(change: Bool, options: Set<String> = []) async {
    guard !arming, let account = model.account, let owner = model.historyAccount, let item = room
    else { return }
    let task = watchKey
    let pc = device
    let current = epoch
    let path = "watch/" + pc + "/" + task + "/"
    let target = WindowTarget(
      id: "chat/" + task, app: item.agentName, title: item.title, watchHandle: task)
    arming = true
    defer { if current == epoch { arming = false } }
    do {
      let enabled: Bool
      var selected = options
      if change && !options.isEmpty {
        let token = try await WatchNotifications.token()
        guard current == epoch else { return }
        try await CanvasReminder.arm(account: account, path: path, target: target, token: token, options: options)
        enabled = true
      } else if change {
        _ = try await account.post(path + "cancel", data: Data("{}".utf8))
        enabled = false
      } else {
        let data = try await account.post(path + "status", data: Data("{}".utf8))
        let status = try JSONDecoder().decode([String: Bool].self, from: data)
        enabled = status["active"] == true
        selected = Set(["approval","input","completed","failure"].filter { status[$0] == true })
      }
      guard owner == model.historyAccount else { return }
      WatchIsland.record(owner, pc, task, target, enabled)
      if current == epoch {
        watchOptions = enabled ? selected : []
        watching = enabled
        if change {
          _ = try? await call(ChatCall(op: .follow, thread: item.id, text: enabled ? "on" : "off"))
        }
      }
    } catch { if current == epoch && change { self.error = error.localizedDescription } }
  }
}

private struct ChatTipKey: EnvironmentKey {
  static let defaultValue = Binding<Bool>.constant(true)
}
extension EnvironmentValues {
  var chatTipSeen: Binding<Bool> {
    get { self[ChatTipKey.self] }
    set { self[ChatTipKey.self] = newValue }
  }
}
private struct TipGlass: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var solid
  func body(content:Content) -> some View {
    let shape = RoundedRectangle(cornerRadius:26,style:.continuous)
    if solid { content.background(Color(uiColor:.secondarySystemBackground),in:shape) }
    else if #available(iOS 26,*) { content.glassEffect(.clear.tint(Color.primary.opacity(0.055)),in:shape) }
    else { content.background(.ultraThinMaterial,in:shape) }
  }
}
private struct ModeLogoPosition: PreferenceKey {
  static var defaultValue: Anchor<CGRect>? { nil }
  static func reduce(value:inout Anchor<CGRect>?,nextValue:()->Anchor<CGRect>?) {
    if let anchor = nextValue() { value = anchor }
  }
}
struct ModeTip: ViewModifier {
  let eligible: Bool
  func body(content:Content) -> some View {
    content.anchorPreference(key:ModeLogoPosition.self,value:.bounds) { eligible ? $0 : nil }
  }
}
enum SharkodeMode: String {
  case canvas = "Canvas"
  case core = "Core"
  var prompt: String { "轻点标志切换" + rawValue + "系统" }
  var productName: String { "Sharkode " + rawValue }
}
struct ModeTipLayer: ViewModifier {
  let target: SharkodeMode
  @Binding var seen: Bool
  @Environment(\.scenePhase) private var phase
  @Environment(\.colorScheme) private var scheme
  @AppStorage("station.modeHint.never") private var never = false
  func body(content:Content) -> some View {
    content.overlayPreferenceValue(ModeLogoPosition.self) { value in
      if let value, !seen, !never, phase == .active {
        GeometryReader { geometry in
          let logo = geometry[value]
          let bright = scheme == .light
          ZStack(alignment:.topLeading) {
            Color.clear.contentShape(Rectangle()).onTapGesture { seen = true }
            VStack(alignment:.leading,spacing:10) {
              Text(target.prompt).font(.headline).fixedSize(horizontal:false,vertical:true)
              HStack {
                Button("不再提醒") { seen = true; never = true }.font(.subheadline).frame(minHeight:42)
                Spacer()
                Button { seen = true } label: {
                  Text("好的").font(.subheadline.bold()).frame(width:72,height:38)
                    .foregroundStyle(bright ? Color.white : Color.black)
                    .background(bright ? Color.black : Color.white,in:Capsule())
                }
              }.buttonStyle(.plain)
            }.frame(width:214).padding(.horizontal,18).padding(.top,17).padding(.bottom,10)
              .foregroundStyle(bright ? Color.black : Color.white)
              .background((bright ? Color.white : Color.black).opacity(0.38),in:RoundedRectangle(cornerRadius:26))
              .modifier(TipGlass()).shadow(color:.black.opacity(0.15),radius:16,y:7)
              .offset(x:max(10,min(geometry.size.width-260,logo.minX)),y:logo.maxY+12)
          }
        }.transition(.opacity)
      }
    }.animation(.easeOut(duration:0.2),value:seen)
  }
}

// Keep gesture ticks local to transforms. Neither the inbox nor the Markdown tree
// depends on the changing drag distance.
private struct CanvasLayout {
  let size: CGSize
  let tablet: Bool
  var duoOpen = false
  var supportsSidebar: Bool {
    if tablet { return size.width >= 740 }
    return duoOpen && size.width >= 668 && size.height >= 440
  }
  var sidebar: CGFloat { supportsSidebar ? min(358,max(268,size.width * 0.32)) : 0 }
  var compactHeight: Bool { size.height < 440 }
  var decisionLimit: CGFloat { min(290,max(68,size.height * 0.42 - 54)) }
}

private struct CanvasDrag: Equatable {
  let session:UUID
  let distance:CGFloat
  static func offset(_ drag:Self?, for session:UUID?, width:CGFloat) -> CGFloat {
    guard let drag, drag.session == session else { return 0 }
    return min(max(0,drag.distance),width)
  }
}
private struct CanvasPages<Master:View,Detail:View>: View {
  let session:UUID?
  let canLeave:Bool
  let reduce:Bool
  let leave:()->Void
  let master:Master
  let detail:Detail
  @GestureState(resetTransaction:Transaction(animation:.smooth(duration:0.2))) private var drag:CanvasDrag? = nil
  var body:some View {
    GeometryReader { geometry in
      let width = max(1,geometry.size.width)
      let active = session != nil
      let distance = CanvasDrag.offset(drag,for:session,width:width)
      let progress = !active ? 1 : min(1,distance/(width * 0.75))
      ZStack {
        master
          .opacity(progress)
          .offset(x:reduce ? 0 : -24*(1-progress))
          .allowsHitTesting(!active).accessibilityHidden(active)
        if let session {
          detail
            .id(session)
            .offset(x:reduce ? 0 : distance)
            .opacity(1 - progress * 0.72)
            .transition(.asymmetric(insertion:reduce ? .opacity : .offset(x:64).combined(with:.opacity),removal:reduce ? .opacity : .offset(x:width * 0.82).combined(with:.opacity)))
            .zIndex(1)
        }
      }.animation(.smooth(duration:reduce ? 0.12 : 0.28),value:active)
        .overlay(alignment:.leading) {
          if let session, canLeave {
            Color.clear.frame(width:22).contentShape(Rectangle())
              .gesture(DragGesture(minimumDistance:7,coordinateSpace:.global)
                .updating($drag) { value,state,transaction in
                  transaction.animation = nil
                  if value.translation.width > abs(value.translation.height) { state = CanvasDrag(session:session,distance:value.translation.width) }
                }.onEnded { value in
                  let dx = value.translation.width
                  if dx > max(20,abs(value.translation.height)) &&
                    (dx > width*0.32 || value.predictedEndTranslation.width > width*0.58) { leave() }
                }).accessibilityHidden(true)
          }
        }
    }
  }
}
private struct CanvasListLayer<Content:View>: View, Equatable {
  let hidden:Bool
  let render:()->Content
  static func == (lhs:Self,rhs:Self) -> Bool { lhs.hidden && rhs.hidden }
  var body:some View { render() }
}

struct AgentConversation: View {
  @Environment(\.chatTipSeen) private var tipSeen
  @StateObject private var box: AgentInbox
  @Environment(\.scenePhase) private var scene
  @State private var query = ""
  @State private var confirmWatch = false
  @State private var confirmWindowSend = false
  @State private var retry = 0
  let duoOpen: Bool
  let focus: String?
  let close: () -> Void
  let fallback: (() -> Void)?
  @State private var pickWindow = false
  @State private var revealed: Bool
  init(
    model: PhoneModel, duoOpen: Bool = false, focus: String?, entering: Bool = false, searchFromWidget: Binding<Bool> = .constant(false), fallback: (() -> Void)? = nil,
    close: @escaping () -> Void
  ) {
    self.duoOpen = duoOpen
    _searchFromWidget = searchFromWidget
    _revealed = State(initialValue: !entering)
    _box = StateObject(wrappedValue: AgentInbox(model))
    self.fallback = fallback
    self.focus = focus
    self.close = close
  }
  @Binding private var searchFromWidget: Bool
  @State private var followedLink = false

  @State private var jump: String?
  @State private var showTimeline = false
  @State private var options = Set<String>()
  private func reminder(_ id: String, _ title: String) -> some View {
    Toggle(title, isOn: Binding(get: { options.contains(id) }, set: { on in
      if on { options.insert(id) } else { options.remove(id) }
    }))
  }
  private var timeline: some View {
    Button { showTimeline = true } label: {
      Image(systemName: "clock.arrow.circlepath").frame(width: 44, height: 44)
    }.accessibilityLabel("提问时间线")
  }
  @State private var hideSidebar = false
  @State private var sidebarSearch = ""
  private var canSwitch: Bool {
    !box.sending && !box.picking && !box.capturingVoice && !box.arming &&
      box.pending == nil && box.files.isEmpty && box.reply.isEmpty &&
      !box.answers.values.contains(where: { !$0.isEmpty })
  }
  private func header(_ layout: CanvasLayout) -> some View {
    HStack(spacing: 0) {
      if let room = box.room {
        if layout.supportsSidebar {
          Button { withAnimation(reduce ? nil : .smooth(duration:0.23)) { hideSidebar.toggle() } } label: {
            Image(systemName:"sidebar.left").frame(width:44,height:44)
          }.accessibilityLabel(hideSidebar ? "展开会话栏" : "收起会话栏")
        }
        let session = box.epoch
        Button {
          closeRoom(session)
        } label: {
          HStack(spacing: 8) {
            Image(systemName: "chevron.left").font(.body.bold())
            Text(room.title).font(.headline).minimumScaleFactor(0.84).lineLimit(1).truncationMode(.tail)
          }.padding(.leading, 6).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }.accessibilityLabel("返回对话列表，" + room.title).disabled(box.sending)
        if room.access == nil && room.liveID == nil && room.agentName != gravityDesktopProvider && !(box.windowsHost && room.desktopTextOnly == true) {
          if room.desktopTextOnly != true && room.agentName != "DeepSeek Harness" { ChatModelButton(box:box) }
          Button {
            options = box.watchOptions
            confirmWatch = true
          } label: {
            Image(systemName: box.watching ? "bell.fill" : "bell").font(.system(size:17,weight:.medium))
              .frame(width:44,height:44)
              .foregroundStyle(box.watching ? Color.red : Color.primary)
          }.disabled(box.arming).accessibilityLabel("任务提醒")
        }
        if room.liveID == nil && (room.canSearch == true || (room.access == nil && !(box.windowsHost && room.desktopTextOnly == true))) { timeline }
        if !room.owned, let fallback {
          Button {
            openCore(room, fallback: fallback)
          } label: { Text("Core").font(.subheadline.bold()).frame(minWidth:40,minHeight:44) }
            .accessibilityLabel("在 Core 选择电脑窗口处理桌面审批")
        }
      } else {
        ModeMark(chat: true, action: close).modifier(ModeTip(eligible: revealed)).padding(.leading, 4).layoutPriority(-1)
        Spacer(minLength: 0)
        Button {
          showSetup = true
        } label: {
          Image(systemName: "slider.horizontal.3").frame(width: 38, height: 44)
        }.accessibilityLabel("工具与接入")
        Button {
          searching.toggle()
          if !searching {
            query = ""
            searchFocus = false
          }
        } label: {
          Image(systemName: searching ? "xmark" : "magnifyingglass").frame(width: 44, height: 44)
        }.accessibilityLabel(searching ? "关闭搜索" : "搜索对话")
        if let account = box.model.historyAccount {
          CanvasWatchButton(directory: WatchIsland.directory, account: account, computers: box.model.computers)
        }
      }
    }.font(.system(size: 19, weight: .medium)).padding(.horizontal, 10).padding(.vertical, 4)
  }
  // Navigation commits synchronously. Interrupted animations must never own room state.
  private func closeRoom(_ session: UUID) {
    guard session == box.epoch, box.room != nil, !box.sending else { return }
    jump = nil
    confirmWindowSend = false
    box.leave()
  }
  private func sidebar(_ width:CGFloat) -> some View {
    let term = sidebarSearch.trimmingCharacters(in:.whitespacesAndNewlines)
    let rows = box.threads.filter { term.isEmpty || ($0.title + $0.preview + $0.label + $0.canvasGroup + ($0.project ?? "")).localizedCaseInsensitiveContains(term) }
    return VStack(alignment:.leading,spacing:12) {
      HStack {
        Text("会话").font(.title2.bold())
        Spacer()
        Text(String(rows.count)).monospacedDigit().foregroundStyle(.secondary)
      }.padding(.horizontal,8)
      HStack {
        Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
        TextField("搜索会话或项目",text:$sidebarSearch)
        if !sidebarSearch.isEmpty {
          Button { sidebarSearch = "" } label: { Image(systemName:"xmark.circle.fill").frame(width:38,height:44) }
            .accessibilityLabel("清空搜索")
        }
      }.padding(.horizontal,12).frame(minHeight:44).background(.white.opacity(0.08),in:RoundedRectangle(cornerRadius:14))
      ScrollView {
        LazyVStack(alignment:.leading,spacing:5) {
          if rows.isEmpty { Text("没有匹配的会话").font(.callout).foregroundStyle(.secondary).padding(10) }
          ForEach(CanvasChronology.ordered(rows)) { item in
              let selected = item.id == box.room?.id
              Button {
                guard canSwitch, !selected else {return}
                jump = nil
                box.open(item)
              } label: {
                HStack(spacing:10) {
                  AgentEmblem(name:item.agentName,size:22)
                  VStack(alignment:.leading,spacing:4) {
                    Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(item.listPreview).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                  }
                  Spacer(minLength:0)
                  if ["approval","input_required"].contains(item.phase) {
                    Image(systemName:"exclamationmark.circle.fill").foregroundStyle(chatAmber).accessibilityLabel("待处理")
                  }
                }.padding(11).frame(maxWidth:.infinity,alignment:.leading)
                  .background(selected ? chatAmber.opacity(0.26) : .clear,in:RoundedRectangle(cornerRadius:15))
                  .contentShape(Rectangle())
              }.disabled(!canSwitch).accessibilityAddTraits(selected ? .isSelected : [])
          }
        }
      }.scrollDismissesKeyboard(.immediately)
      if !canSwitch {
        Text("请先处理当前输入或附件，再切换会话。").font(.caption).foregroundStyle(.secondary)
      }
    }.padding(14).background(.black.opacity(0.38),in:RoundedRectangle(cornerRadius:26))
      .modifier(ChatGlass(radius:26)).padding(.leading,14).padding(.bottom,12).frame(width:width)
  }
  private func content(_ layout:CanvasLayout) -> some View {
    // Keep scrollable cards outside the header hit region on iOS 26.
    VStack(spacing: 0) {
      VStack(spacing: 4) {
        header(layout).modifier(ChatGlass(radius: 18)).padding(.horizontal, layout.size.width < 380 ? 10 : 20)
          .modifier(ModeReveal(shown: revealed, delay: 0))
          .animation(reduce ? nil : .smooth(duration: 0.24), value: box.room?.id)
        if !box.error.isEmpty {
          HStack {
            Text(box.error).font(.footnote)
            Spacer()
            Button("重试") { retry += 1 }.font(.footnote.bold())
          }
          .padding(12).modifier(ChatGlass(radius: 18)).padding(.horizontal, layout.size.width < 380 ? 10 : 20)
        }
      }.zIndex(1)
      stage(layout).frame(maxHeight: .infinity).clipped().contentShape(Rectangle())
    }
  }
  private func stage(_ layout: CanvasLayout) -> some View {
    let session = box.epoch
    return CanvasPages(session:box.room == nil ? nil : session,canLeave:!box.sending,reduce:reduce,leave:{ closeRoom(session) },
      master:CanvasListLayer(hidden:box.room != nil) { list }.equatable(),detail:detail(layout))
  }
  private func openCore(_ room:ChatThread, fallback:@escaping () -> Void) {
    guard let id = room.liveID else { fallback(); return }
    Task {
      do {
        let options = try await box.model.windows()
        guard box.room?.id == room.id else {return}
        guard let target = options.first(where:{$0.id == id && $0.app == room.agentName && String($0.title.prefix(80)) == room.title})
        else { fallback(); return }
        try await box.model.choose(target)
        if box.room?.id == room.id { close() }
      } catch { if box.room?.id == room.id { box.error = error.localizedDescription } }
    }
  }
  private func accessHint(_ item:ChatThread,_ access:String) -> String {
    if item.liveID != nil { return "此窗口仅共享可见文字" }
    if box.windowsHost && item.desktopTextOnly == true { return access }
    if item.agentName != "Claude Code" { return item.agentName + " · " + access }
    if access.contains("目录") { return "请在电脑恢复原项目目录后刷新" }
    if access.contains("命令行") { return "请在电脑打开原 Claude 对话，或安装并登录 Claude Code 命令行后刷新" }
    return "请检查电脑端版本、Claude Code 命令行和原项目目录"
  }
  @ViewBuilder private func detail(_ layout: CanvasLayout) -> some View {
    if let item = box.room {
        AgentMessages(box: box, jump: $jump).id(item.id)
          .safeAreaInset(edge: .bottom, spacing: 0) {
            if let prompt = box.question {
              AgentDecision(box:box,prompt:prompt,layout:layout).id(prompt.id).padding(.horizontal,layout.compactHeight ? 8 : 16)
            } else if let access = item.access {
              HStack {
                Label(accessHint(item,access), systemImage:"eye").font(.footnote)
                if let fallback, !item.owned, item.liveID != nil || item.agentName == "Claude Code" {
                  Button(item.liveID == nil ? "打开 Core" : "在 Core 操作") { openCore(item, fallback:fallback) }
                    .font(.footnote.bold()).fixedSize()
                }
              }.padding().modifier(ChatGlass(radius:22))
            } else {
              AgentComposer(box: box) {
                if item.liveID == nil && (item.desktopTextOnly != true || item.agentName == "Antigravity" || item.agentName == gravityDesktopProvider) {
                  Task { await box.commit(.send) }
                } else {
                  confirmWindowSend = true
                }
              }.id(item.id).disabled(box.restoring).allowsHitTesting(!box.restoring)
            }
          }
    }
  }
  var body: some View {
    GeometryReader { geometry in
      let layout = CanvasLayout(size:geometry.size,tablet:UIDevice.current.userInterfaceIdiom == .pad,duoOpen:duoOpen)
      let side = box.room != nil && !hideSidebar ? layout.sidebar : 0
      HStack(spacing:0) {
        if side > 0 {
          sidebar(side).transition(.move(edge:.leading).combined(with:.opacity))
        }
        content(layout).frame(maxWidth:side > 0 ? 900 : 760)
      }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
      .background {
        ChatDither().ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
      }
      .modifier(ModeTipLayer(target:.core,seen:tipSeen))
      .environment(\.colorScheme, .dark)
      .buttonStyle(.plain).tint(chatAmber)
      .onChange(of: searchFromWidget, initial: true) { _, requested in
        guard requested else { return }
        searchFromWidget = false
        guard !box.sending, !showSetup, !showNew, !showTimeline else { return }
        followedLink = true
        if box.room != nil { closeRoom(box.epoch) }
        filter = ""
        searching = true
        searchFocus = true
      }
      .sheet(isPresented: $showNew) { newChat }
      .sheet(
        isPresented: $showSetup,
        onDismiss: {
          if pickWindow {
            pickWindow = false
            fallback?()
          }
        }
      ) { setup }
      .onChange(of: box.threads.map(\.canvasGroup)) { _, names in
        if box.cursor == nil && !names.contains(filter) { filter = "" }
      }
      .task {
        if !revealed {
          do {
            try await Task.sleep(for: .milliseconds(620))
            revealed = true
          } catch {}
        }
      }
      .task(id: "\(scene == .active)-\(box.epoch)-\(retry)") {
        guard scene == .active else { return }
        while box.loading {
          do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        if box.room == nil {
          if !box.threads.isEmpty { try? await Task.sleep(for:.milliseconds(400)) }
          guard !Task.isCancelled else { return }
          await box.list(focus: followedLink ? nil : focus)
          if !box.threads.isEmpty { followedLink = true }
          while !Task.isCancelled && box.room == nil {
            let active = box.threads.contains { $0.phase == "running" }
            do { try await Task.sleep(for: .seconds(active ? 15 : 60)) } catch { return }
            if !searching && !showSetup && !showNew && (box.windowsHost || !box.project.isEmpty) { await box.list() }
          }
        } else {
          await box.restoreDraft()
          while !Task.isCancelled {
            await box.read()
            let streaming = box.eventCursor != nil && box.room?.phase == "running" && box.pending == nil && !box.sending && !box.loading
            let ms =
              box.readingSuffix && box.error.isEmpty && !box.sending && !box.loading ? 20 :
              streaming && box.error.isEmpty ? 100 :
              box.error.isEmpty
              ? (box.room?.phase == "running" || (box.pending != nil && !box.uncertain) || box.waitingForDesktop ? 450 : (box.room?.agentName == "Codex" ? 1500 : 3500)) : 6000
            do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
          }
        }
      }
      .task(id: box.epoch) {
        guard box.room != nil else { return }
        do { try await Task.sleep(for:.milliseconds(275)) } catch { return }
        if box.room?.agentName != "DeepSeek Harness" && box.room?.desktopTextOnly != true && (!box.windowsHost || box.room?.owned == true) && box.room?.liveID == nil && box.room?.agentName != gravityDesktopProvider { await box.loadOptions() }
      }
      .task(id: box.epoch) {
        if box.room != nil && box.room?.liveID == nil && box.room?.agentName != gravityDesktopProvider && box.room?.access == nil && !(box.windowsHost && box.room?.desktopTextOnly == true) { await box.watch(change: false) }
      }
      .onDisappear { box.save() }
      .onChange(of: scene) { _, state in if state != .active { box.save() } }
      .sheet(isPresented: $showTimeline) {
        AgentQuestions(box: box) { id in showTimeline = false; jump = id }
          .modifier(CanvasHalfSheet())
      }
      .sheet(isPresented: $confirmWatch) {
        NavigationStack {
          Form {
            Section {
              reminder("completed","本轮回复完成")
              reminder("approval","需要审批或确认")
              reminder("input","需要补充信息")
              reminder("failure","任务失败")
            } footer: { Text("关注有效期 24 小时，沿用任务提醒额度。") }
            if box.watching {
              Button("取消全部关注", role: .destructive) {
                confirmWatch = false
                Task { await box.watch(change: true) }
              }
            }
          }.navigationTitle("任务提醒").navigationBarTitleDisplayMode(.inline)
          .toolbar {
            Button("保存") {
              let choice = options
              confirmWatch = false
              Task { await box.watch(change: true, options: choice) }
            }.disabled(options == box.watchOptions)
          }
        }.tint(chatAmber).modifier(CanvasHalfSheet())
      }
      .confirmationDialog(box.windowsHost && box.room?.desktopTextOnly == true ? "继续此电脑会话？" : "发送到当前电脑窗口？", isPresented: $confirmWindowSend, titleVisibility: .visible)
    {
      Button("发送") { Task { await box.commit(.send) } }
      Button("取消", role: .cancel) {}
    } message: {
      Text(box.room?.title ?? "")
    }
  }
  @State private var showSetup = false
  @State private var showNew = false
  @State private var selectedProject = ""
  @State private var selectedProvider = ""
  @State private var filter = ""
  private var visible: [ChatThread] {
    box.threads.filter { $0.matchesCanvasFilter(filter) }
  }
  @State private var deckID: String?
  @State private var searching = false
  @FocusState private var searchFocus: Bool
  @Environment(\.accessibilityReduceMotion) private var reduce
  private var list: some View {
    let now = Int(Date().timeIntervalSince1970)
    let ordered = CanvasChronology.ordered(visible,now:now)
    let featured = CanvasChronology.featured(ordered)
    let featuredIDs = Set(featured.map(\.id))
    let rest = ordered.filter { item in
      searching ? query.isEmpty || (item.title + item.preview + item.label + item.canvasGroup + (item.project ?? "")).localizedCaseInsensitiveContains(query)
        : !featuredIDs.contains(item.id)
    }
    return VStack(spacing: 0) {
        if searching {
          TextField("搜索已载入的对话", text: $query).focused($searchFocus)
            .padding(.horizontal, 18).frame(height: 48).modifier(ChatGlass(radius: 24))
            .padding(.horizontal, 20).padding(.top, 10).task {
              await Task.yield()
              searchFocus = true
            }
        }
      ZStack {
      ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        Color.clear.frame(height: 14)
        if !searching && !featured.isEmpty {
          ScrollView(.horizontal) {
            HStack(spacing: 12) {
              ForEach(featured) { item in
                Button {
                  box.open(item)
                } label: {
                  hero(item)
                }
                .containerRelativeFrame(.horizontal)
                .scrollTransition { view, phase in
                  view.scaleEffect(reduce || phase.isIdentity ? 1 : 0.96)
                }
              }
            }.scrollTargetLayout()
          }.contentMargins(.horizontal, 20, for: .scrollContent).scrollTargetBehavior(
            .viewAligned
          ).scrollIndicators(.hidden).scrollPosition(id: $deckID)
            .modifier(ModeReveal(shown: revealed, delay: 0.35))
          if featured.count > 1 {
            HStack(spacing: 5) {
              ForEach(featured.prefix(8)) { f in
                Capsule().fill(
                  Color.primary.opacity((deckID ?? featured.first?.id) == f.id ? 0.86 : 0.16)
                ).frame(width: (deckID ?? featured.first?.id) == f.id ? 20 : 6, height: 5)
              }
              if featured.count > 8 { Text("\(featured.count) 项").font(.caption) }
            }.frame(maxWidth: .infinity).padding(.top, 14).accessibilityLabel("左右滑动查看任务")
          }
        }
        if searching && rest.isEmpty && !box.loading {
          Text("没有匹配的对话").foregroundStyle(.secondary).padding(22)
        }
        ForEach(rest) { item in
            let timestamp = CanvasChronology.timestamp(item,now:now)
            Button {
              box.open(item)
            } label: {
              HStack(alignment: .top, spacing: 12) {
                AgentEmblem(name: item.canvasGroup, size: 25).padding(.top, 1)
                VStack(alignment: .leading, spacing: 5) {
                  HStack {
                    Text(item.title).font(.headline).lineLimit(1)
                    Spacer(minLength: 4)
                    if item.liveID != nil {
                      Text("当前窗口").font(.caption2).foregroundStyle(chatAmber)
                    } else if item.phase == "failed" {
                      Text("失败").font(.caption).foregroundStyle(chatAmber)
                    } else if let access = item.access {
                      Text(access).font(.caption2).lineLimit(1)
                    } else if timestamp > 0 {
                      Text(
                        Date(timeIntervalSince1970: TimeInterval(timestamp)), style: .relative
                      ).font(.caption2).foregroundStyle(.secondary)
                    }
                  }
                  Text(
                    item.listPreview
                  )
                  .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
              }.padding(.vertical, 16).contentShape(Rectangle()).accessibilityLabel(
                item.label + " " + item.title)
            }.padding(.horizontal, 18).modifier(ChatGlass(radius: 24)).padding(.horizontal, 20)
              .padding(.vertical, 4)
              .modifier(ModeReveal(shown: revealed, delay: 0.65))
        }
        if box.cursor != nil && !box.loading {
          Button("更多对话") { Task { await box.list(next: true) } }.padding().disabled(box.loading)
        }
        if box.threads.isEmpty && !box.loading && !searching {
          VStack(alignment: .leading, spacing: 18) {
            Image("PulseMark").renderingMode(.template).resizable().scaledToFit().frame(
              width: 46, height: 42)
            Text(box.project.isEmpty ? "连接你的工作区" : "开始第一段对话").font(.title2.bold())
            if box.project.isEmpty {
              Label("打开电脑端 Sharkode 设置", systemImage: "1.circle")
              Label(box.windowsHost ? "进入「连接与隐私」，允许 Canvas" : "进入「连接与隐私」里的 AI 对话", systemImage: "2.circle")
              Label(box.windowsHost ? "查看其他应用请开启「共享其他 AI 窗口与摘要」" : "开启自动发现或选择手动接入", systemImage: "3.circle")
            } else {
              Text("按住说话或用键盘写下任务。发送前，你可以先修改文字。").foregroundStyle(.secondary)
            }
          }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).padding(22)
            .modifier(ChatGlass(radius: 28)).padding(.horizontal, 20)
        } else if box.loading && box.threads.isEmpty {
          ProgressView("正在读取电脑 上的对话…").frame(maxWidth: .infinity).padding(30)
        }
      }
    }.modifier(ModeReveal(shown: revealed, delay: 0.2)).scrollDismissesKeyboard(.immediately)
      .refreshable { await box.list() }
      .id(filter)
      .transition(reduce ? .opacity : .asymmetric(
        insertion:.offset(y:18).combined(with:.opacity),
        removal:.offset(y:-12).combined(with:.opacity)))
    }.animation(reduce ? .linear(duration:0.15) : .smooth(duration:0.36),value:filter)
      .onChange(of: filter) { _, _ in deckID = nil }
      .overlay {
        if !box.threads.isEmpty && !searching && revealed {
          AgentFan(threads: box.threads, selection: $filter)
        }
      }
      .frame(maxHeight: .infinity).clipped().contentShape(Rectangle())
        Button {
          if box.project.isEmpty {
            retry += 1
          } else if box.providers.isEmpty {
            showSetup = true
          } else if box.workspaces.isEmpty && box.providers == ["Codex"] && box.project != "全部项目" {
            Task { await box.create() }
          } else if box.workspaces.isEmpty && !box.providers.contains(gravityDesktopProvider) {
            showSetup = true
          } else {
            selectedProvider = box.workspaces.isEmpty ? gravityDesktopProvider : (box.providers.contains(filter) ? filter : box.providers.first ?? "")
            selectedProject =
              visible.compactMap(\.workspace).first(where: { id in
                box.workspaces.contains { $0.id == id }
              }) ?? box.workspaces.first?.id ?? ""
            showNew = true
          }
        } label: {
          Label(
            box.project.isEmpty
              ? "重新检测"
              : box.providers.isEmpty || (box.workspaces.isEmpty && box.project == "全部项目" && !box.providers.contains(gravityDesktopProvider))
                ? "工具与接入" : "新对话",
            systemImage: box.project.isEmpty ? "arrow.clockwise" : "plus"
          ).font(.headline).frame(maxWidth: .infinity).frame(
            height: 56
          )
        }.buttonStyle(StationActionStyle()).modifier(ModeReveal(shown: revealed, delay: 0.48))
          .disabled(box.loading).padding(.horizontal, 20).padding(.vertical, 12).shadow(
            color: .black.opacity(0.28), radius: 8, y: 3)
      }
  }
  private var setup: some View {
    NavigationStack {
      List {
        Section("可新建对话") {
          ForEach(box.providers, id: \.self) { p in Label(p, systemImage: "checkmark.circle") }
          if box.providers.isEmpty { Text("还没有可用的工具") }
        }
        if !box.detected.isEmpty {
          Section("其他工具") { ForEach(box.detected, id: \.self) { Text($0) } }
        }
        Section("手动接入") {
          Text(box.windowsHost ? "在 Windows 端「连接与隐私」允许 Canvas。查看 Antigravity 等应用时，开启「共享其他 AI 窗口与摘要」，打开目标窗口后刷新。查看命令行工具的历史会话，请开启「启动本机 ACP 工具并共享会话」。发送消息需另行授权。续聊本机 Claude Code 会话请单独开启「允许 Claude Code 续聊」。" : "在 Mac 的 Sharkode Host 设置中打开「连接与隐私 → AI 对话」。开启自动发现，或在「手动接入」添加项目、ACP 程序或 JSONL 记录。")
          Text("项目文件夹可用于新建对话。只能读取摘要的工具无法直接续聊。")
          if fallback != nil {
            Button {
              pickWindow = true
              showSetup = false
            } label: {
              Label("切换到远控并选择应用窗口", systemImage: "macwindow")
            }
            Text("适用于没有消息接口的应用。此方式需要传输画面，不会导入历史。").font(.footnote).foregroundStyle(.secondary)
          }
          Button("重新扫描") {
            showSetup = false
            retry += 1
          }
        }
      }.navigationTitle("工具与接入").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("完成") { showSetup = false } }
    }.presentationDetents([.medium, .large])
  }
  private var newChat: some View {
    NavigationStack {
      List {
        Section("使用工具") {
          Picker("工具", selection: $selectedProvider) {
            ForEach(box.providers, id: \.self) { name in
              HStack {
                AgentEmblem(name: name)
                Text(name)
              }.tag(name)
            }
          }.pickerStyle(.inline).labelsHidden()
        }
        if selectedProvider == gravityDesktopProvider {
          Section { Text("首条消息会创建独立会话，不关联项目。电脑开启正文共享后可读取本地回复。启用 Antigravity 的 Sharkode Canvas 后台组件后可在此续聊。") }
        } else {
          Section("工作目录") {
            ForEach(box.workspaces) { p in
              Button {
                selectedProject = p.id
              } label: {
                HStack {
                  Image(systemName: "folder")
                  Text(p.name)
                  Spacer()
                  if p.id == selectedProject { Image(systemName: "checkmark") }
                }
              }
            }
          }
        }
      }.navigationTitle("新对话").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("取消") { showNew = false } }
          ToolbarItem(placement: .confirmationAction) {
            Button("创建") {
              showNew = false
              Task { await box.create(workspace: selectedProvider == gravityDesktopProvider ? nil : selectedProject, provider: selectedProvider) }
            }.disabled((selectedProject.isEmpty && selectedProvider != gravityDesktopProvider) || selectedProvider.isEmpty)
          }
        }
    }
  }
  private func hero(_ item: ChatThread) -> some View {
    let status =
      [
        "approval": "需要审批", "input_required": "等待补充", "running": "正在执行", "failed": "任务失败",
        "turn_finished": "已完成",
      ][item.phase] ?? item.access
    return VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        AgentEmblem(name: item.canvasGroup, size: 23)
        Text(item.project ?? item.agentName).font(.subheadline.weight(.medium)).lineLimit(1)
          .foregroundStyle(.white.opacity(0.80))
        Spacer()
        if item.liveID != nil {
          Text("当前窗口").font(.caption).foregroundStyle(chatAmber)
        } else if let status {
          Circle().fill(chatAmber).frame(width: 7, height: 7)
          Text(status).font(.caption.bold()).lineLimit(1)
        } else {
          Text(Date(timeIntervalSince1970: TimeInterval(item.updated)), style: .relative).font(
            .caption
          ).foregroundStyle(.secondary)
        }
      }
      Text(item.title).font(.title3.bold()).lineLimit(2)
        .multilineTextAlignment(.leading)
      if !item.preview.isEmpty {
        Text(item.preview).font(.subheadline).foregroundStyle(.white.opacity(0.78)).lineLimit(1)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.white).padding(20).modifier(
      ChatGlass(radius: 24)
    )
    .accessibilityLabel(item.label + " " + item.title + " " + (status ?? ""))
  }
}
// Keep the system sheet glass on iOS 26. A custom presentation background
// would replace it. Older systems use a translucent material instead.
private struct CanvasWatchButton: View {
  @ObservedObject var directory: WatchDirectory
  let account: String
  let computers: [PairedComputer]
  @State private var presented = false

  var body: some View {
    let active = directory.owner == account && !directory.items.isEmpty
    Button { presented = true } label: {
      Image(systemName: active ? "bell.fill" : "bell")
        .foregroundStyle(active ? Color.red : Color.primary)
        .frame(width: 44, height: 44)
    }
    .accessibilityLabel("全局关注")
    .sheet(isPresented: $presented) {
      NavigationStack {
        Form {
          WatchedWindowsSection(directory: directory, account: account, computers: computers)
            .id(account)
        }
        .navigationTitle("全局关注")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("完成") { presented = false }
          }
        }
      }
      .modifier(CanvasHalfSheet())
    }
  }
}

private struct CanvasHalfSheet: ViewModifier {
  func body(content: Content) -> some View {
    let sheet = content
      .scrollContentBackground(.hidden)
      .presentationDetents([.medium, .large])
      .presentationDragIndicator(.visible)
    if #available(iOS 26.0, *) {
      sheet
    } else {
      sheet.presentationBackground(.ultraThinMaterial)
    }
  }
}

private struct AgentQuestions: View {
  @ObservedObject var box: AgentInbox
  let select: (String) -> Void
  @State private var rows = [ChatLine]()
  @State private var message = ""
  @State private var busy = true
  @State private var retry = 0
  @State private var query = ""
  @State private var more = false
  @State private var loadedQuery: String?
  @State private var searchBefore: String?
  @Environment(\.dismiss) private var dismiss
  private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
  var body: some View {
    NavigationStack {
      List {
        if box.room?.canSearch == true {
          HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索提问和回答", text: $query).autocorrectionDisabled()
            if !query.isEmpty {
              Button { query = "" } label: { Image(systemName:"xmark.circle.fill") }
                .buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
          }
        }
        if loadedQuery == term {
          ForEach(rows) { row in
            Button { select(row.id) } label: {
              VStack(alignment:.leading, spacing:4) {
                if !term.isEmpty { Text(row.role == "user" ? "我" : "助手").font(.caption).foregroundStyle(.secondary) }
                Text(row.text).lineLimit(4).foregroundStyle(.primary)
              }
            }
          }
        }
        if busy { ProgressView() }
        else if !message.isEmpty {
          Text(message)
          Button("重试") { retry += 1 }
        } else if more {
          Button(term.isEmpty ? "加载更早记录" : "继续搜索更早记录") { retry += 1 }
        } else if rows.isEmpty { Text(term.isEmpty ? "此工具暂无可读取的提问" : "未找到相关消息") }
      }.navigationTitle(term.isEmpty ? "提问时间线" : "搜索会话").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("完成") { dismiss() } }
    }.task(id: "\(retry)/\(term)") {
      let search = term
      if loadedQuery != search { rows = []; more = false; searchBefore = nil; loadedQuery = search }
      busy = true
      message = ""
      defer { if !Task.isCancelled { busy = false } }
      do {
        if !search.isEmpty && rows.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
        let page = try await box.questions(before: searchBefore ?? rows.last?.id, query: search)
        guard !Task.isCancelled, search == term else { return }
        var ids = Set(rows.map(\.id))
        let newRows = page.lines.filter { ids.insert($0.id).inserted }
        rows += newRows
        more = page.more && (!newRows.isEmpty || page.searchBefore != nil && page.searchBefore != searchBefore)
        searchBefore = page.searchBefore
      } catch { if !Task.isCancelled { message = error.localizedDescription } }
    }
  }
}

private struct ReplyBlock: Identifiable {
  let id:Int
  var body = AttributedString()
  var heading = 0
  var code = false
  var language = ""
  var marker = ""
  var quote = false
  var indent = 0
  var cells = [[AttributedString]]()
  var tableText:String {
    cells.map { row in row.map { String($0.characters) }.joined(separator:"\t") }.joined(separator:"\n")
  }

  // Host previews can end in the middle of a Markdown span or URL.
  // Keep the actual conversation untouched, including code and link targets.
  static func summary(_ source:String) -> String {
    let clipped = String(source.prefix(512))
    let parts = parse(clipped).flatMap { block -> [String] in
      if !block.cells.isEmpty {
        return block.cells.map { row in row.map { String($0.characters) }.joined(separator:" · ") }
      }
      var line = String(block.body.characters)
      if !block.code && !block.body.runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) {
        line = line.replacingOccurrences(of:#"!?\[([^\]\n]+)\]\([^\n]*$"#,with:"$1",options:.regularExpression)
          .replacingOccurrences(of:#"^!?\[([^\]\n]+$)"#,with:"$1",options:.regularExpression)
          .replacingOccurrences(of:#"(?<![\p{L}\p{N}])(?:\*{1,3}|_{1,3}|~~|\x60{1,3})(?=\S)"#,with:"",options:.regularExpression)
      }
      return [line]
    }
    let plain = parts.joined(separator:" ").split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
    return String(plain.prefix(100))
  }

  // AX/UIA extracts also contain plain control labels. Preserve them unless markup survived.
  static func hasMarkup(_ text:String) -> Bool {
    text.utf8.count <= 32768 && text.range(of:#"(?m)^ {0,3}(?:#{1,6} |[-+*>] |[0-9]+\. |`{3}|~{3}|\|? *:?-{3,}:? *\|)|\*\*[^*\n]+\*\*|\[[^\]\n]+\]\(https?://|`[^`\n]+`"#,options:.regularExpression) != nil
  }
  static func parse(_ source:String) -> [ReplyBlock] {
    let plain = { [ReplyBlock(id:0,body:AttributedString(source))] }
    guard source.utf8.count <= 32768 else { return plain() }
    guard let parsed = try? AttributedString(markdown:source, options:.init(interpretedSyntax:.full,failurePolicy:.returnPartiallyParsedIfPossible)) else {
      return [ReplyBlock(id:0,body:AttributedString(source))]
    }
    var output = [ReplyBlock]()
    var previousListItem:Int?
    var runs = 0
    for run in parsed.runs {
      runs += 1
      guard runs <= 512, output.count < 100 else { return plain() }
      let parts = run.presentationIntent?.components ?? []
      var id = parts.first?.identity ?? 0
      var columns = 0
      var row:Int?
      var cell:Int?
      var ordered = false
      var depth = 0
      var candidate = ReplyBlock(id:id)
      for part in parts {
        switch part.kind {
        case .header(let level): candidate.heading = level
        case .codeBlock(let language): candidate.code = true; candidate.language = language ?? ""
        case .blockQuote: candidate.quote = true
        case .orderedList: if depth == 0 { ordered = true }; depth += 1
        case .unorderedList: depth += 1
        case .table(let spec): columns = spec.count; id = part.identity
        case .tableRow(let n): row = n
        case .tableHeaderRow: row = 0
        case .tableCell(let n): cell = n
        default: break
        }
      }
      if output.last?.id != id {
        for part in parts {
          if case .listItem(let number) = part.kind {
            if previousListItem != part.identity { candidate.marker = ordered ? String(number) + "." : "•" }
            candidate.indent = max(0,depth-1)
            previousListItem = part.identity
            break
          }
        }
        output.append(columns > 0 ? ReplyBlock(id:id) : candidate)
      }
      let index = output.count-1
      var text = AttributedString(parsed[run.range])
      text.presentationIntent = nil
      if let url = text.link, !["https","http","mailto"].contains(url.scheme?.lowercased() ?? "") { text.link = nil }
      if columns > 0 {
        // Foundation omits empty cells and splits inline styles into multiple runs.
        guard let r = row, let c = cell, (0..<columns).contains(c), r >= 0,
              columns <= 64, r < 1024 / columns else { return plain() }
        while output[index].cells.count <= r {
          output[index].cells.append(Array(repeating:AttributedString(),count:columns))
        }
        output[index].cells[r][c].append(text)
      } else { output[index].body.append(text) }
    }
    return output
  }
}

private struct AgentRichReply: View, Equatable {
  let source:String
  @State private var blocks: [ReplyBlock] = []
  @State private var rendered: String?
  static func == (lhs:Self,rhs:Self) -> Bool { lhs.source == rhs.source }
  @ViewBuilder private func block(_ part:ReplyBlock) -> some View {
    if part.code {
      VStack(alignment:.leading,spacing:8) {
        HStack {
          Text(part.language.isEmpty ? "代码" : part.language).font(.caption).foregroundStyle(.secondary)
          Spacer()
          Button("复制",systemImage:"doc.on.doc") { UIPasteboard.general.string = String(part.body.characters) }.font(.caption)
        }
        ScrollView(.horizontal,showsIndicators:false) {
          Text(verbatim:String(part.body.characters)).font(.system(.footnote,design:.monospaced)).fixedSize()
        }
      }.padding(12).background(.black.opacity(0.36),in:RoundedRectangle(cornerRadius:13))
    } else if !part.cells.isEmpty {
      ReplyTable(part:part)
    } else {
      HStack(alignment:.firstTextBaseline,spacing:8) {
        if part.quote { Capsule().fill(chatAmber).frame(width:3).accessibilityHidden(true) }
        if !part.marker.isEmpty { Text(part.marker).foregroundStyle(chatAmber) }
        Text(part.body).font(part.heading == 0 ? .body : part.heading == 1 ? .title2.bold() : part.heading == 2 ? .title3.bold() : .headline)
          .lineSpacing(4).fixedSize(horizontal:false,vertical:true)
      }.padding(.leading,CGFloat(min(part.indent,5))*12)
        .foregroundStyle(part.quote ? Color.secondary : Color.primary)
    }
  }
  var body:some View {
    VStack(alignment:.leading,spacing:11) {
      if rendered != source || blocks.isEmpty {
        Text(verbatim:source)
      } else {
        ForEach(blocks.indices,id:\.self) { index in block(blocks[index]) }
      }
    }.frame(maxWidth:.infinity,alignment:.leading)
      .task(id:source) {
        guard rendered != source, source.utf8.count <= 32768 else { return }
        do { try await Task.sleep(for:.milliseconds(140)) } catch { return }
        let result = await Task.detached(priority:.userInitiated) { ReplyBlock.parse(source) }.value
        guard !Task.isCancelled else { return }
        blocks = result.isEmpty ? [ReplyBlock(id:0,body:AttributedString(source))] : result
        rendered = source
      }
  }
}

private struct ReplyTable: View {
  @State private var viewport:CGFloat = 0
  let part:ReplyBlock
  @ScaledMetric(relativeTo:.subheadline) private var unit:CGFloat = 15
  private var widths:[CGFloat] {
    (part.cells.first ?? []).indices.map { column in
      var length = 5
      for row in part.cells {
        var width = 0
        for ch in row[column].characters.prefix(36) {
          width += ch.isASCII ? 1 : 2
        }
        length = max(length,width)
      }
      return min(17,max(5,CGFloat(length)*0.56)) * unit
    }
  }
  var body:some View {
    let sizes = widths
    VStack(alignment:.leading,spacing:0) {
      HStack {
        Label("\(sizes.count) 列",systemImage:"tablecells").foregroundStyle(.secondary)
        Spacer()
        Button("复制表格",systemImage:"doc.on.doc") { UIPasteboard.general.string = part.tableText }
      }.font(.caption).padding(10)
      Divider()
      ScrollView(.horizontal) {
        VStack(alignment:.leading,spacing:0) {
          ForEach(part.cells.indices,id:\.self) { i in
            HStack(alignment:.top,spacing:0) {
              ForEach(sizes.indices,id:\.self) { j in
                Text(part.cells[i][j])
                  .font(i == 0 ? .subheadline.bold() : .subheadline)
                  .lineSpacing(3).lineLimit(nil)
                  .fixedSize(horizontal:false,vertical:true)
                  .frame(width:sizes[j],alignment:.topLeading)
                  .clipped()
                  .padding(.horizontal,12).padding(.vertical,10)
              }
            }.fixedSize(horizontal:false,vertical:true)
              .background(.white.opacity(i == 0 ? 0.11 : i.isMultiple(of:2) ? 0.035 : 0))
              .overlay(alignment:.bottom) { Divider() }
          }
        }.padding(.bottom,4)
      }
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport = $0 }
      if viewport > 0 && sizes.reduce(0, +) + CGFloat(sizes.count) * 24 > viewport + 1 {
        Label("左右滑动查看其余列",systemImage:"arrow.left.and.right")
          .font(.caption2).foregroundStyle(.secondary)
          .padding(.horizontal,12).padding(.bottom,8)
      }
    }.background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:12))
      .clipShape(RoundedRectangle(cornerRadius:12))
  }
}

private struct ConversationMist: View {
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var glow = false
  var body:some View {
    VStack(alignment:.leading,spacing:26) {
      ForEach(0..<3,id:\.self) { i in
        VStack(alignment:.leading,spacing:14) {
          ForEach(0..<(i == 1 ? 2 : 4),id:\.self) { n in
            Capsule().fill(.white.opacity(0.22)).frame(height:10).padding(.trailing,n == 0 ? 76 : n == 3 ? 110 : 12)
          }
        }.padding(20).background(.white.opacity(0.065),in:RoundedRectangle(cornerRadius:20))
          .padding(i == 1 ? .leading : .trailing,i == 1 ? 76 : 26)
      }
      Spacer()
    }.padding(20).blur(radius:12).opacity(glow ? 0.68 : 0.38)
      .onAppear { if !reduce { withAnimation(.easeInOut(duration:1.1).repeatForever(autoreverses:true)) { glow = true } } }
      .accessibilityElement(children:.ignore).accessibilityLabel("正在载入对话").allowsHitTesting(false)
  }
}
private struct MessageDestination:PreferenceKey {
  static var defaultValue:Anchor<CGRect>? { nil }
  static func reduce(value:inout Anchor<CGRect>?,nextValue:()->Anchor<CGRect>?) {
    if let next = nextValue() { value = next }
  }
}

private struct MessageFlight:View {
  let flight:AgentInbox.Flight
  let target:CGRect
  let finish:()->Void
  @State private var moving = false
  var body:some View {
    GeometryReader { geo in
      let local = geo.frame(in:.global)
      Text(verbatim:flight.text).padding(.horizontal,15).padding(.vertical,11)
        .frame(width:target.width,height:target.height,alignment:.topLeading)
        .background(Color.black.opacity(0.65),in:RoundedRectangle(cornerRadius:18,style:.continuous))
        .mask(RoundedRectangle(cornerRadius:18).frame(height:moving ? target.height : min(48,target.height)))
        .scaleEffect(moving ? 1 : 0.88)
        .position(x:moving ? target.midX : flight.origin.midX-local.minX,
                  y:moving ? target.midY : flight.origin.midY-local.minY)
        .task {
          await Task.yield()
          guard !Task.isCancelled else {return}
          withAnimation(.spring(duration:0.42,bounce:0.06)) { moving = true } completion: { finish() }
        }
    }.allowsHitTesting(false).accessibilityHidden(true)
  }
}

private struct ReadingPhase:ViewModifier {
  @Binding var viewport:CGFloat
  @Binding var scrolling:Bool
  @Binding var follow:Bool
  @Binding var pulling:Bool
  @Binding var atTop:Bool
  func body(content:Content) -> some View {
    if #available(iOS 18,*) {
      content.defaultScrollAnchor(.bottom,for:.initialOffset).defaultScrollAnchor(follow && !pulling && !scrolling ? .bottom : nil,for:.sizeChanges).onScrollGeometryChange(for:CGFloat.self) { $0.containerSize.height } action: { _,height in
        viewport = height
      }.onScrollPhaseChange { _,phase,context in
        scrolling = phase != .idle
        if phase == .idle {
          let g = context.geometry
          atTop = g.contentOffset.y <= -g.contentInsets.top + 32
          follow = g.contentOffset.y + g.contentInsets.top + g.containerSize.height >= g.contentSize.height - 32
          if !atTop { pulling = false }
        }
      }
    } else {
      content.onGeometryChange(for:CGFloat.self) { $0.size.height } action: { viewport = $0 }
        .simultaneousGesture(DragGesture().onChanged { _ in scrolling = true }.onEnded { _ in scrolling = false })
    }
  }
}

private struct AgentMessages: View {
  @State private var pinEntry = true
  @State private var starting = true
  private var waiting:Bool { box.lines.isEmpty && box.error.isEmpty && starting }
  @ObservedObject var box: AgentInbox
  @Binding var jump: String?
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var follow = true
  @State private var seen = false
  @State private var scrolling = false
  @State private var viewport:CGFloat = 0
  @State private var restore:(String,CGFloat)?
  @State private var firstFrame = CGRect.zero
  @State private var landed:UUID?
  @State private var atTop = false
  @State private var forwarding: ChatLine?
  private var displayed:[ChatLine] {
    if let line = box.optimistic { return box.lines + [line] }
    return box.lines
  }
  private var destination:String? {
    guard let f = box.flight, !reduce, !f.origin.isEmpty, landed != f.id else {return nil}
    return displayed.last(where:{$0.role == "user"})?.id
  }
  @State private var pulling = false
  @State private var fetching = false
  private func earlier() async -> Bool {
    let room = box.room?.id
    while box.loading && !Task.isCancelled {
      try? await Task.sleep(for: .milliseconds(80))
    }
    guard !Task.isCancelled, room == box.room?.id, box.more, !box.sending else { return false }
    let first = box.lines.first?.id
    await box.read(older: true)
    return room == box.room?.id && first != box.lines.first?.id
  }
  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 16) {
          ProgressView().controlSize(.small).frame(maxWidth:.infinity).opacity(box.more ? 1 : 0)
            .id("history-start").accessibilityHidden(!box.more)
            .onAppear { atTop = true }
            .onDisappear { atTop = false }
          if box.lines.isEmpty && !waiting && box.notice.isEmpty {
            VStack(spacing:12) {
              Text(box.loading ? "正在读取电脑上的对话…" : box.error.isEmpty ? "暂无消息" : "读取对话失败")
              if !box.loading {
                Button("重新加载") { Task { await box.read() } }
              }
            }.font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity)
          }
          let firstID = box.lines.first?.id
          let targetID = destination
          ForEach(displayed) { line in
            VStack(alignment:.leading,spacing:0) {
              if line.role == "user" {
                Text(verbatim: line.text).padding(.horizontal, 15).padding(.vertical, 11)
                  .background(
                    Color.black.opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                  )
                  .anchorPreference(key:MessageDestination.self,value:.bounds) { line.id == targetID ? $0 : nil }
                  .opacity(line.id == targetID ? 0 : 1)
                  .padding(.leading, 32).frame(maxWidth: .infinity, alignment: .trailing)
              } else if line.role == "window" {
                Group {
                  if ReplyBlock.hasMarkup(line.text) {
                    AgentRichReply(source:line.text).equatable()
                  } else {
                    Text(verbatim:line.text)
                  }
                }.padding(14).modifier(ChatGlass(radius:20))
              } else if line.role == "tool" {
                DisclosureGroup {
                  Text(verbatim: line.text).font(.system(.footnote, design: .monospaced)).padding(
                    .vertical, 6)
                } label: {
                  Label(
                    line.text.hasPrefix("命令")
                      ? "命令详情" : line.text.hasPrefix("任务进度") ? "任务进度" : "文件变更",
                    systemImage: "chevron.left.forwardslash.chevron.right"
                  ).font(.subheadline).foregroundStyle(.secondary)
                }
              } else {
                VStack(alignment: .leading, spacing: 9) {
                  HStack(spacing: 7) {
                    AgentEmblem(name: box.room?.agentName ?? "", size: 22)
                    Text(box.room?.agentName ?? "助手").font(.subheadline.bold())
                  }
                  AgentRichReply(source:line.text).equatable()
                }.padding(14).modifier(ChatGlass(radius: 20))
              }
            }.contextMenu {
              if line.role != "tool" && !line.text.isEmpty {
                Button("选取文字转发",systemImage:"arrowshape.turn.up.right") { forwarding = line }
              }
            }.id(line.id)
              .onGeometryChange(for:CGRect.self) { geo in
                line.id == firstID ? geo.frame(in:.scrollView) : .zero
              } action: { frame in
                if frame != .zero && line.id == box.lines.first?.id { firstFrame = frame }
              }
          }
          if !box.notice.isEmpty && !box.notice.contains("草稿已保留") {
            Text(box.notice).font(.callout).foregroundStyle(.secondary)
          }

          if box.room?.phase == "running" {
            HStack {
              ProgressView().controlSize(.small)
              Text(box.room?.agentName == "Codex" && box.room?.liveID == nil
                ? (box.room?.turn == nil ? "电脑正在执行" : "正在执行 · 可直接补充")
                : (box.room?.owned == false ? "电脑正在执行 · 同步中" : "正在执行")).foregroundStyle(.secondary)
              Spacer()
              if box.room?.turn != nil {
                Button("停止") { Task { await box.commit(.interrupt) } }.disabled(box.sending)
              }
            }.font(.subheadline)
          }
          Color.clear.frame(height: 1).id("end").onAppear { if !scrolling && !fetching { follow = true } }.onDisappear {
            follow = false
          }
        }.scrollTargetLayout().textSelection(.enabled).padding(.horizontal, 20).padding(.top, 18)
      }.scrollDismissesKeyboard(.interactively)
        .sheet(item:$forwarding) { line in
          ForwardPanel(box:box, source:box.room?.id ?? "", message:line.text)
        }
        .modifier(ReadingPhase(viewport:$viewport,scrolling:$scrolling,follow:$follow,pulling:$pulling,atTop:$atTop))
        .overlayPreferenceValue(MessageDestination.self) { anchor in
          if let anchor, let flight = box.flight, landed != flight.id {
            GeometryReader { geo in
              MessageFlight(flight:flight,target:geo[anchor]) { landed = flight.id }.id(flight.id)
            }
          }
        }
        .task(id:box.flight?.id) {
          guard let flight = box.flight else { return }
          pinEntry = false
          follow = true; pulling = false
          proxy.scrollTo("end",anchor:.bottom)
          do { try await Task.sleep(for:.milliseconds(650)) } catch {return}
          landed = flight.id
        }
        .overlay { if waiting { ConversationMist().allowsHitTesting(false).transition(.opacity) } }
        .animation(.easeOut(duration:0.18),value:waiting)
        .onChange(of:box.loading) { _, busy in if !busy { starting = false } }
        .task {
          guard box.lines.isEmpty else { starting = false; return }
          do { try await Task.sleep(for:.seconds(4)) } catch { return }
          starting = false
        }
        .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { value in
          if pinEntry { pinEntry = false }
          if value.translation.height > 5 && !fetching { pulling = true }
          if value.translation.height < -5 { pulling = false }
        })
        .task(id: atTop && pulling && !scrolling && box.more && jump == nil) {
          guard atTop, pulling, !scrolling, box.more, jump == nil, !fetching else { return }
          let delay:Int
          if #available(iOS 18,*) { delay = 45 } else { delay = 400 }
          do { try await Task.sleep(for:.milliseconds(delay)) } catch {return}
          fetching = true
          defer { fetching = false; pulling = false }
          let first = box.lines.first?.id
          // The scroll-view coordinate space already excludes safe-area insets.
          // Preserve the first row's resting Y when the preceding page is inserted.
          let span = viewport - firstFrame.height
          let fraction = abs(span) > 1 ? firstFrame.minY / span : 0
          if let first { restore = (first,viewport > 0 ? fraction : 0) }
          if !(await earlier()) { restore = nil }
        }
        .onChange(of:box.lines.first?.id) { old,_ in
          guard let (first,fraction) = restore, old == first else { return }
          restore = nil
          if !scrolling && jump == nil {
            proxy.scrollTo(first,anchor:UnitPoint(x:0.5,y:fraction))
          }
        }
        .overlay {
          if jump != nil {
            Button("停止定位") { jump = nil }.padding().background(.regularMaterial, in: Capsule())
          }
        }
        .task(id: jump) {
          guard let target = jump else { return }
          pinEntry = false
          follow = false
          while !box.lines.contains(where: { $0.id == target }) {
            if !(await earlier()) { break }
          }
          guard !Task.isCancelled else { return }
          if box.lines.contains(where: { $0.id == target }) {
            await Task.yield()
            withAnimation(reduce ? nil : .smooth(duration: 0.35)) {
              proxy.scrollTo(target, anchor: .top)
            }
          } else if box.error.isEmpty { box.error = "未能定位提问，请刷新后重试。" }
          jump = nil
        }
        .task(id:viewport) {
          guard viewport > 0, pinEntry else { return }
          do { try await Task.sleep(for:.milliseconds(90)) } catch { return }
          if pinEntry && !box.lines.isEmpty && jump == nil && !fetching && !scrolling { proxy.scrollTo("end",anchor:.bottom) }
        }
        .onChange(of: box.lines.last?.text) { _, _ in
          if (!seen || follow) && !scrolling && !pulling && !fetching && jump == nil {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { proxy.scrollTo("end", anchor: .bottom) }
          }
          seen = true
        }
        .overlay(alignment: .bottomTrailing) {
          if seen && !follow && !fetching {
            Button {
              proxy.scrollTo("end", anchor: .bottom)
            } label: {
              Image(systemName: "arrow.down").padding(12).background(.regularMaterial, in: Circle())
            }.padding()
          }
        }
    }
  }
}

private struct AgentDecision:View {
  @ObservedObject var box:AgentInbox
  let prompt:ChatQuestion
  let layout:CanvasLayout
  @State private var formHeight: CGFloat = 0
  @State private var selections = [String:Set<String>]()
  private var fields:[ChatField] { prompt.fields ?? [] }
  private var ready:Bool {
    if fields.isEmpty { return !box.reply.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    return fields.allSatisfy { !(box.answers[$0.id] ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
  }
  var body:some View {
    VStack(spacing:layout.compactHeight ? 6 : 12) {
      if !layout.compactHeight {
        Text(prompt.input ? "需要补充" : "需要审批").font(.headline).foregroundStyle(chatAmber)
      }
      ScrollView {
        form.onGeometryChange(for:CGFloat.self) { ceil($0.size.height) } action: { formHeight = $0 }
      }.scrollBounceBehavior(.basedOnSize)
        .frame(height:min(formHeight > 0 ? formHeight : 64,layout.decisionLimit))
      if prompt.input {
        Button("提交回答") { answer("") }.disabled(!ready).buttonStyle(.borderedProminent)
      } else {
        HStack {
          Button("拒绝") { answer("decline") }.buttonStyle(.bordered)
          Button(prompt.turnOnly == true ? "仅本轮允许" : "允许一次") { answer("accept") }.buttonStyle(.borderedProminent)
        }
      }
    }.padding(layout.compactHeight ? 9 : 15).background(.black.opacity(0.48),in:RoundedRectangle(cornerRadius:24)).modifier(ChatGlass(radius:24)).disabled(box.sending)
  }
  private var form:some View {
    VStack(alignment:.leading,spacing:10) {
      if fields.isEmpty {
        Text(verbatim:prompt.title).bold()
        Text(verbatim:prompt.detail).font(.callout).textSelection(.enabled)
        if prompt.input {
          ForEach(prompt.options,id:\.self) { option in Button(option) { box.reply = option } }
          TextField("补充信息",text:$box.reply,axis:.vertical).textFieldStyle(.roundedBorder)
        }
      }
      ForEach(fields) { field in
        if !field.title.isEmpty { Text(verbatim:field.title).font(.caption.bold()).foregroundStyle(chatAmber) }
        Text(verbatim:field.question).font(.body.bold())
        ForEach(field.labels.indices,id:\.self) { i in
          let value = field.labels[i]
          Button {
            var chosen = selections[field.id] ?? []
            if !field.multiple { chosen = [value] }
            else if !chosen.insert(value).inserted { chosen.remove(value) }
            selections[field.id] = chosen
            box.answers[field.id] = field.labels.filter(chosen.contains).joined(separator:", ")
          } label: {
            HStack {
              Image(systemName:selections[field.id]?.contains(value) == true ? "checkmark.circle.fill":"circle").foregroundStyle(chatAmber)
              VStack(alignment:.leading) {
                Text(verbatim:value)
                if field.notes.indices.contains(i) && !field.notes[i].isEmpty {
                  Text(verbatim:field.notes[i]).font(.footnote).foregroundStyle(.secondary)
                }
              }
            }.multilineTextAlignment(.leading).padding(.vertical,4)
          }.buttonStyle(.plain)
        }
        TextField("填写回答",text:Binding(get:{box.answers[field.id] ?? ""},set:{
          box.answers[field.id] = $0; selections[field.id] = []
        }),axis:.vertical).textFieldStyle(.roundedBorder)
      }
    }.frame(maxWidth:.infinity,alignment:.leading)
  }
  private func answer(_ text:String) {
    guard box.question?.id == prompt.id else { return }
    if !prompt.input { box.reply = text }
    Task { await box.commit(.answer,promptID:prompt.id) }
  }
}
private struct ChatModelButton: View {
  @ObservedObject var box: AgentInbox
  @State private var show = false
  private func level(_ key:String) -> String {
    ["minimal":"最小","low":"低","medium":"中","high":"高","xhigh":"极高","max":"最大","ultra":"超高","persistent":"持续","none":"关闭","off":"关闭"][key] ?? key
  }
  var body: some View {
    Group {
      if !box.models.isEmpty || !box.optionError.isEmpty || (!box.ready && ["Claude Code","Codex","DeepSeek Harness"].contains(box.room?.agentName ?? "")) {
        Button {
          show = true
          if !box.ready && box.room?.agentName == "DeepSeek Harness" {
            Task { await box.loadOptions() }
          }
        } label: {
          Image(systemName:"slider.horizontal.3").foregroundStyle(box.selected == nil ? Color.white : chatAmber)
            .frame(width:40,height:44)
        }.accessibilityLabel("选择模型").disabled(box.sending || box.pending != nil)
      }
    }
      .sheet(isPresented:$show) {
        NavigationStack {
          List {
            if !box.ready && box.optionError.isEmpty { ProgressView("读取模型…") }
            if !box.optionError.isEmpty {
              Text(box.optionError)
              Button("重试") { Task { await box.loadOptions() } }
            }
            if let selected = box.effectiveModel, !selected.efforts.isEmpty {
              Section {
                Picker("思考等级",selection:$box.effort) {
                  Text(box.selected == nil ? box.configuredEffort.map { "跟随电脑 · " + level($0) } ?? "跟随电脑" : "默认").tag(String?.none)
                  ForEach(selected.efforts,id:\.self) { key in
                    Text(level(key)).tag(Optional(key))
                  }
                }.pickerStyle(.menu)
              }
            }
            Section("当前对话") {
              Button { box.selected = nil; box.effort = nil } label: {
                HStack {
                  VStack(alignment:.leading,spacing:3) {
                    Text("跟随电脑")
                    if let id = box.configuredModel {
                      Text(box.models.first { $0.id == id }?.name ?? id).font(.caption).foregroundStyle(.secondary)
                    }
                  }
                  Spacer()
                  if box.selected == nil { Image(systemName:"checkmark") }
                }
              }
              ForEach(box.models) { model in
                Button { box.selected = model; box.effort = nil } label: {
                  HStack {
                    Text(model.name)
                    Spacer()
                    if !model.images { Text("仅文字").font(.caption) }
                    if box.selected?.id == model.id { Image(systemName:"checkmark") }
                  }
                }
              }
            }
            if box.room?.agentName == "Claude Code" {
              Text("使用 Claude Code 的模型别名，实际可用范围由电脑账号决定。").font(.footnote)
            }
          }.navigationTitle("模型").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { show = false } }
        }.preferredColorScheme(.light).environment(\.colorScheme,.light).tint(.black).foregroundStyle(.black)
          .modifier(CanvasHalfSheet())
      }
  }
}
private struct ChatCamera: UIViewControllerRepresentable {
  let done: (UIImage?) -> Void
  final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
    let done: (UIImage?) -> Void
    init(_ done:@escaping (UIImage?) -> Void) { self.done = done }
    func imagePickerControllerDidCancel(_ picker:UIImagePickerController) { done(nil) }
    func imagePickerController(_ picker:UIImagePickerController,didFinishPickingMediaWithInfo info:[UIImagePickerController.InfoKey:Any]) {
      done(info[.originalImage] as? UIImage)
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator(done) }
  func makeUIViewController(context:Context) -> UIImagePickerController {
    let camera = UIImagePickerController()
    camera.sourceType = .camera
    camera.delegate = context.coordinator
    return camera
  }
  func updateUIViewController(_ controller:UIImagePickerController,context:Context) {}
}
private struct MacFileBrowser: View {
  @ObservedObject var box: AgentInbox
  @Environment(\.dismiss) private var dismiss
  @State private var path = [ChatFileChoice]()
  @State private var selected = [ChatFileChoice]()
  @State private var rows = [ChatFileChoice]()
  @State private var cursor: String?
  @State private var busy = false
  @State private var problem = ""
  @State private var retry = 0
  private func load(next: Bool) async {
    let folder = path.last?.id
    let stamp = retry
    busy = true
    problem = ""
    if !next { rows = []; cursor = nil }
    defer { if stamp == retry && folder == path.last?.id { busy = false } }
    do {
      let page = try await box.browse(folder, cursor:next ? cursor : nil)
      guard stamp == retry, folder == path.last?.id, !Task.isCancelled else { return }
      var known = Set(rows.map(\.id))
      rows += (page.chosenFiles ?? []).filter { known.insert($0.id).inserted }
      cursor = page.cursor
    } catch {
      if !Task.isCancelled && stamp == retry && folder == path.last?.id { problem = error.localizedDescription }
    }
  }
  private func row(_ file: ChatFileChoice) -> some View {
    let folder = file.directory == true
    let index = selected.firstIndex { $0.id == file.id }
    let existing = box.files.contains { $0.id == file.id }
    return Button {
      if folder { path.append(file) }
      else if let index { selected.remove(at:index) }
      else { selected.append(file) }
    } label: {
      HStack(spacing:12) {
        Image(systemName:folder ? "folder.fill" : "doc").foregroundStyle(chatAmber).frame(width:24)
        VStack(alignment:.leading,spacing:3) {
          Text(file.name).foregroundStyle(.primary).lineLimit(2).truncationMode(.middle)
          if !folder, let size = file.bytes {
            Text(ByteCountFormatter.string(fromByteCount:Int64(size),countStyle:.file)).font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
        Image(systemName:folder ? "chevron.right" : existing || index != nil ? "checkmark.circle.fill" : "circle")
          .foregroundStyle(index != nil ? chatAmber : Color.secondary)
      }.contentShape(Rectangle()).padding(.vertical,5)
    }.buttonStyle(.plain).disabled(existing || (!folder && index == nil && selected.count + box.files.count >= 8))
  }
  var body: some View {
    NavigationStack {
      List {
        ForEach(rows) { file in row(file) }
        if busy { ProgressView("读取 Mac 文件列表…") }
        else if !problem.isEmpty {
          Text(problem)
          Button("重试") { retry += 1 }
        } else if cursor != nil {
          Button("显示更多") { Task { await load(next:true) } }
        } else if rows.isEmpty { Text(path.isEmpty ? "请在 Mac 端添加共享项目。" : "这里没有可选的文件。") }
      }.id(path.last?.id)
        .navigationTitle(path.last?.name ?? "Mac 文件").navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement:.topBarLeading) {
            if path.isEmpty { Button("取消") { dismiss() } }
            else { Button("上一级",systemImage:"chevron.left") { path.removeLast() } }
          }
          ToolbarItem(placement:.topBarTrailing) {
            Button("添加（\(selected.count)）") {
              box.files += selected.map { AgentInbox.FileItem(id:$0.id,name:$0.name,url:nil) }
              dismiss()
            }.disabled(selected.isEmpty || selected.count + box.files.count > 8)
          }
        }
        .safeAreaInset(edge:.bottom) {
          if !selected.isEmpty {
            ScrollView(.horizontal,showsIndicators:false) {
              HStack {
                ForEach(selected) { file in
                  Button { selected.removeAll { $0.id == file.id } } label: {
                    Label(file.name,systemImage:"xmark").lineLimit(1).padding(12).modifier(ChatGlass(radius:18))
                  }
                }
              }.padding(.horizontal)
            }
          }
        }
    }.tint(chatAmber).task(id:(path.last?.id.uuidString ?? "root") + String(retry)) { await load(next:false) }
  }
}
private struct ChatAdd: View {
  @State private var showMac = false
  @ObservedObject var box: AgentInbox
  @State private var documents = false
  @State private var photos = false
  @State private var camera = false
  @State private var selected = [PhotosPickerItem]()
  @State private var job: Task<Void,Never>?
  private func photo(_ image:UIImage?) {
    guard let image else { box.error = "没有可添加的图片。"; return }
    job = Task { await box.attach { try await box.addPhoto(image) } }
  }
  var body: some View {
    Menu {
      if UIImagePickerController.isSourceTypeAvailable(.camera) {
        Button("拍照",systemImage:"camera") { camera = true }
      }
      Button("照片",systemImage:"photo") { photos = true }
      Button("选择文件",systemImage:"folder") { documents = true }
      Button("粘贴图片",systemImage:"doc.on.clipboard") { photo(UIPasteboard.general.image) }
      Button("浏览 Mac 文件",systemImage:"desktopcomputer") { showMac = true }
    } label: {
      Image(systemName:"plus").font(.title3).frame(width:40,height:48)
    }.accessibilityLabel("添加附件").disabled(box.files.count >= 8 || box.picking)
      .sheet(isPresented:$showMac) { MacFileBrowser(box:box) }
      .fileImporter(isPresented:$documents,allowedContentTypes:[.data],allowsMultipleSelection:true) { result in
        job = Task {
          await box.attach {
            for url in try result.get() { try Task.checkCancellation(); try await box.add(url) }
          }
        }
      }
      .photosPicker(isPresented:$photos,selection:$selected,maxSelectionCount:max(1,8-box.files.count),matching:.images)
      .onChange(of:selected) { _, items in
        guard !items.isEmpty else { return }
        selected = []
        job = Task {
          await box.attach {
            for item in items {
              try Task.checkCancellation()
              guard let bytes = try await item.loadTransferable(type:Data.self), let image = UIImage(data:bytes)
              else { throw LinkError("图片无法打开。") }
              try await box.addPhoto(image)
            }
          }
        }
      }
      .fullScreenCover(isPresented:$camera) {
        ChatCamera { image in camera = false; if let image { photo(image) } }.ignoresSafeArea()
      }
      .onDisappear { if !camera && !photos && !documents { job?.cancel() } }
  }
}
private struct ChatAttachmentTray: View {
  @ObservedObject var box: AgentInbox
  @State private var preview:URL?
  var body: some View {
    if let selected = box.selected {
      Text(selected.name + (box.effort.map { " · " + $0 } ?? "")).font(.caption).foregroundStyle(chatAmber)
    }
    if box.picking || !box.progress.isEmpty {
      HStack {
        ProgressView()
        Text(box.progress.isEmpty ? "准备附件…" : box.progress).lineLimit(1)
        if box.sending && box.pending == nil {
          Button("停止") { box.cancelledUpload = true }.disabled(box.cancelledUpload)
        }
      }
        .font(.caption).padding(9).modifier(ChatGlass(radius:16))
    }
    if !box.files.isEmpty {
      ScrollView(.horizontal,showsIndicators:false) {
        HStack {
          ForEach(box.files) { file in
            HStack(spacing:6) {
              Button { preview = file.url } label: {
                if let image = file.thumbnail {
                  Image(uiImage:image).resizable().scaledToFill().frame(width:46,height:46).clipShape(RoundedRectangle(cornerRadius:10))
                } else {
                  Label(file.name,systemImage:file.url == nil ? "desktopcomputer" : "doc")
                    .font(.caption).lineLimit(1).truncationMode(.middle).frame(maxWidth:150)
                }
              }.disabled(file.url == nil)
              Button { box.discard(file) } label: { Image(systemName:"xmark").frame(width:32,height:42) }
                .accessibilityLabel("移除 " + file.name).disabled(box.sending || box.pending != nil)
            }.padding(5).modifier(ChatGlass(radius:16))
          }
        }
      }.quickLookPreview($preview)
    }
  }
}
// Isolate the animation clock from the conversation and its scroll layout.
private struct CanvasDeliveryFlight: View {
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var start = Date()

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduce)) { clock in
      let phase = max(0, clock.date.timeIntervalSince(start)).truncatingRemainder(dividingBy: 1.95)
      let t = reduce ? 0.46 : min(1, phase / 1.55)
      let x = CGFloat(t * t * (3 - 2 * t))
      let fade = reduce ? 1 : max(0, min(1, min(t * 7, (1 - t) * 6)))
      ZStack(alignment: .topLeading) {
        Path { trail in
          trail.move(to: CGPoint(x: 10, y: 22))
          trail.addQuadCurve(to: CGPoint(x: 74, y: 16), control: CGPoint(x: 42, y: 1))
        }
        .trim(from: max(0, x - 0.54), to: x)
        .stroke(chatAmber.opacity(0.7 * fade), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [1, 4]))
        Image(systemName: "paperplane.fill")
          .font(.system(size: 14, weight: .medium)).foregroundStyle(Color.orange)
          .rotationEffect(.degrees(17 + 48 * Double(x)))
          .opacity(fade)
          .position(x: 10 + 64 * x, y: 22 - 42 * x + 36 * x * x)
        Image(systemName: "desktopcomputer")
          .font(.system(size: 16, weight: .medium))
          .foregroundStyle(.white.opacity(0.85))
          .scaleEffect(reduce ? 1 : 1 + 0.10 * max(0, 1 - abs(phase - 1.5) / 0.22))
          .position(x: 89, y: 17)
      }.frame(width: 102, height: 34)
    }
    .padding(.horizontal, 6).modifier(ChatGlass(radius: 17))
    .accessibilityElement(children: .ignore).accessibilityLabel("等待电脑处理消息")
    .allowsHitTesting(false)
  }
}

@available(iOS 18.0, *)
private struct DraftSelectionField:View {
  @Binding var draft:String
  let forward:(String)->Void
  @State private var selection:TextSelection?
  var body:some View {
    TextField("发消息",text:$draft,selection:$selection,axis:.vertical)
      .toolbar {
        ToolbarItemGroup(placement:.keyboard) {
          if let selection, case .selection(let range) = selection.indices,
             !range.isEmpty, range.lowerBound >= draft.startIndex, range.upperBound <= draft.endIndex {
            let fragment = String(draft[range])
            Spacer()
            Button("转发选文") { forward(fragment) }
          }
        }
      }
  }
}

private struct AgentComposer: View {
  @ObservedObject var box: AgentInbox
  let send: () -> Void
  @StateObject private var voice = Voice()
  @FocusState private var editing: Bool
  @State private var draftTransfer:ChatLine?
  @State private var keyboard = false
  @AppStorage("stationHaptics") private var haptics = true
  @Environment(\.accessibilityReduceTransparency) private var solid
  @State private var width: CGFloat = 330
  private var wave: some View {
    HStack(spacing: 2) {
      ForEach(0..<7) { i in
        Capsule().fill(Color.white).frame(
          width: 2.5,
          height: held ? 4 + CGFloat(voice.levels[i]) * 23 : CGFloat([4, 7, 11, 17, 12, 8, 4][i]))
      }
    }.accessibilityHidden(true)
  }
  @State private var held = false
  @State private var cancelled = false
  @State private var original = ""
  @State private var consent = false
  @State private var capture: Task<Void, Never>?
  @Environment(\.scenePhase) private var scene
  private var showDelivery: Bool {
    !box.uncertain && box.error.isEmpty && (box.waitingForDesktop || box.pending != nil)
  }
  private var canSend: Bool {
    !box.sending && box.pending == nil && box.question == nil &&
      ((box.room?.phase != "running" && box.room?.turn == nil) ||
       (box.room?.agentName == "Codex" && box.room?.liveID == nil && box.room?.phase == "running"))
      && !box.arming && !voice.recording && !voice.preparing && !held
      && (!box.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !box.files.isEmpty) && !box.picking && !voice.finalizing
      && box.draft.utf8.count <= 12000
  }
  var body: some View {
    VStack(spacing: 10) {
      if box.notice.contains("草稿已保留") && box.pending == nil && !box.draft.isEmpty {
        Text(box.notice)
          .font(.footnote).foregroundStyle(chatAmber).padding(.horizontal,10).padding(.vertical,7)
          .background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:14))
      }
      if showDelivery {
        CanvasDeliveryFlight().transition(.opacity.combined(with: .offset(y: 4)))
      }
      if box.pending != nil && box.uncertain {
        HStack {
          Text("未能核实是否送达，请先查看会话，避免重复发送。")
          Spacer()
          if box.uncertain { Button("保留草稿") { box.unlock() } }
        }.font(.caption).foregroundStyle(chatAmber)
      }
      if voice.remaining > 0 {
        Text("录音即将结束 · 还剩 \(voice.remaining) 秒").font(.headline.monospacedDigit()).foregroundStyle(
          .white
        )
        .padding(10).background(Color(.sRGB, red: 1, green: 0, blue: 0), in: Capsule())
      } else if !voice.note.isEmpty {
        Text(voice.note).font(.footnote).foregroundStyle(.secondary)
      }
      if !keyboard && box.pending == nil && (held || !box.draft.isEmpty || voice.finalizing) {
        TranscriptBalloon(
          text: box.draft.isEmpty
            ? (voice.recording ? "正在听…" : voice.finalizing ? "正在转写…" : "正在准备…") : box.draft,
          available: width, maximumHeight: 155, solid: solid, dark: true,
          canClear: !held && !voice.preparing && box.pending == nil && !box.draft.isEmpty,
          edit: {
            if !held {
              keyboard = true
              editing = true
            }
          },
          clear: {
            box.draft = ""
            box.save()
          })
          .onGeometryChange(for:CGRect.self) { $0.frame(in:.global) } action: { box.textOrigin = $0 }
      }
      if box.draft.utf8.count > 12000 {
        Text("消息过长，请分段发送。").font(.caption).foregroundStyle(chatAmber)
      }
      ChatAttachmentTray(box: box)
      HStack(alignment:.center,spacing: 1) {
        if box.room?.agentName != "DeepSeek Harness" && box.room?.desktopTextOnly != true && (!box.windowsHost || box.room?.owned == true) && box.room?.liveID == nil && box.room?.agentName != gravityDesktopProvider { ChatAdd(box:box).disabled(held || box.pending != nil || voice.preparing || box.sending) }
        Button {
          keyboard.toggle()
          editing = keyboard
        } label: {
          Image(systemName: keyboard ? "waveform" : "keyboard").frame(
            width: 44, height: 48)
        }.accessibilityLabel(keyboard ? "切换到语音" : "键盘输入").disabled(held || box.pending != nil || voice.preparing)
        if keyboard {
          Group {
            if #available(iOS 18.0, *) {
              DraftSelectionField(draft:$box.draft) { text in
                draftTransfer = ChatLine(id:"selection",role:"user",text:text)
              }
            } else {
              TextField("发消息", text:$box.draft, axis:.vertical)
                .toolbar {
                  ToolbarItemGroup(placement:.keyboard) {
                    if !box.draft.isEmpty {
                      Spacer()
                      Button("选取文字转发") { draftTransfer = ChatLine(id:"draft",role:"user",text:box.draft) }
                    }
                  }
                }
            }
          }
            .sheet(item:$draftTransfer) { line in
              ForwardPanel(box:box,source:box.room?.id ?? "",message:line.text,preselected:line.id=="selection")
            }
            .submitLabel(.send)
            .onSubmit { if canSend { send() } }
            .focused($editing).lineLimit(1...5).padding(.vertical,12)
            .onGeometryChange(for:CGRect.self) { $0.frame(in:.global) } action: { box.textOrigin = $0 }
            .opacity(box.pending == nil ? 1 : 0)
            .frame(maxWidth:.infinity,minHeight:54,alignment:.leading)
            .disabled(box.pending != nil || box.sending)
            .task { await Task.yield(); editing = true }
        } else {
        HStack(spacing: width < 385 ? 3 : 8) {
          if width >= 385 { wave }
          Text(
            held
              ? (cancelled ? "松开取消" : voice.recording ? "上滑取消" : "正在准备")
              : voice.finalizing ? "正在转写…" : "按住说话"
          )
          .font(.system(size: 20, weight: .semibold, design: .rounded)).lineLimit(1)
          .minimumScaleFactor(0.68)
          if width >= 385 { wave.scaleEffect(x: -1, y: 1) }
        }.foregroundStyle(Color.white).frame(maxWidth: .infinity, minHeight: 48)

          .frame(minHeight: 60).contentShape(Rectangle())
          .overlay {
            PressSurface(
              haptics: haptics,
              down: {
                guard !voice.finalizing, !box.sending, box.pending == nil else { return }
                keyboard = false
                editing = false
                cancelled = false
                begin()
              }, move: { dy in if held { cancelled = dy < -44 } },
              up: { interrupted, duration in
                guard held else { return }
                let quick = !interrupted && !cancelled && duration < 0.28 && original.isEmpty
                cancelled = cancelled || interrupted || quick
                release()
                if quick && !consent { keyboard = true }
              })
          }.accessibilityElement(children: .combine).accessibilityAction {
            if held { release() } else { begin() }
          }
        }
        Button {
          send()
        } label: {
          Image(systemName: "arrow.up").font(.headline).foregroundStyle(Color.white)
            .frame(width: 40, height: 40).background(canSend ? chatAmber : .white.opacity(0.12),in: Circle()).opacity(canSend ? 1 : 0.5)
        }.disabled(!canSend).accessibilityLabel("发送")
          .sensoryFeedback(.impact(weight: .light), trigger: box.sending) { _, value in
            value && haptics
          }
      }.disabled(box.sending).padding(.horizontal, 9).foregroundStyle(Color.white)
        .background(cancelled && held ? Color.red : .clear,in: RoundedRectangle(cornerRadius:30))
        .modifier(AgentGlass(shape: RoundedRectangle(cornerRadius:30,style:.continuous)))
        .onGeometryChange(for:CGRect.self) { $0.frame(in:.global) } action: { box.composerFrame = $0 }
        .onChange(of:box.flight?.id) { _,id in if id != nil { editing = false; keyboard = false } }
        .animation(.smooth(duration:0.24),value:keyboard)
    }.padding(.horizontal, 16).padding(.vertical, 10)
      .background(
        GeometryReader { g in
          Color.clear.onChange(of: g.size.width, initial: true) { _, w in width = w }
        }
      )
      .animation(.easeInOut(duration: 0.2), value: showDelivery)
      .sensoryFeedback(.selection, trigger: cancelled) { _, _ in haptics }
      .onChange(of: box.draft) { _, _ in if !held && !voice.recording { box.save() } }
      .onChange(of: voice.recording) { _, recording in if !recording { box.save() } }
      .onChange(of: scene) { _, state in if state == .background { stop() } }
      .onChange(of:held || voice.preparing || voice.recording || voice.finalizing) { _,active in box.capturingVoice = active }
      .onDisappear { stop(); box.capturingVoice = false }
      .alert("使用阿里云实时语音识别？", isPresented: $consent) {
        Button("同意使用") {
          if let a = box.model.account {
            UserDefaults.standard.set(true, forKey: CloudVoiceConsent.key(a))
          }
        }
        Button("取消", role: .cancel) {}
      } message: {
        Text("按住说话时，录音会通过 Sharkode 实时发送给阿里云（北京）并转换成文字。上滑取消会停止传输并丢弃本次草稿。你可以在设置中撤回同意。")
      }
  }
  private func begin() {
    guard !voice.preparing, !voice.recording, box.pending == nil, let account = box.model.account
    else { return }
    held = true
    original = box.draft
    guard UserDefaults.standard.bool(forKey: CloudVoiceConsent.key(account)) else {
      held = false
      consent = true
      return
    }
    let room = box.room?.id
    let saved = original
    capture = Task {
      await voice.start(account: account) { text in
        guard room == box.room?.id else { return }
        box.draft = saved.isEmpty ? text : saved + " " + text
      }
    }
  }
  private func release() {
    guard held else { return }
    held = false
    if cancelled {
      capture?.cancel()
      voice.stop()
      box.draft = original
    } else if voice.recording {
      voice.finishPhrase()
    } else if !voice.finalizing {
      capture?.cancel()
      voice.stop()
    }
    cancelled = false
    box.save()
  }
  private func stop() {
    held = false
    capture?.cancel()
    voice.stop()
    box.save()
  }
}

struct ModeMarkFrames: PreferenceKey {
  static var defaultValue: [Bool:CGRect] { [:] }
  static func reduce(value:inout [Bool:CGRect],nextValue:()->[Bool:CGRect]) {
    value.merge(nextValue()) { _, frame in frame }
  }
}
private struct MovingMark:EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
  var movingMark:Bool {
    get { self[MovingMark.self] }
    set { self[MovingMark.self] = newValue }
  }
}

struct ModeMark: View {
  @Environment(\.movingMark) private var moving
  let chat: Bool
  var compact = false
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var sweep = false
  @ViewBuilder private var mark: some View {
    if compact {
      Image("PulseMark").renderingMode(.template).resizable().scaledToFit()
        .frame(width:29,height:29).foregroundStyle(Station.ink).frame(width:44)
    } else { StationWordmark() }
  }
  var body: some View {
    Button(action: action) {
      mark.opacity(chat && !reduce ? 0.83 : 1)
        .overlay {
          if !reduce {
            LinearGradient(
              colors: chat
                ? [.clear, .white.opacity(0.18), .white, .white.opacity(0.18), .clear]
                : [.clear, .cyan.opacity(0.55), .white, .clear], startPoint: .leading,
              endPoint: .trailing
            )
            .frame(width: 60, height: 56).rotationEffect(.degrees(16)).offset(x: sweep ? 106 : -106)
            .frame(width: compact ? 44 : 141, height: 32).mask(mark).shadow(
              color: .white.opacity(chat ? 0.5 : 0), radius: 3)
          }
        }.frame(height: 44).contentShape(Rectangle())
        .background {
          GeometryReader { geo in
            Color.clear.preference(key:ModeMarkFrames.self,value:[chat:geo.frame(in:.global)])
          }
        }.opacity(moving ? 0 : 1)
    }.buttonStyle(.plain).accessibilityLabel("切换到 " + (chat ? SharkodeMode.core : .canvas).productName)
      .task(id: reduce) {
        sweep = false
        guard !reduce else { return }
        do {
          try await Task.sleep(for: .seconds(1))
          while !Task.isCancelled {
            let next = ContinuousClock.now.advanced(by: .seconds(2))
            withAnimation(.linear(duration: 1.92)) { sweep = true }
            try await Task.sleep(for: .milliseconds(1920))
            sweep = false
            try await Task.sleep(until: next, clock: .continuous)
          }
        } catch {}
      }
  }
}
private struct ModeReveal: ViewModifier {
  let shown: Bool
  let delay: Double
  func body(content: Content) -> some View {
    content.opacity(shown ? 1 : 0).offset(y: shown ? 0 : 22).blur(radius: shown ? 0 : 9)
      .allowsHitTesting(shown).animation(.smooth(duration: 0.72).delay(delay), value: shown)
  }
}
struct LogoPassage: View {
  @Environment(\.colorScheme) private var scheme
  let start: Date
  let canvas: Bool
  let origin: CGRect
  let destination: CGRect?
  var body: some View {
    GeometryReader { geo in
      let scale = min(1.24, (geo.size.width - 40) / 350)
      let bounds = geo.frame(in:.global)
      let left = max(20,geo.size.width * 0.052)
      let center = CGPoint(x:left + 105 * scale,y:geo.size.height / 2 + 17 * scale)
      let from = CGPoint(x:origin.midX - bounds.minX,y:origin.midY - bounds.minY)
      let to = destination.map { CGPoint(x:$0.midX-bounds.minX,y:$0.midY-bounds.minY) } ?? from
      TimelineView(.animation) { timeline in
        let t = max(0, timeline.date.timeIntervalSince(start))
        let incoming = ease(t / 0.51)
        let returning = ease((t - 1.08) / 0.52)
        let hold = incoming - returning
        // Keep the 29pt shark centered on the compact toolbar button as the lettering unfolds.
        let compact = (origin.width < 80 ? 1-incoming : 0) + ((destination?.width ?? origin.width) < 80 ? returning : 0)
        let markScale = 1 + hold * (1.49 * scale - 1)
        let welcome = ease((t - 0.24) / 0.30)
        let mode = ease((t - 0.39) / 0.28)
        let fade = 1-ease((t-0.98)/0.24)
        ZStack(alignment:.topLeading) {
          (canvas ? Color(white:0.045) : Station.paper).opacity(1-ease((t-1.10)/0.49))
          Text("欢迎来到").font(.system(size:16 * scale))
            .foregroundStyle(canvas ? Color.white : Station.ink)
            .opacity(welcome * fade)
            .offset(x:left,y:center.y - 57 * scale + 6 * (1-welcome))
          Text(verbatim:canvas ? "Canvas" : "Core")
            .font(.system(size:32 * scale,weight:.light)).fixedSize()
            .foregroundStyle(canvas ? chatAmber : (scheme == .dark ? Color(red:0.52,green:0.72,blue:1) : Color(red:0.22,green:0.40,blue:0.68)))
            .frame(height:44 * scale).opacity(mode * fade)
            .offset(x:left + 221 * scale + 9 * (1-mode),y:center.y - 22 * scale)
          StationWordmark()
            .environment(\.colorScheme,canvas ? .dark : scheme)
            .mask(alignment:.leading) { Rectangle().frame(width:141 - 112 * compact) }
            .scaleEffect(markScale)
            .position(x:from.x * (1-incoming) + center.x * hold + to.x * returning + 56 * compact * markScale,
                      y:from.y * (1-incoming) + center.y * hold + to.y * returning)
            .opacity(destination == nil ? 1-returning : (canvas ? 1-0.17 * returning : 1))
        }
      }
    }
  }
  private func ease(_ elapsed:Double) -> Double {
    let x = min(1,max(0,elapsed))
    return x*x*(3-2*x)
  }
}
private struct ChatGlass: ViewModifier {
  var radius: CGFloat
  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    if #available(iOS 26.0, *) {
      content.glassEffect(.clear.tint(.black.opacity(0.42)), in: shape)
    } else {
      content.background(.regularMaterial, in: shape)
    }
  }
}

// Positions are in the usable rectangle between the two floating controls.
private extension ChatThread {
  // The unified desktop app can expose Work as a live ChatGPT window only.
  // Keep its live identity and revision checks, even in the Codex filter.
  var canvasGroup: String {
    switch agentName.lowercased().filter({ !$0.isWhitespace && $0 != "-" }) {
    case "antigravity", "antigravityide", "googleantigravity", "antigravityacp", "antigravity桌面": return "Antigravity"
    case "deepseekharness": return "DeepSeek Harness"
    case "opencode", "opencodedesktop": return "OpenCode"
    case "code", "vscode", "visualstudiocode": return "VS Code"
    case "muse", "metamuse", "musefrommeta": return "Muse"
    default: return agentName
    }
  }
  func matchesCanvasFilter(_ filter: String) -> Bool {
    filter.isEmpty || canvasGroup == filter || agentName == filter ||
      (filter == "Codex" && liveID != nil && agentName.caseInsensitiveCompare("ChatGPT") == .orderedSame)
  }
}

private enum AgentFanLayout {
  static func points(size: CGSize, origin: CGPoint, count: Int) -> [CGPoint] {
    guard count > 0 else { return [] }
    let dx = size.width / 2 - origin.x
    let dy = size.height / 2 - origin.y
    let direction: CGFloat
    if abs(dx) < size.width * 0.18 && abs(dy) < size.height * 0.18 {
      direction = size.width > size.height ? (dx < 0 ? .pi : 0) : (dy > 0 ? .pi / 2 : -.pi / 2)
    } else {
      direction = atan2(dy, dx)
    }
    let rect = CGRect(origin: .zero, size: size).insetBy(dx: 44, dy: 36)
    // Find the widest contiguous part of an inward-facing arc that fits on screen.
    func arc(_ radius: CGFloat, _ wanted: Int) -> [CGPoint] {
      var start = 0
      var lo = 0
      var hi = -1
      func point(_ n: Int) -> CGPoint {
        let a = direction + CGFloat(n - 84) * CGFloat.pi / 180
        return CGPoint(x: origin.x + radius * cos(a), y: origin.y + radius * sin(a))
      }
      for n in 0...168 {
        if !rect.contains(point(n)) {
          start = n + 1
          continue
        }
        if n - start > hi - lo {
          lo = start
          hi = n
        }
      }
      if hi < lo { return [] }
      let step = Int(ceil(asin(35 / radius) * 360 / CGFloat.pi))
      let total = min(wanted, (hi - lo) / step + 1)
      if total == 1 { return [point((lo + hi) / 2)] }
      let width = min(hi - lo, max(step, 48) * (total - 1))
      let base = (lo + hi - width) / 2
      return (0..<total).map { point(base + $0 * width / (total - 1)) }
    }
    if count <= 6 {
      for r: CGFloat in [94, 114, 138, 162, 188] {
        let p = arc(r, count)
        if p.count == count { return p }
      }
    }
    var result = [CGPoint]()
    for radius: CGFloat in [88, 162, 236, 310] {
      result += arc(radius, count - result.count)
      if result.count == count { break }
    }
    return result
  }
}

private struct AgentFan: View {
  let threads: [ChatThread]
  @Binding var selection: String
  @AppStorage("agentOrb.x") private var x = 1.0
  @AppStorage("agentOrb.y") private var y = 0.79
  @AppStorage("stationHaptics") private var haptics = true
  @Environment(\.accessibilityReduceMotion) private var reduce
  @State private var expanded = false
  @State private var sheet = false
  @State private var dragStart: CGPoint?
  @State private var livePoint: CGPoint?
  @GestureState private var pressed = false
  private var names: [String] { [""] + Set(threads.map(\.canvasGroup)).sorted() }
  private func title(_ name: String) -> String { name.isEmpty ? "全部" : name }
  private func count(_ name: String) -> Int {
    threads.filter { $0.matchesCanvasFilter(name) }.count
  }
  private var motion: Animation {
    reduce ? .linear(duration: 0.12) : .spring(duration: 0.39, bounce: 0.19)
  }
  private func choose(_ name: String) {
    expanded = false
    sheet = false
    selection = name
  }
  private func option(_ name: String) -> some View {
    Button {
      choose(name)
    } label: {
      AgentEmblem(name: name, size: 34, bare: true).frame(width: 50, height: 50)
        .foregroundStyle(.white).contentShape(Rectangle())
        .shadow(color: .black.opacity(0.7), radius: 4, y: 2)
        .overlay(alignment: .bottomTrailing) {
          Text(String(count(name))).monospacedDigit().font(.caption2.bold()).foregroundStyle(.white)
            .padding(.horizontal, 4).frame(minWidth: 18, minHeight: 18).background(
              name == selection ? chatAmber : Color(white: 0.18), in: Capsule()
            ).offset(x: 4, y: 2)
        }
        .shadow(color: .black.opacity(0.26), radius: 5, y: 3)
    }.accessibilityLabel(title(name) + "，" + String(count(name)) + " 个对话")
      .accessibilityAddTraits(name == selection ? .isSelected : [])
  }
  private func orb(_ anchor: CGPoint, _ room: CGSize, _ fits: Bool) -> some View {
    func tap() {
      if fits { expanded.toggle() } else { sheet = true }
    }
    return ZStack {
      Circle().fill(.clear)
      if expanded {
        Image(systemName: "xmark").font(.title3.weight(.medium)).transition(
          .scale.combined(with: .opacity))
      } else {
        AgentEmblem(name: selection, size: 30, bare: true).id(selection).transition(
          .scale.combined(with: .opacity))
      }
    }.foregroundStyle(.white).frame(width: 56, height: 56).modifier(AgentGlass(shape: Circle()))
      .shadow(color:.black.opacity(0.32), radius:9, y:5).contentShape(Circle())
      .scaleEffect(pressed ? 0.9 : expanded ? 1.04 : 1)
      .animation(motion, value: pressed).animation(motion, value: expanded)
      .gesture(
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
          .updating($pressed) { _, v, _ in v = true }
          .onChanged { g in
            if dragStart == nil { dragStart = anchor }
            guard let origin = dragStart, hypot(g.translation.width,g.translation.height) > 5 else { return }
            expanded = false
            livePoint = CGPoint(x:min(room.width+44,max(44,origin.x+g.translation.width)),
                                y:min(room.height+36,max(36,origin.y+g.translation.height)))
          }
          .onEnded { _ in
            if let point = livePoint {
              x = (point.x - 44) / room.width
              y = (point.y - 36) / room.height
            } else { tap() }
            livePoint = nil
            dragStart = nil
          }
      )
      .accessibilityElement(children: .ignore).accessibilityLabel("筛选工具，" + title(selection))
      .accessibilityAddTraits(.isButton).accessibilityAction { tap() }
      .accessibilityHint("轻点展开，拖动可移动")
      .position(livePoint ?? anchor)
      .onChange(of: pressed) { _, down in
        if !down { dragStart = nil; livePoint = nil }
      }
  }
  @Environment(\.accessibilityReduceTransparency) private var solid
  private func mist(_ origin: CGPoint, _ points: [CGPoint]) -> some View {
    let n = CGFloat(max(1,points.count))
    let dx = points.reduce(CGFloat.zero) { $0 + ($1.x - origin.x) } / n * 0.50
    let dy = points.reduce(CGFloat.zero) { $0 + ($1.y - origin.y) } / n * 0.50
    let radius = (points.map { hypot($0.x-origin.x-dx,$0.y-origin.y-dy) }.max() ?? 0) + 76
    let grow = expanded || reduce
    return Circle().fill(.ultraThinMaterial)
      .overlay(Circle().fill(.black.opacity(solid ? 0.94 : 0.30)))
      .frame(width: radius*2, height: radius*2)
      .mask(RadialGradient(colors: [.black,.clear], center: .center,
                          startRadius: max(1,radius-70), endRadius: radius))
      .scaleEffect(grow ? 1 : 0.01)
      .opacity(expanded ? 1 : 0)
      .position(x:origin.x + (grow ? dx : 0), y:origin.y + (grow ? dy : 0))
      .animation(.smooth(duration:reduce ? 0.12 : 0.42), value:expanded)
      .allowsHitTesting(false)
  }
  var body: some View {
    GeometryReader { g in
      let room = CGSize(width: max(1, g.size.width - 88), height: max(1, g.size.height - 72))
      let anchor = CGPoint(x: 44 + x * room.width, y: 36 + y * room.height)
      let items = names
      let points = AgentFanLayout.points(size: g.size, origin: anchor, count: items.count)
      ZStack(alignment: .topLeading) {
        Color.clear.contentShape(Rectangle())
          .background {
            mist(anchor, points)
          }.allowsHitTesting(expanded)
        .onTapGesture { expanded = false }.animation(.easeOut(duration: 0.18), value: expanded)
        ForEach(Array(points.enumerated()), id: \.offset) { index, p in
          let visible = expanded && points.count == items.count
          option(items[index])
            .blur(radius: visible || reduce ? 0 : 7)
            .scaleEffect(visible || reduce ? 1 : 0.24)
            .opacity(visible ? 1 : 0)
            .position(visible || reduce ? p : anchor)
            .animation(
              motion.delay(reduce ? 0 : Double(visible ? index : points.count - index - 1) * 0.024),
              value: expanded
            )
            .allowsHitTesting(visible).accessibilityHidden(!visible)
        }
        orb(anchor, room, points.count == items.count)
      }
      .onChange(of: g.size) { _, _ in expanded = false }
    }
    .sensoryFeedback(.selection, trigger: expanded) { _, _ in haptics }
    .sensoryFeedback(.impact(weight: .light), trigger: selection) { _, _ in haptics }
    .sheet(isPresented: $sheet) {
      NavigationStack {
        List(names, id: \.self) { name in
          Button {
            choose(name)
          } label: {
            HStack {
              AgentEmblem(name: name)
              Text(title(name))
              Spacer()
              Text(String(count(name)))
              if name == selection { Image(systemName: "checkmark") }
            }
          }
        }.navigationTitle("选择工具").navigationBarTitleDisplayMode(.inline)
      }.presentationDetents([.medium, .large])
    }
  }
}

private struct ForwardSelection: UIViewRepresentable {
  let message:String
  @Binding var selection:String
  final class Observer:NSObject, UITextViewDelegate {
    var output:Binding<String>
    init(_ value:Binding<String>) { output = value }
    func textViewDidChangeSelection(_ view:UITextView) {
      output.wrappedValue = view.selectedTextRange.flatMap { view.text(in:$0) } ?? ""
    }
  }
  func makeCoordinator() -> Observer { Observer($selection) }
  func makeUIView(context:Context) -> UITextView {
    let v = UITextView()
    v.isEditable = false
    v.backgroundColor = .clear
    v.font = .preferredFont(forTextStyle:.body)
    v.adjustsFontForContentSizeCategory = true
    v.text = message
    v.delegate = context.coordinator
    return v
  }
  func updateUIView(_ view:UITextView,context:Context) {}
}

private struct ForwardPanel:View {
  @ObservedObject var box:AgentInbox
  let source:String
  let message:String
  @Environment(\.dismiss) var dismiss
  @State private var selected = ""
  @State private var snapshot = ""
  init(box:AgentInbox,source:String,message:String,preselected:Bool=false) {
    self.box=box
    self.source=source
    self.message=message
    _snapshot=State(initialValue:preselected && message.utf8.count<=12000 && !message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? message : "")
  }
  @State private var status = ""
  @State private var busy = false
  @State private var confirm = false
  @State private var label = ""
  @State private var target:ChatThread?
  @State private var workspace:String?
  @State private var provider:String?
  private func choose(_ name:String,_ item:ChatThread?,_ project:String?,_ agent:String?) {
    label = name
    target = item
    workspace = project
    provider = agent
    confirm = true
  }
  var body:some View {
    NavigationStack {
      List {
        if !status.isEmpty {
          Section { Text(status); if busy { ProgressView() } }
        } else if snapshot.isEmpty {
          Section("长按选择要发送的文字，不会附带文件") {
            ForwardSelection(message:message,selection:$selected).frame(height:320)
            Button(selected.utf8.count > 12000 ? "选文过长，请缩短" : "选择目标") { snapshot = selected }
              .disabled(selected.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || selected.utf8.count > 12000)
          }
        } else {
          Section("仅发送以下文字") {
            Text(verbatim:snapshot)
            Button("重新选择") { selected = ""; snapshot = "" }
          }
          Section("新对话") {
            ForEach(box.providers,id:\.self) { agent in
              if agent == gravityDesktopProvider {
                Button(agent) { choose("新建 · " + agent,nil,nil,agent) }
              } else {
                DisclosureGroup(agent) {
                  ForEach(box.workspaces) { p in
                    Button(p.name) { choose("新建 · " + agent + " · " + p.name,nil,p.id,agent) }
                  }
                }
              }
            }
          }
          Section("已有空闲对话") {
            ForEach(CanvasChronology.ordered(box.threads.filter { $0.id != source && $0.forwardAvailable })) { t in
              Button { choose(t.label + " · " + t.title,t,nil,nil) } label: {
                VStack(alignment:.leading) { Text(t.title); Text(t.label).font(.caption).foregroundStyle(.secondary) }
              }
            }
          }
        }
      }.navigationTitle("转发文字").navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("关闭") { dismiss() }.disabled(busy) }
        .alert("发送至 " + label + "？",isPresented:$confirm) {
          Button("取消",role:.cancel) {}
          Button("确认发送") {
            guard !busy else { return }
            busy = true
            status = "正在发送…"
            Task {
              defer { busy = false }
              do {
                try await box.forwardText(snapshot,source:source,target:target,workspace:workspace,provider:provider)
                status = "已发送至 " + label
              } catch { status = error.localizedDescription + " 请先检查目标会话，避免重复发送。" }
            }
          }
        } message: { Text(verbatim:String(snapshot.prefix(160))) }
    }.interactiveDismissDisabled(busy)
  }
}

private extension ChatThread {
  var forwardAvailable:Bool {
    turn == nil && ["idle","turn_finished","turn_failed","finished","failed"].contains(phase)
      && (access ?? "").isEmpty
  }
}
