import CryptoKit
import Foundation
import SQLite3

private struct AgentLoginRequired: LocalizedError {
  var errorDescription: String? { "请先在 Mac 登录该工具的命令行客户端，再刷新 Canvas。" }
}

private struct QueueUnsupported: LocalizedError { var errorDescription:String? { "电脑端暂不支持这项操作，请更新 Codex。" } }
typealias CanvasDesktopSend = @MainActor (_ provider:String,_ thread:String,_ message:String) throws -> Bool

private struct WriterOccupied: LocalizedError {
  var errorDescription:String? { "无法确认会话状态，未发送，草稿已保留。" }
  static func matches(_ text:String) -> Bool {
    let lower = text.lowercased()
    return lower.contains("active writer") || lower.contains("another writer") || lower.contains("already has a writer")
  }
}

private typealias Object = [String: Any]
extension JSONValue {
  fileprivate var native: Any {
    switch self {
    case .object(let values): return values.mapValues(\.native)
    case .array(let values): return values.map(\.native)
    case .string(let text): return text
    case .number(let n): return NSNumber(value: n)
    case .bool(let b): return b
    case .null: return NSNull()
    }
  }
}
extension Dictionary where Key == String, Value == Any {
  fileprivate func str(_ name: String) -> String { self[name] as? String ?? "" }
  fileprivate func obj(_ name: String) -> Object { self[name] as? Object ?? [:] }
  fileprivate func rows(_ name: String) -> [Object] { self[name] as? [Object] ?? [] }
}

// New desktop rollouts can have full turn metadata but no items in older CLI builds.
// Read only event_msg chat items in a session the local Codex catalog authorized.
// Never transfer the raw log, developer context, tool output or reasoning.
private enum DesktopTranscript {
  static func latest(path:String,id:String) -> String? {
    // Expand only for long messages or trailing tool events. Reuse the authorized transcript reader.
    for limit:UInt64 in [32768,262144,1048576,6291456] {
      guard let batch = try? read(path:path,id:id,maxBytes:limit) else { break }
      if let row = batch.rows.last(where:{ !$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) {
        return String(row.text.trimmingCharacters(in:.whitespacesAndNewlines).prefix(100))
      }
      if batch.start == 0 { break }
    }
    return nil
  }
  struct Batch {
    var rows = [ChatLine]()
    var start: UInt64 = 0
    var end: UInt64 = 0
    var snapshotEnd: UInt64?
    var activeID:String?
    var phase: String?
  }
  static func read(path: String, id: String, until: UInt64? = nil, since: UInt64? = nil, skipTurn:String? = nil, maxBytes: UInt64 = 6 * 1024 * 1024) throws
    -> Batch
  {
    let fm = FileManager.default
    let home =
      ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
      ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let directory = home.appendingPathComponent("sessions").resolvingSymlinksInPath()
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard url.path.hasPrefix(directory.path + "/"),
      url.lastPathComponent.hasSuffix("-" + id + ".jsonl")
    else { return Batch() }
    let f = try FileHandle(forReadingFrom: url)
    defer { try? f.close() }
    let size = try f.seekToEnd()
    let end = min(until ?? size, size)
    var batch = Batch()
    if maxBytes == 0 || since == size {
      batch.end = size
      return batch
    }
    let cursor = since.flatMap { $0 <= end ? $0 : nil }
    let start = cursor ?? (end - min(end, maxBytes))
    let count = min(end - start, maxBytes)
    if cursor != nil && count < end - start { batch.snapshotEnd = end }
    var continuingRecord = false
    if cursor != nil && start > 0 {
      // A cursor can be inside an oversized record skipped in an earlier window.
      try f.seek(toOffset: start - 1)
      continuingRecord = try f.read(upToCount: 1)?.first != 10
    }
    try f.seek(toOffset: start)
    let data = try f.read(upToCount: Int(count)) ?? Data()
    let recordLimit = 1_000_000
    var i = data.startIndex
    // Scan multi-GB logs in bounded blocks, skipping oversized records without decoding them.
    func newline(_ offset: Int) -> Int? {
      data.withUnsafeBytes { bytes -> Int? in
        guard let base = bytes.baseAddress, offset < bytes.count,
          let match = memchr(base.advanced(by: offset), 10, bytes.count - offset) else { return nil }
        return base.distance(to: UnsafeRawPointer(match))
      }
    }
    if start > 0 && (cursor == nil || continuingRecord) {
      if let boundary = newline(i), cursor != nil || boundary + 1 < data.endIndex {
        i = boundary + 1
      } else {
        batch.start = start
        batch.end = start + UInt64(data.count)
        return batch
      }
    }
    batch.start = start + UInt64(i)
    batch.end = batch.start
    while i < data.endIndex, let j = newline(i) {
      let fragment = data[i..<j]
      i = j + 1
      batch.end = start + UInt64(i)
      guard fragment.count < recordLimit,
        fragment.prefix(170).range(of: Data("event_msg".utf8)) != nil,
        let envelope = (try? JSONSerialization.jsonObject(with: fragment)) as? Object,
        envelope.str("type") == "event_msg"
      else { continue }
      let payload = envelope.obj("payload")
      if let skipTurn, payload.str("turn_id") == skipTurn { continue }
      switch payload.str("type") {
      case "task_started": batch.phase = "running"; batch.activeID=payload.str("turn_id")
      case "task_complete": batch.phase = "turn_finished"
      case "turn_aborted": batch.phase = "idle"
      case "item_completed":
        let item = payload.obj("item")
        let type = item.str("type")
        guard type == "UserMessage" || type == "AgentMessage" else { continue }
        let text = item.rows("content").filter { $0.str("type").lowercased() == "text" }.map {
          $0.str("text")
        }.joined(separator: "\n")
        guard !text.isEmpty else { continue }
        batch.rows.append(
          ChatLine(
            id: "log-\(batch.end)", role: type == "UserMessage" ? "user" : "assistant", text: text))
      default: break
      }
    }
    // Retry a partial valid record on the next read. A record already over the
    // size limit can be skipped without holding the cursor at its start.
    if cursor != nil && data.endIndex - i >= recordLimit {
      batch.end = start + UInt64(data.count)
    }
    return batch
  }
}

// Codex's local control endpoint uses RFC 6455 over a user-owned Unix socket.
// Never take an address from a paired phone or open a TCP listener.
private final class CodexLocalSocket: @unchecked Sendable {
  static var path:String {
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
    return URL(fileURLWithPath:home + "/app-server-control/app-server-control.sock").resolvingSymlinksInPath().path
  }
  static var available:Bool {
    var st = stat()
    return lstat(path,&st) == 0 && st.st_uid == getuid() && (st.st_mode & S_IFMT) == S_IFSOCK
  }
  private let fd:Int32
  private let writes = DispatchQueue(label:"cn.sharkode.codex.ws.write")
  private var error:LinkError { LinkError("共享 Codex 连接已断开。") }
  init() throws {
    fd = socket(AF_UNIX,SOCK_STREAM,0)
    guard fd >= 0 else { throw LinkError("无法建立本地连接。") }
  }
  deinit { Darwin.close(fd) }
  func stop() { shutdown(fd,SHUT_RDWR) }
  fileprivate func readBytes(_ count:Int) throws -> Data {
    var d=Data(count:count)
    try d.withUnsafeMutableBytes { (b:UnsafeMutableRawBufferPointer) in
      var i=0
      while i<count {
        let n=recv(fd,b.baseAddress!.advanced(by:i),count-i,0)
        guard n>0 else { throw error }
        i+=n
      }
    }
    return d
  }
  fileprivate func sendBytes(_ data:Data) throws {
    try data.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
      var i=0
      while i<b.count {
        let n=send(fd,b.baseAddress!.advanced(by:i),b.count-i,0)
        guard n>0 else { throw error }
        i+=n
      }
    }
  }
  fileprivate func connectLocal(_ path:String) throws {
    var st=stat()
    guard lstat(path,&st)==0,st.st_uid==getuid(),(st.st_mode & S_IFMT)==S_IFSOCK else {throw error}
    var addr=sockaddr_un()
    addr.sun_family=sa_family_t(AF_UNIX)
    let bytes=Array(path.utf8)+[UInt8(0)]
    guard bytes.count <= MemoryLayout.size(ofValue:addr.sun_path) else { throw error }
    withUnsafeMutableBytes(of:&addr.sun_path){ $0.copyBytes(from:bytes) }
    var one:Int32=1
    var timeout=timeval(tv_sec:2,tv_usec:0)
    setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,4)
    setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
    let rc=withUnsafePointer(to:&addr){ ptr in
      ptr.withMemoryRebound(to:sockaddr.self,capacity:1){ Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    var uid:uid_t=0, gid:gid_t=0
    guard rc==0, getpeereid(fd,&uid,&gid)==0, uid==getuid() else { throw error }
  }
  func open() throws {
    try connectLocal(Self.path)
    var timeout=timeval(tv_sec:0,tv_usec:0)
    let key=Data((0..<16).map{_ in UInt8.random(in:0...255)}).base64EncodedString()
    try sendBytes(Data("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n".utf8))
    var header=Data()
    while !header.suffix(4).elementsEqual([13,10,13,10]) {
      guard header.count<8192 else {throw error}
      header.append(try readBytes(1))
    }
    let lines=String(decoding:header,as:UTF8.self).components(separatedBy:"\r\n")
    let accept=Data(Insecure.SHA1.hash(data:Data((key+"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true,
      lines.contains(where:{$0.lowercased().hasPrefix("sec-websocket-accept:") && $0.hasSuffix(accept)}) else {throw error}
    timeout.tv_sec=0
    setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
  }
  func write(_ data:Data,opcode:UInt8=1) {
    writes.async { [self] in
      var packet=Data([128|opcode])
      let n=data.count
      if n<126 { packet.append(128|UInt8(n)) }
      else {
        packet.append(n<=65535 ? 254 : 255)
        for s in stride(from:n<=65535 ? 8 : 56,through:0,by:-8){ packet.append(UInt8(truncatingIfNeeded:n>>s)) }
      }
      let mask=(0..<4).map{ _ in UInt8.random(in:0...255) }
      packet.append(contentsOf:mask)
      for (i,b) in data.enumerated(){ packet.append(b ^ mask[i%4]) }
      do {try sendBytes(packet)} catch {stop()}
    }
  }
  func next() throws -> Data {
    var data=Data(), started=false
    while true {
      let h=try readBytes(2), op=h[0]&15, fin=h[0]&128 != 0
      guard h[1]<128, h[0]&112==0 else {throw error}
      var n=UInt64(h[1])
      if n>=126 { n=try readBytes(n==126 ? 2 : 8).reduce(UInt64(0)){($0<<8)|UInt64($1)} }
      guard n<=64*1024*1024-UInt64(data.count) else { throw error }
      if op>=8 {
        guard fin,n<=125,op==9 || op==10 else {throw error}
        let payload=try readBytes(Int(n))
        if op==9 {write(payload,opcode:10)}
        continue
      }
      guard op == (started ? 0 : 1) else {throw error}
      started=true
      data.append(try readBytes(Int(n)))
      if fin {return data}
    }
  }
}

// Desktop follower protocol, separate from the daemon WebSocket.
// One connection per operation. No desktop event is forwarded to the phone.
private final class DesktopFollower: @unchecked Sendable {
  private let socket:CodexLocalSocket
  private let thread:String
  private var source="initializing-client"
  private var owner=""
  private init(_ thread:String) throws {
    self.thread=thread
    socket=try CodexLocalSocket()
  }
  static var candidates:[String] {
    let base=ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory()+"/.codex"
    return [base+"/ipc/ipc.sock",URL(fileURLWithPath:NSTemporaryDirectory()).appendingPathComponent("codex-ipc/ipc-\(getuid()).sock").path]
  }
  private func rpc(_ method:String,_ params:Object,version:Int=1) throws -> Object {
    let id=UUID().uuidString
    var request:Object=["type":"request","sourceClientId":source,"requestId":id,
                        "method":method,"version":version,"params":params]
    if !owner.isEmpty {request["targetClientId"]=owner}
    let data=try JSONSerialization.data(withJSONObject:request)
    guard data.count<1_000_000 else {throw WriterOccupied()}
    var size=UInt32(data.count).littleEndian
    try socket.sendBytes(withUnsafeBytes(of:&size){Data($0)}+data)
    let deadline=ProcessInfo.processInfo.systemUptime+3
    var budget=32*1024*1024
    while ProcessInfo.processInfo.systemUptime<deadline {
      let n=try socket.readBytes(4).reversed().reduce(0){($0<<8)|Int($1)}
      guard n>0,n<=budget else {throw WriterOccupied()}
      budget-=n
      guard let reply=try JSONSerialization.jsonObject(with:socket.readBytes(n)) as? Object,
        reply.str("type")=="response",reply.str("requestId")==id else {continue}
      guard reply.str("resultType")=="success",reply.str("method")==method,
        owner.isEmpty || reply.str("handledByClientId")==owner else {throw WriterOccupied()}
      return reply
    }
    throw WriterOccupied()
  }
  static func find(_ id:String) async -> DesktopFollower? {
    await Task.detached(priority:.userInitiated) {
      for path in candidates {
        if Task.isCancelled {return nil}
        do {
          let client=try DesktopFollower(id)
          try client.socket.connectLocal(path)
          client.source=try client.rpc("initialize",["clientType":"sharkode-canvas"]).obj("result").str("clientId")
          guard !client.source.isEmpty else {continue}
          client.owner=try client.rpc("thread-owner-discovery",["hostId":"local","conversationId":id]).str("handledByClientId")
          guard !client.owner.isEmpty,client.owner != client.source else {continue}
          let history=try client.rpc("thread-follower-load-complete-history",["conversationId":id]).obj("result")
          guard let revision=history["revision"], !(revision is NSNull),
            history.str("conversationId").isEmpty || history.str("conversationId")==id else {continue}
          return client
        } catch {continue}
      }
      return nil
    }.value
  }
  func submit(_ q:ChatCall,cwd:String,images:[URL]) async throws {
    try await Task.detached(priority:.userInitiated) { [self] in
      guard thread==q.thread else {throw WriterOccupied()}
      var p:Object=["conversationId":thread]
      if q.op == .interrupt,let expected=q.prompt {
        p["expectedTurnId"]=expected
        p["mode"]="user-stop"
        let reply=try rpc("thread-follower-interrupt-turn",p,version:4)
        guard reply["result"] != nil else {throw WriterOccupied()}
        return
      }
      guard q.op == .send else {throw WriterOccupied()}
      var input:[Object]=images.map{["type":"localImage","path":$0.path]}
      input.append(["type":"text","text":q.text,"text_elements":[]])
      let mid=q.id.uuidString
      let reply:Object
      if let expected=q.prompt {
        p["input"]=input
        p["clientUserMessageId"]=mid
        p["expectedTurnId"]=expected
        let context:Object=["workspaceRoots":[cwd],"commentAttachments":[]]
        p["restoreMessage"]=["id":mid,"text":q.text,"cwd":cwd,"context":context,"createdAt":Int(Date().timeIntervalSince1970*1000)] as Object
        reply=try rpc("thread-follower-steer-turn",p)
      } else {
        var args:Object=["threadId":thread,"input":input,"clientUserMessageId":mid]
        if let model=q.modelID {args["model"]=model}
        if let effort=q.effort {args["effort"]=effort}
        p["turnStart"]=["request":args,"context":["inheritThreadSettings":true]] as Object
        reply=try rpc("thread-follower-start-turn",p,version:2)
      }
      let body=reply.obj("result")
      let result=body["result"] == nil ? body : body.obj("result")
      let tid=[result.obj("turn").str("id"),result.str("turnId"),result.str("turn_id")].first{!$0.isEmpty}
      guard let tid,q.prompt==nil || q.prompt==tid else {throw WriterOccupied()}
    }.value
  }
}

// Only Mac-configured executables and directories are used. No shell or phone-provided paths.
@MainActor private final class AgentPipe {
  private var local:CodexLocalSocket?
  var isShared:Bool {local != nil}
  func connectShared() async throws {
    let socket=try CodexLocalSocket()
    try await Task.detached { try socket.open() }.value
    local=socket
    DispatchQueue.global(qos:.userInitiated).async { [weak self] in
      while let data=try? socket.next() {
        guard let msg=try? JSONDecoder().decode(AppServerMessage.self,from:data) else {continue}
        DispatchQueue.main.async { [weak self] in self?.handle(msg) }
      }
      DispatchQueue.main.async { [weak self] in self?.close() }
    }
  }
  let process = Process()
  private let input = Pipe(), output = Pipe()
  private var callbacks = [Int: CheckedContinuation<Object, Error>]()
  private var serial = 0
  var receive: ((AppServerEvent, Object) -> Void)?
  var ended: (() -> Void)?
  func launch(root: String, adapter: String? = nil, arguments: [String] = ["app-server"]) throws {
    let dirs = AgentHost.dirs
    // Desktop sessions must use the desktop app-server's catalog and turn schema.
    let bundles = ["/Applications",FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
    let paths = bundles.flatMap { base in [
      base + "/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
      base + "/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
      base + "/Codex.app/Contents/Resources/codex"
    ] } + dirs.map { $0 + "/codex" }
    guard let tool = adapter ?? paths.first(where: FileManager.default.isExecutableFile) else {
      throw LinkError("请先在 Mac 安装 Codex CLI 并登录。")
    }
    process.executableURL = URL(fileURLWithPath: tool)
    process.currentDirectoryURL = URL(fileURLWithPath: root)
    process.arguments = arguments
    var env = ProcessInfo.processInfo.environment
    let nodeBin = URL(fileURLWithPath:tool).deletingLastPathComponent().path
    let runtime = dirs.first { bin in
      bin.contains("/.nvm/versions/node/") &&
        (nodeBin == bin || nodeBin.hasPrefix(String(bin.dropLast(3)) + "lib/node_modules/"))
    }
    let launchDirs = runtime.map { [$0] + dirs } ?? dirs
    env["PATH"] = launchDirs.joined(separator: ":") + ":" + (env["PATH"] ?? "")
    process.environment = env
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let handle = output.fileHandleForReading
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      var data = Data()
      while true {
        let part = handle.availableData
        if part.isEmpty { break }
        data.append(part)
        if data.count > 64 * 1024 * 1024 { break }
        while let end = data.firstIndex(of: 10) {
          let line = data.prefix(upTo: end)
          data.removeSubrange(...end)
          guard let obj = try? JSONDecoder().decode(AppServerMessage.self, from: line) else {
            continue
          }
          DispatchQueue.main.async { [weak self] in self?.handle(obj) }
        }
      }
      DispatchQueue.main.async { [weak self] in self?.close() }
    }
  }
  // Disconnect a shared client without stopping its server. A dedicated
  // stdio writer instead gets EOF so it can flush and release its rollout.
  func finishWriting() {
    receive = nil
    ended = nil
    if local != nil { close(); return }
    try? input.fileHandleForWriting.close()
    Task { [self] in
      for _ in 0..<60 {
        if !process.isRunning { return }
        try? await Task.sleep(for:.milliseconds(50))
      }
      close()
    }
  }
  func close() {
    local?.stop(); local=nil
    let pending = callbacks
    callbacks.removeAll()
    for cb in pending.values { cb.resume(throwing: LinkError(acp ? "工具已断开，请刷新会话列表。" : "Codex 已断开，请重新连接。")) }
    if process.isRunning { process.terminate() }
    try? input.fileHandleForWriting.close()
    let finish = ended
    ended = nil
    finish?()
  }
  private func handle(_ message: AppServerMessage) {
    switch message {
    case .response(let result):
      guard case .int(let id) = result.id, let cb = callbacks.removeValue(forKey: id) else {
        return
      }
      cb.resume(returning: (result.result?.native as? Object) ?? [:])
    case .error(let failure):
      guard case .int(let id) = failure.id else { return }
      guard let callback = callbacks.removeValue(forKey:id) else { return }
      if acp && (failure.error.message.lowercased().contains("authentication required") || failure.error.message.lowercased().contains("not authenticated")) {
        callback.resume(throwing:AgentLoginRequired())
      } else if !acp && (failure.error.code == -32601 || failure.error.message.contains("unknown variant `thread/queue/add`")) {
        callback.resume(throwing:QueueUnsupported())
      } else if WriterOccupied.matches(failure.error.message) {
        callback.resume(throwing:WriterOccupied())
      } else {
        callback.resume(throwing:LinkError(acp ? "工具暂时无法处理，请在电脑端检查登录和任务状态。" : "Codex 暂时无法处理，请检查电脑端的登录和会话状态。"))
      }
    case .notification, .request:
      let params: JSONValue?
      if case .notification(let n) = message {
        params = n.params
      } else if case .request(let q) = message {
        params = q.params
      } else {
        return
      }
      for event in AppServerEventParser().parse(message) {
        receive?(event, params?.native as? Object ?? [:])
      }
    }
  }
  var acp = false
  var resumeOnly = false
  var canRestore = false
  var acceptsImages = false
  func write(_ obj: Object) throws {
    var obj = obj
    if acp { obj["jsonrpc"] = "2.0" }
    if let local {local.write(try JSONSerialization.data(withJSONObject:obj));return}
    guard process.isRunning else { throw LinkError(acp ? "工具未运行，请刷新列表。" : "Codex 未运行。") }
    var data = try JSONSerialization.data(withJSONObject: obj)
    data.append(10)
    try input.fileHandleForWriting.write(contentsOf: data)
  }
  @discardableResult func call(_ method: String, _ params: Object, timeout: Int = 12) async throws
    -> Object
  {
    serial += 1
    let id = serial
    try write(["id": id, "method": method, "params": params])
    return try await withCheckedThrowingContinuation { cb in
      callbacks[id] = cb
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(timeout))
        self?.callbacks.removeValue(forKey: id)?.resume(
          throwing: LinkError("工具响应超时，请检查电脑上的登录状态。"))
      }
    }
  }
}

// Keep opaque protocol parameters on the Mac. The phone can answer only the
// particular request that is still pending and only with the advertised fields.
struct AgentPrompt {
  let card: ChatQuestion
  let context: [String:Any]
  static func parse(_ method:String, _ p:[String:Any]) -> AgentPrompt? {
    let key = UUID().uuidString
    let reason = p.str("reason")
    var card:ChatQuestion
    var context = [String:Any]()
    switch method {
    case "item/tool/requestUserInput","AskUserQuestion":
      let claude = method == "AskUserQuestion"
      var fields = [ChatField]()
      for row in p.rows("questions") {
        let name = claude ? row.str("question") : row.str("id")
        guard row["isSecret"] as? Bool != true, !name.isEmpty, !row.str("question").isEmpty,
              !fields.contains(where:{$0.id == name}) else {return nil}
        let choices = row.rows("options").filter { !$0.str("label").isEmpty }
        fields.append(ChatField(id:name,title:row.str("header"),question:row.str("question"),
          labels:choices.map { $0.str("label") },notes:choices.map { $0.str("description") },
          multiple:claude && row["multiSelect"] as? Bool == true))
      }
      guard let first = fields.first, fields.count <= 16 else {return nil}
      card = ChatQuestion(id:key,title:first.title,detail:first.question,options:first.labels,input:true,fields:fields)
      if claude { context = p }
    case "item/commandExecution/requestApproval":
      let command = p.str("command")
      let network = p.obj("networkApprovalContext")
      guard !command.isEmpty || !network.isEmpty else { return nil }
      var details = [reason,p.str("cwd"),command].filter { !$0.isEmpty }
      if !network.isEmpty, let data = try? JSONSerialization.data(withJSONObject:network,options:.sortedKeys) {
        details.append(String(decoding:data,as:UTF8.self))
      }
      card = ChatQuestion(id:key,title:network.isEmpty ? "允许运行这条命令吗？" : "允许这次网络访问吗？",detail:details.joined(separator:"\n"))
    case "item/fileChange/requestApproval":
      let root = p.str("grantRoot")
      let detail = [reason,root.isEmpty ? "" : "申请写入范围：" + root,p.str("summary")].filter { !$0.isEmpty }.joined(separator:"\n")
      card = ChatQuestion(id:key,title:"允许本次文件修改？",detail:detail.isEmpty ? "工具未提供文件清单，请在电脑核对后决定。" : detail)
    case "item/permissions/requestApproval":
      let permissions = p.obj("permissions")
      guard !permissions.isEmpty, let data = try? JSONSerialization.data(withJSONObject:permissions,options:[.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]) else { return nil }
      context = permissions
      card = ChatQuestion(id:key,title:"仅本轮授予以下权限？",detail:[reason,p.str("cwd"),String(decoding:data,as:UTF8.self)].filter{!$0.isEmpty}.joined(separator:"\n"),turnOnly:true)
    default: return nil
    }
    guard let data = try? JSONEncoder().encode(card), data.count <= 16000 else {return nil}
    return AgentPrompt(card:card,context:context)
  }
  func answers(_ q:ChatCall) throws -> [String:String] {
    guard let fields = card.fields, !fields.isEmpty else {throw LinkError("问题已变化。")}
    let values = q.answers ?? (fields.count == 1 ? [fields[0].id:q.text] : [:])
    guard values.count == fields.count, fields.allSatisfy({ !(values[$0.id] ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }),
          values.values.reduce(0,{$0+$1.utf8.count}) <= 12000 else {throw LinkError("请填写所有问题，或缩短回答。")}
    return values
  }
  func response(_ q:ChatCall) throws -> [String:Any] {
    guard q.prompt == card.id else { throw LinkError("这项确认已失效。") }
    if card.input {
      return ["answers":try answers(q).mapValues { ["answers":[$0]] }]
    }
    guard ["accept","decline"].contains(q.text) else { throw LinkError("无效选择。") }
    if card.turnOnly == true {
      return ["permissions":q.text == "accept" ? context : [:],"scope":"turn"]
    }
    return ["decision":q.text]
  }
}

// Only use the desktop service for explicitly independent text tasks. A draft
// never silently inherits an ACP workspace or an arbitrary foreground window.
private struct GravityDesktop: Sendable, Equatable {
  let pid: Int32
  let port: Int
  let token: String

  static func discover() -> Self? {
    let fm = FileManager.default
    let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/daemon")
    let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    var found = [Self]()
    for url in files where url.lastPathComponent.hasPrefix("hub_") && url.pathExtension == "json" {
      guard let attrs = try? fm.attributesOfItem(atPath:url.path),
            attrs[.type] as? FileAttributeType == .typeRegular,
            (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
            (attrs[.size] as? Int ?? Int.max) < 65536,
            let data = try? Data(contentsOf:url),
            let info = try? JSONSerialization.jsonObject(with:data) as? Object,
            let pid = info["pid"] as? Int32, pid > 1,
            let port = info["httpPort"] as? Int, (1...65535).contains(port),
            !info.str("csrfToken").isEmpty else { continue }
      var path = [CChar](repeating:0,count:4096)
      guard proc_pidpath(pid,&path,4096) > 0,
            String(cString:path).hasSuffix("/Antigravity.app/Contents/Resources/bin/language_server") else { continue }
      found.append(Self(pid:pid,port:port,token:info.str("csrfToken")))
    }
    return found.count == 1 ? found[0] : nil
  }

  private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
  }

  func create(_ text: String) async throws -> String {
    let url = URL(string:"http://127.0.0.1:\(port)/product.v1.ConversationService/CreateConversation")!
    var request = URLRequest(url:url, timeoutInterval:12)
    request.httpMethod = "POST"
    request.setValue("application/json",forHTTPHeaderField:"Content-Type")
    request.setValue("1",forHTTPHeaderField:"Connect-Protocol-Version")
    request.setValue(token,forHTTPHeaderField:"x-antigravity-csrf-token")
    request.httpBody = try JSONSerialization.data(withJSONObject:["prompt":[["text":text]]])
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.httpShouldSetCookies = false
    let client = URLSession(configuration:config,delegate:LocalOnly(),delegateQueue:nil)
    defer { client.invalidateAndCancel() }
    let (data,response) = try await client.data(for:request)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
          let obj = try? JSONSerialization.jsonObject(with:data) as? Object,
          let id = UUID(uuidString:obj.obj("conversation").str("id")) else { throw WriterOccupied() }
    return id.uuidString.lowercased()
  }
}

private enum CanvasNames {
  // Enrich only IDs already admitted by thread/list. A stale local index must
  // never make an archived, excluded or different account's session visible.
  static func titles(_ ids: Set<String>, home: URL) -> [String:String] {
    guard !ids.isEmpty else { return [:] }
    var result = [String:String]()
    let url = home.appendingPathComponent("session_index.jsonl")
    if let file = try? FileHandle(forReadingFrom:url) {
      defer { try? file.close() }
      if let size = try? file.seekToEnd() {
        let start = size - min(size, 2 * 1024 * 1024)
        try? file.seek(toOffset:start)
        if let data = try? file.read(upToCount:2 * 1024 * 1024) {
          for line in data.split(separator:10,omittingEmptySubsequences:false).dropFirst(start == 0 ? 0 : 1) where line.count < 16384 {
            guard let obj = try? JSONSerialization.jsonObject(with:line) as? Object,
                  ids.contains(obj.str("id")) else { continue }
            let name = obj.str("thread_name").trimmingCharacters(in:.whitespacesAndNewlines)
            if !name.isEmpty { result[obj.str("id")] = String(name.prefix(54)) }
          }
        }
      }
    }
    let missing = ids.subtracting(result.keys)
    guard !missing.isEmpty else { return result }
    var db:OpaquePointer?, stmt:OpaquePointer?
    defer { sqlite3_finalize(stmt); sqlite3_close(db) }
    guard sqlite3_open_v2(home.appendingPathComponent("state_5.sqlite").path,&db,SQLITE_OPEN_READONLY,nil) == SQLITE_OK,
          sqlite3_prepare_v2(db,"SELECT substr(title,1,54) FROM threads WHERE id=? AND archived=0",-1,&stmt,nil)==SQLITE_OK else {return result}
    for id in missing {
      id.withCString { ptr in
        sqlite3_bind_text(stmt,1,ptr,-1,nil)
        if sqlite3_step(stmt)==SQLITE_ROW, let raw=sqlite3_column_text(stmt,0) {
          let name=String(cString:raw).trimmingCharacters(in:.whitespacesAndNewlines)
          if !name.isEmpty {result[id]=name}
        }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
      }
    }
    return result
  }
}

@MainActor final class AgentHost {
  private let claudeExecutable: () -> String?
  init(claudeExecutable: (() -> String?)? = nil) {
    self.claudeExecutable = claudeExecutable ?? { AgentHost.tool("claude") }
  }
  private var creating = Set<UUID>()
  private var created = [UUID:String]()
  private var creationOrder = [UUID]()
  private var submitting = Set<UUID>()
  private var desktopService: GravityDesktop?
  private static let independent = "Antigravity 桌面"

  @MainActor private final class Room {
    var options = [ChatModelChoice]()
    var configuredModel: String?
    var localFiles = [UUID: URL]()
    var localIDs = [URL:UUID]()
    var info: ChatThread
    var lines = [ChatLine]()
    var queuedIDs=Set<String>()
    var checkingQueue=false
    var desktopTurn:String?
    var verifiedTurn:String?
    var nextProbe:TimeInterval=0
    var turn = "", revision = UUID().uuidString
    var path = ""
    var cwd = ""
    var nativeID = ""
    var process: Process?
    var writer: FileHandle?
    var acpPipe: AgentPipe?
    var configIDs = [String:String]()
    var configuredEffort: String?

    // ACP option values are opaque, including JSON-encoded provider/model pairs.
    func configure(_ reply: Object) {
      guard let fields = reply["configOptions"] as? [Object] else { return }
      configIDs.removeAll()
      options = []
      configuredModel = nil
      configuredEffort = nil
      var efforts = [String]()
      for field in fields where field.str("type") == "select" {
        let id = field.str("id")
        guard !id.isEmpty else { continue }
        let values = field.rows("options").flatMap { $0["options"] == nil ? [$0] : $0.rows("options") }
        let current = field.str("currentValue")
        let category = field.str("category")
        if category == "model" || id == "model" {
          configIDs["model"] = id
          configuredModel = current
          var seen = Set<String>()
          for value in values {
            let key = value.str("value")
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            let label = value.str("name")
            options.append(ChatModelChoice(id:key,name:label.isEmpty ? key : label,images:acpPipe?.acceptsImages == true))
          }
        } else if category == "thought_level" || id == "reasoning_effort" {
          configIDs["effort"] = id
          configuredEffort = current.isEmpty ? nil : current
          efforts = values.map { $0.str("value") }.filter { !$0.isEmpty }
        }
      }
      for i in options.indices { options[i].efforts = efforts }
    }
    var turnPipe: AgentPipe?
    var lastLocalTurn: String?
    var gravity: GravityDesktop?
    var privateDraft = false
    var started = false
    var dshVersion: String?
    var dshChecking = false
    var modified: Date?
    var start: UInt64 = 0, end: UInt64 = 0
    var loading = false
    var loaded = false, busy = false
    var questions = [(ChatQuestion, Any, String, Object)]()
    var problem: String?
    init(_ info: ChatThread) { self.info = info }
    private var listeners = [UUID:AsyncStream<Void>.Continuation]()
    func waitForEvent() async {
      guard listeners.count < 8 else { return }
      let key = UUID()
      let (stream, sink) = AsyncStream<Void>.makeStream()
      listeners[key] = sink
      let timeout = Task {
        try? await Task.sleep(for: .milliseconds(650))
        sink.finish()
      }
      defer { timeout.cancel(); listeners[key] = nil }
      for await _ in stream { break }
    }
    func update(_ phase: String? = nil) {
      for sink in listeners.values { sink.finish() }
      if let phase { info.phase = phase }
      revision = UUID().uuidString
    }
    func put(_ key: String, _ role: String, _ text: String, append: Bool = false) {
      guard !key.isEmpty, !text.isEmpty else { return }
      if let i = lines.lastIndex(where: { $0.id == key }) {
        if append { lines[i].text += text } else { lines[i].text = text }
      } else {
        lines.append(ChatLine(id: key, role: role, text: text))
      }
      if role == "assistant" || role == "user" {
        info.preview = String((lines.last { $0.role == "user" || $0.role == "assistant" }?.text ?? text).prefix(100))
      }
      update()
    }
    func add(_ item: Object) {
      let id = item.str("id")
      switch item.str("type") {
      case "userMessage":
        put(
          id, "user",
          item.rows("content").filter { $0.str("type") == "text" }.map { $0.str("text") }.joined(
            separator: "\n"))
      case "agentMessage": put(id, "assistant", item.str("text"))
      case "commandExecution": put(id, "tool", "命令 · " + String(item.str("command").prefix(500)))
      case "fileChange":
        put(
          id, "tool",
          "文件变更 · "
            + item.rows("changes").prefix(8).map { ($0.str("path") as NSString).lastPathComponent }
            .joined(separator: "、"))
      default: break
      }
    }
  }
  private var pipe: AgentPipe?
  private var initialized = false
  private var rooms = [String: Room]()
  private var root = ""
  private var scanID = UUID()
  private var paths = [String: String]()
  private var catalog = [String]()
  private var clients = [String: AgentPipe]()
  private var selected = Set<String>()
  private var excluded = [String]()
  private var discoverAll = false
  private var shareGravity = false
  private var available = [String]()
  private var detected = [String]()
  private var scanning = false
  private var receipts = [UUID: String]()
  private var submissions = [UUID:(thread:String,digest:Data)]()
  private var sendingIDs = Set<UUID>()
  private var order = [UUID]()
  private var notices = [String: [[String: String]]]()
  private var subscriptions = Set<String>()
  private var fresh = [String: Date]()
  func follow(_ handles: Set<String>) {
    fresh = fresh.filter { !handles.contains($0.key) && $0.value > Date() }
    subscriptions = handles.union(fresh.keys)
    notices = notices.filter { subscriptions.contains($0.key) }
  }
  func reset() {
    for r in rooms.values {
      r.update()
      r.turnPipe?.ended = nil
      r.turnPipe?.close()
      r.turnPipe = nil
      try? r.writer?.close()
      r.writer = nil
      if let job = r.process, job.isRunning { job.terminate() }
    }
    for client in clients.values {
      client.ended = nil
      if client.acp && !rooms.values.contains(where: { $0.acpPipe === client && !$0.turn.isEmpty }) {
        client.finishWriting()
      } else { client.close() }
    }
    clients.removeAll()
    paths.removeAll()
    scanID = UUID()
    catalog = []
    pipe?.ended = nil
    pipe?.close()
    pipe = nil
    initialized = false
    rooms.removeAll()
    fresh.removeAll()
    notices.removeAll()
    created.removeAll()
    creationOrder.removeAll()
    desktopService = nil
    submissions.removeAll()
    receipts.removeAll()
    order.removeAll()
    root = ""
  }
  func next(_ handle: String) -> [String: String]? {
    guard var list = notices[handle], !list.isEmpty else { return nil }
    let item = list.removeFirst()
    notices[handle] = list
    return item
  }
  private func notify(_ room: Room, _ kind: String) {
    room.update(kind)
    let handle = ChatCall.watch(room.info.id)
    guard subscriptions.contains(handle) else { return }
    let event = [
      "kind": kind == "failed" ? "turn_failed" : kind, "source": room.info.agentName,
      "id": UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""),
    ]
    notices[handle] = Array(((notices[handle] ?? []) + [event]).suffix(16))
  }
  private func start(_ folder: String) async throws -> AgentPipe {
    if root != folder {
      reset()
      root = folder
    }
    if let pipe {
      guard initialized else { throw LinkError("正在连接本机 Codex，请稍后重试。") }
      return pipe
    }
    let channel = AgentPipe()
    try channel.launch(root: folder)
    pipe = channel
    channel.ended = { [weak self,weak channel] in
      guard let self, self.pipe === channel else { return }
      self.pipe = nil
      self.initialized = false
    }
    do {
      try await channel.call(
        "initialize", ["capabilities":["experimentalApi":true],"clientInfo": ["name": "sharkode", "title": "Sharkode", "version": "1.0"]])
      try channel.write(["method": "initialized"])
      guard channel === pipe else { throw CancellationError() }
      initialized = true
      return channel
    } catch {
      channel.close()
      throw error
    }
  }
  private func newWriter(shared:Bool=false) async throws -> AgentPipe {
    let channel = AgentPipe()
    if shared {try await channel.connectShared()} else {try channel.launch(root:root)}
    do {
      try await channel.call("initialize",["clientInfo":["name":"sharkode","title":"Sharkode","version":"1.0"]])
      try channel.write(["method":"initialized"])
      return channel
    } catch {
      channel.close()
      throw error
    }
  }

  private func release(_ r:Room, _ channel:AgentPipe, checkpoint:Bool) {
    guard r.turnPipe === channel else { return }
    if checkpoint, !r.path.isEmpty {
      // Messages from this turn already arrived over RPC. Start observing
      // desktop events after them, keeping the original history cursor.
      if let tail = try? DesktopTranscript.read(path:r.path,id:r.info.id,maxBytes:0) {
        r.end = tail.end
      }
    }
    r.turnPipe = nil
    r.info.owned = false
    r.info.turn = nil
    channel.finishWriting()
  }

  private func attach(_ channel:AgentPipe,to r:Room) {
    channel.receive = { [weak self,weak channel] event,params in
      if let channel { self?.event(event,params,channel) }
    }
    channel.ended = { [weak self,weak r,weak channel] in
      guard let self,let r,let channel,r.turnPipe === channel else {return}
      r.turnPipe = nil
      r.info.owned = false
      r.turn = ""
      r.questions = []
      r.problem = "与 Codex 的连接中断，正在同步电脑记录。"
      self.notify(r,"failed")
    }
    r.info.owned = true
    r.turnPipe = channel
    r.problem = nil
  }

  // Join only a thread already loaded by the user's local Codex service.
  // No history replay into a new writer and no changes to desktop policy.
  private func joinShared(_ r:Room, reading:Bool) async throws -> AgentPipe? {
    guard CodexLocalSocket.available, r.turnPipe == nil else {return nil}
    let id=r.info.id
    let c=try await newWriter(shared:true)
    var keep=false
    defer { if !keep { c.finishWriting() } }
    var args:Object=["limit":200]
    var seen=Set<String>()
    while true {
      let loaded=try await c.call("thread/loaded/list",args,timeout:3)
      if (loaded["data"] as? [String])?.contains(id)==true {break}
      let cursor=loaded.str("nextCursor")
      guard !cursor.isEmpty, seen.insert(cursor).inserted else {return nil}
      args["cursor"]=cursor
    }
    let meta=try await c.call("thread/read",["threadId":id,"includeTurns":false]).obj("thread")
    guard rooms[id] === r, r.turnPipe == nil, meta.str("cwd")==r.cwd, meta.str("id")==id else {throw CancellationError()}
    if reading && meta.obj("status").str("type") != "active" {return nil}
    // Buffer events between subscription and the active-turn snapshot.
    var buffered=[(AppServerEvent,Object)]()
    c.receive={event,params in
      if params.str("threadId")==id {buffered.append((event,params))}
    }
    let result=try await c.call("thread/resume",["threadId":id,"excludeTurns":true])
    let t=result.obj("thread")
    guard rooms[id] === r, r.turnPipe == nil, t.str("cwd")==r.cwd, t.str("id")==id else {throw CancellationError()}
    if t.obj("status").str("type") == "active" {
      let turns=try await c.call("thread/turns/list",["threadId":id,"limit":1,"sortDirection":"desc"])
      guard rooms[id] === r, r.turnPipe == nil, let last=turns.rows("data").first,
        last.str("status")=="inProgress", !last.str("id").isEmpty else {throw LinkError("任务状态已改变，请刷新。")}
      r.turn=last.str("id")
      r.update("running")
    } else if reading { return nil }
    attach(c,to:r)
    keep=true
    for (event,params) in buffered where r.turnPipe === c { self.event(event,params,c) }
    guard r.turnPipe === c else {throw LinkError("任务状态已改变，请刷新。")}
    return c
  }

  private func acquire(_ r:Room, settings:Object) async throws -> AgentPipe {
    if !r.path.isEmpty { try await history(r) }
    if let shared=try await joinShared(r,reading:false) {
      guard r.turn.isEmpty else {throw LinkError("电脑刚开始执行，请在当前任务中补充。")}
      return shared
    }
    let channel = try await newWriter()
    var acquired = false
    defer { if !acquired { channel.finishWriting() } }
    let id = r.info.id
    var params = settings
    params["threadId"] = id
    guard rooms[id] === r, r.turnPipe == nil else { throw CancellationError() }
    try Task.checkCancellation()
    guard r.info.phase != "running" else {throw WriterOccupied()}
    let response = try await channel.call("thread/resume",params)
    let thread = response.obj("thread")
    guard rooms[id] === r, thread.str("id") == id, thread.str("cwd") == r.cwd else {
      throw LinkError("会话已变化，请刷新列表。")
    }
    guard thread.obj("status").str("type") != "active",
      thread.rows("turns").last?.str("status") != "inProgress" else {
      throw LinkError("电脑正在执行，已保留草稿。")
    }
    if !thread.str("path").isEmpty { r.path = thread.str("path") }
    attach(channel,to:r)
    acquired = true
    return channel
  }

  private func event(_ event: AppServerEvent, _ p: Object, _ channel:AgentPipe) {
    var request: Any?
    switch event {
    case .request(_, let id, _), .approvalRequested(_, let id, _):
      switch id {
      case .int(let x): request = x
      case .string(let x): request = x
      }
    default: break
    }
    guard let r = rooms[p.str("threadId")], r.turnPipe === channel else {
      if !channel.isShared, let id = request { reject(id,channel) }
      return
    }
    let turnID = p.str("turnId")
    if !turnID.isEmpty && !r.turn.isEmpty && turnID != r.turn {
      if let id = request { reject(id,channel) }
      return
    }
    switch event {
    case .turnStarted(_, let turn):
      r.questions.removeAll { $0.2 != turn.id }
      r.turn = turn.id
      r.problem = nil
      r.info.updated = Int(Date().timeIntervalSince1970)
      notify(r, "running")
    case .itemStarted(_, _, let item), .itemCompleted(_, _, let item):
      r.add(item.payload.mapValues(\.native))
    case .agentMessageDelta(_, _, let delta):
      r.put(p.str("itemId"), "assistant", delta, append: true)
    case .planUpdated(let plan):
      let steps = plan.steps.map { ($0.status == "completed" ? "✓ " : "· ") + $0.step }.joined(
        separator: "\n")
      r.put("plan-" + r.turn, "tool", "任务进度 · " + steps)
    case .turnCompleted(_, let turn):
      guard r.turn == turn.id else { return }
      r.turn = ""
      r.questions = []
      r.lastLocalTurn = turn.id
      release(r,channel,checkpoint:true)
      switch turn.status {
      case .completed: notify(r, "turn_finished")
      case .interrupted:
        r.update("idle")
        r.problem = "已停止本轮任务。"
      default:
        r.problem = "Codex 未能完成本轮任务，请检查电脑端的模型与连接。"
        notify(r, "failed")
      }
    case .notification("serverRequest/resolved", _):
      guard let resolved = p["requestId"] as? NSObject else { return }
      r.questions.removeAll { resolved.isEqual($0.1) }
      r.update(
        r.questions.first.map { $0.0.input ? "input_required" : "approval" }
          ?? (r.turn.isEmpty ? "idle" : "running"))
    case .approvalRequested(let method, _, _), .request(let method, _, _):
      guard let id = request else { return }
      var data = p
      if method == "item/fileChange/requestApproval", let item = r.lines.last(where: { $0.id == p.str("itemId") && $0.role == "tool" }) {
        data["summary"] = item.text
      }
      guard let prompt = AgentPrompt.parse(method,data) else {
        reject(id,channel)
        r.problem = "这项请求包含未支持的字段或敏感输入，已拒绝。请在原工具中重新发起。"
        r.update()
        return
      }
      r.questions.append((prompt.card,id,turnID.isEmpty ? r.turn : turnID,prompt.context))
      notify(r,prompt.card.input ? "input_required" : "approval")
    default: break
    }
  }
  private func reject(_ id: Any, _ channel:AgentPipe) {
    try? channel.write([
      "id": id, "error": ["code": -32601, "message": "Unsupported mobile request"],
    ])
  }
  private func register(_ thread: Object) throws -> Room {
    let id = thread.str("id")
    let cwd = thread.str("cwd")
    guard UUID(uuidString: id) != nil, allowed(cwd) else {
      throw LinkError("会话不属于已授权项目。")
    }
    if let old = rooms[id] {
      guard old.cwd == cwd else { throw LinkError("会话目录已变更") }
      if !old.info.owned {
        old.info.updated = thread["updatedAt"] as? Int ?? old.info.updated
        if !thread.str("path").isEmpty { old.path = thread.str("path") }
        if !thread.str("name").isEmpty { old.info.title = String(thread.str("name").prefix(54)) }
      }
      stamp(old, cwd)
      return old
    }
    let preview = thread.str("preview").replacingOccurrences(of: "\n", with: " ")
    let name = thread.str("name")
    let title = String((name.isEmpty ? preview : name).prefix(54))
    let info = ChatThread(
      id: id, title: title.isEmpty ? "新对话" : title, preview: "",
      updated: thread["updatedAt"] as? Int ?? 0)
    let r = Room(info)
    stamp(r, cwd)
    r.path = thread.str("path")
    rooms[id] = r
    return r
  }
  private func history(_ r: Room, older: Bool = false) async throws {
    if older {
      let cursor = r.start
      while r.loading {
        try await Task.sleep(for: .milliseconds(25))
        guard rooms[r.info.id] === r else { throw CancellationError() }
      }
      if cursor != r.start { return }
    }
    guard !r.loading, !r.path.isEmpty else { return }
    r.loading = true
    defer { r.loading = false }
    let path = r.path
    let id = r.info.id
    let until = older ? r.start : nil
    let since = older || r.end == 0 ? nil : r.end
    let skip = older ? nil : r.lastLocalTurn
    let reading = Task.detached(priority: .utility) {
      do {
        var batch = try DesktopTranscript.read(path:path,id:id,until:until,since:since,skipTurn:skip)
        // Finish this snapshot before publishing its phase or checkpointing a writer.
        while let end = batch.snapshotEnd {
          try Task.checkCancellation()
          let next = try DesktopTranscript.read(path:path,id:id,until:end,since:batch.end,skipTurn:skip)
          guard next.end > batch.end else { break }
          batch.rows.append(contentsOf: next.rows)
          batch.end = next.end
          batch.snapshotEnd = next.snapshotEnd
          if let phase = next.phase {
            batch.phase = phase
            batch.activeID = next.activeID
          }
        }
        return batch
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw LinkError("电脑上的会话记录暂时不可用，请刷新列表。")
      }
    }
    let batch = try await withTaskCancellationHandler {
      try await reading.value
    } onCancel: {
      reading.cancel()
    }
    try Task.checkCancellation()
    guard rooms[id] === r else { throw CancellationError() }
    if older {
      r.start = batch.start
      r.lines.insert(contentsOf: batch.rows, at: 0)
      return
    }
    if r.end == 0 { r.start = batch.start }
    r.end = batch.end
    if !batch.rows.isEmpty {
      r.lines.append(contentsOf: batch.rows)
      r.info.preview = String((batch.rows.last?.text ?? "").prefix(90))
      r.update()
    }
    if let phase=batch.phase {
      r.desktopTurn = phase=="running" ? batch.activeID : nil
      r.verifiedTurn=nil
      r.nextProbe=0
    }
    if let phase = batch.phase, phase != r.info.phase {
      if since != nil && phase != "idle" { notify(r, phase) } else { r.update(phase) }
    }
  }
  func observe(_ handle: String) async {
    guard let room = rooms.values.first(where: { ChatCall.watch($0.info.id) == handle }),
      room.info.agentName == "Codex", room.loaded, !room.info.owned, !room.busy, !room.path.isEmpty
    else { return }
    try? await history(room)
  }
  private func load(_ r: Room, _ channel: AgentPipe) async throws {
    if r.privateDraft && !r.info.owned { throw LinkError("空会话已过期，请新建会话。") }
    if r.loaded {
      if !r.info.owned && !r.busy && !r.path.isEmpty { try await history(r) }
      return
    }
    try? await history(r)
    if !r.lines.isEmpty {
      r.loaded = true
      return
    }
    let result = try await channel.call(
      "thread/read", ["threadId": r.info.id, "includeTurns": true])
    let t = result.obj("thread")
    guard channel === pipe, t.str("id") == r.info.id, t.str("cwd") == r.cwd else {
      throw LinkError("会话已经变化。")
    }
    let turns = t.rows("turns")
    r.lines.removeAll()
    for turn in turns { for item in turn.rows("items") { r.add(item) } }
    r.loaded = true
    r.update()
  }
  private func questionsPage(_ r: Room, _ q: ChatCall) async throws -> ChatPage {
    let needle = (q.searchText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard needle.utf8.count <= 512 else { throw LinkError("搜索词过长。") }
    var result = ChatPage()
    result.cursor = needle.isEmpty ? "questions" : "matches"
    var before = q.before
    var loadedBatches = 0
    var budget = 16000
    while true {
      let end: Int
      if let before {
        guard let i = r.lines.firstIndex(where: { $0.id == before }) else {
          throw LinkError("消息有变化，请重新打开时间线。")
        }
        end = i
      } else { end = r.lines.count }
      for var row in r.lines[..<end].reversed() {
        try Task.checkCancellation()
        if needle.isEmpty {
          guard row.role == "user" else { continue }
          row.text = String(row.text.prefix(80))
        } else {
          guard row.role == "user" || row.role == "assistant",
            let hit = row.text.range(of: needle, options: [.caseInsensitive, .literal]) else { continue }
          let start = row.text.index(hit.lowerBound, offsetBy: -30, limitedBy: row.text.startIndex) ?? row.text.startIndex
          let stop = row.text.index(hit.upperBound, offsetBy: 60, limitedBy: row.text.endIndex) ?? row.text.endIndex
          row.text = (start == row.text.startIndex ? "" : "…") + String(row.text[start..<stop]) + (stop == row.text.endIndex ? "" : "…")
        }
        if row.text.utf8.count > 2048 { row.text = String(decoding: row.text.utf8.prefix(2048), as: UTF8.self) }
        if result.lines.count >= 40 || budget < row.text.utf8.count {
          result.more = true
          return result
        }
        budget -= row.text.utf8.count
        result.lines.append(row)
      }
      guard r.start > 0 else { return result }
      before = r.lines.first?.id
      // A rare term must not force a multi-gigabyte transcript into memory in one RPC.
      if !needle.isEmpty, loadedBatches >= 2, let before, before != q.before {
        result.searchBefore = before
        result.more = true
        return result
      }
      loadedBatches += 1
      let previous = r.start
      try Task.checkCancellation()
      try await history(r, older: true)
      guard r.start < previous else { throw LinkError("历史记录读取中，请重试。") }
    }
  }
  private func page(_ r: Room, _ q: ChatCall) -> ChatPage {
    r.info.canSearch = r.info.liveID == nil && (r.info.access == nil || r.lines.contains { $0.role == "user" })
    r.info.turn = r.turn.isEmpty ? (r.info.phase=="running" ? r.verifiedTurn : nil) : r.turn
    var out = ChatPage(
      thread: r.info, question: r.questions.first?.0, revision: r.revision, note: r.problem)
    if !r.queuedIDs.isEmpty { out.waitingForDesktop = true }
    if r.info.phase == "running", !r.turn.isEmpty, r.questions.isEmpty, q.before == nil {
      out.eventCursor = r.revision
    }
    guard q.revision != r.revision || q.before != nil else { return out }
    if r.acpPipe != nil, q.before == nil, q.revision == nil || r.turn.isEmpty {
      out.models = r.options
      out.configuredModel = r.configuredModel
      out.configuredEffort = r.configuredEffort
    }
    var budget = 16000
    var end = q.before.flatMap { key in r.lines.firstIndex { $0.id == key } } ?? r.lines.count
    while end > 0 && out.lines.count < 20 {
      var line = r.lines[end - 1]
      let whole = line.text
      if let position = q.offsets?[line.id], position.matches(whole),
        let rest = String(bytes: whole.utf8.dropFirst(position.count), encoding: .utf8)
      {
        line.offset = position.count
        line.text = rest
      }
      if line.text.utf8.count > budget && !out.lines.isEmpty { break }
      if line.text.utf8.count > budget {
        var prefix = line.text.utf8.prefix(budget)
        while String(bytes: prefix, encoding: .utf8) == nil { prefix = prefix.dropLast() }
        line.text = String(decoding: prefix, as: UTF8.self)
        out.partialLine = true
        out.eventCursor = nil
        out.revision = nil
      }
      budget -= line.text.utf8.count
      out.lines.append(line)
      end -= 1
      if budget < 8 { break }
    }
    out.more = end > 0 || r.start > 0
    out.lines.reverse()
    return out
  }
  private func canonicalFile(_ path:String) -> String? {
    guard let resolved = realpath(path,nil) else { return nil }
    defer { free(resolved) }
    return String(cString:resolved)
  }
  private func roots(_ room: Room) -> [(String,URL)] {
    let fm = FileManager.default
    var roots = [(String,URL)]()
    let home = canonicalFile(fm.homeDirectoryForCurrentUser.path)
    func add(_ label:String, _ path:String) {
      guard let real = canonicalFile(path) else { return }
      let url = URL(fileURLWithPath:real)
      guard url.path != "/", url.path != home, allowed(path), isProject(url.path),
            !roots.contains(where: { $0.1.path == url.path }) else { return }
      roots.append((label,url))
    }
    add("当前项目",room.cwd)
    for (label,dir) in [("桌面",FileManager.SearchPathDirectory.desktopDirectory),("下载",.downloadsDirectory),("文稿",.documentDirectory)] {
      if let url = fm.urls(for:dir,in:.userDomainMask).first { add(label,url.path) }
    }
    for path in selected.sorted() { add(URL(fileURLWithPath:path).lastPathComponent,path) }
    return roots
  }
  private func validFile(_ url:URL, in room:Room) -> Bool {
    let path = url.path
    return canonicalFile(path) == path &&
      roots(room).contains { path == $0.1.path || path.hasPrefix($0.1.path + "/") } &&
      !excluded.contains { path == $0 || path.hasPrefix($0 + "/") }
  }
  private func browse(_ room:Room, _ q:ChatCall) async throws -> ChatPage {
    guard room.info.access == nil else { throw LinkError("此对话只读。") }
    func entry(_ label:String,_ url:URL,_ directory:Bool,_ size:Int? = nil) -> ChatFileChoice {
      let id = room.localIDs[url] ?? UUID()
      room.localIDs[url] = id
      room.localFiles[id] = url
      return ChatFileChoice(id:id,name:label,directory:directory,bytes:size)
    }
    guard let id = q.folderID else {
      return ChatPage(chosenFiles:roots(room).map { entry($0.0,$0.1,true) })
    }
    guard let folder = room.localFiles[id], validFile(folder,in:room), isProject(folder.path)
    else { throw LinkError("文件夹不可用，请返回上一级。") }
    let hidden = excluded
    let offset = max(0,Int(q.cursor ?? "") ?? 0)
    let result = try await Task.detached(priority:.userInitiated) {
      let keys:Set<URLResourceKey> = [.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey,.isPackageKey,.fileSizeKey,.isAliasFileKey]
      let urls = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:Array(keys),options:.skipsHiddenFiles)
      let sorted = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
      var items = [(URL,Bool,Int?)]()
      var i = min(offset, sorted.count)
      while i < sorted.count && items.count < 36 {
        let file = sorted[i]
        i += 1
        guard !hidden.contains(where:{ file.path == $0 || file.path.hasPrefix($0 + "/") }),
              let v = try? file.resourceValues(forKeys:keys), v.isSymbolicLink != true, v.isAliasFile != true,
              v.isRegularFile == true || (v.isDirectory == true && v.isPackage != true) else { continue }
        items.append((file,v.isDirectory == true,v.fileSize))
      }
      return (items,i < sorted.count ? String(i) : nil)
    }.value
    guard rooms[q.thread] === room, validFile(folder,in:room) else { throw CancellationError() }
    return ChatPage(chosenFiles:result.0.map { entry($0.0.lastPathComponent,$0.0,$0.1,$0.2) },cursor:result.1)
  }
  private func options(_ room: Room, request: String) async throws -> ChatPage {
    guard room.info.access == nil else { throw LinkError("此工具仅支持阅读。") }
    guard request == "models" else { throw LinkError("请更新手机端后选择文件。") }
    var choices = [ChatModelChoice]()
    var current: String?
    var defaultEffort: String?
    if room.info.agentName == "Codex" {
      let channel = try await start(root)
      if let result = try? await channel.call("config/read",["cwd":room.cwd],timeout:3) {
        let config = result.obj("config")
        current = config["model"] as? String
        defaultEffort = config["model_reasoning_effort"] as? String
      }
      var params: Object = ["limit":100]
      for _ in 0..<5 {
        let result = try await channel.call("model/list",params)
        for m in result.rows("data") {
          let id = m.str("model")
          guard !id.isEmpty, m["hidden"] as? Bool != true, !choices.contains(where:{$0.id == id}) else { continue }
          let efforts = m.rows("supportedReasoningEfforts").map { $0.str("reasoningEffort") }.filter { !$0.isEmpty }
          choices.append(ChatModelChoice(id:id,name:m.str("displayName").isEmpty ? id : m.str("displayName"),
            efforts:efforts,images:(m["inputModalities"] as? [String])?.contains("image") ?? true))
        }
        let next = result.str("nextCursor")
        if next.isEmpty { break }
        params["cursor"] = next
      }
    } else if room.info.agentName == "Claude Code" {
      choices = ["sonnet","opus","haiku"].map { ChatModelChoice(id:$0,name:$0.capitalized) }
    }
    if room.acpPipe != nil {
      return ChatPage(models:room.options,configuredModel:room.configuredModel,configuredEffort:room.configuredEffort)
    }
    room.options = choices
    room.configuredModel = current
    return ChatPage(models:choices,configuredModel:current,configuredEffort:defaultEffort)
  }

  // Queue through the catalog connection. Only the existing desktop owner
  // dispatches the next turn. Never resume, start or replay an enqueued input.
  private func enqueueDesktop(_ r:Room,_ q:ChatCall,_ images:[URL],_ deliver:CanvasDesktopSend?) async throws {
    guard q.op == .send, q.prompt == nil, !r.privateDraft, r.turnPipe == nil,
      let channel=pipe, initialized, rooms[q.thread] === r, !r.path.isEmpty,
      r.info.agentName=="Codex",r.questions.isEmpty else {throw WriterOccupied()}
    let key=q.id.uuidString
    var input:[Object]=images.map{["type":"localImage","path":$0.path]}
    input.append(["type":"text","text":q.text,"text_elements":[]])
    try Task.checkCancellation()
    if receipts[q.id]==nil {order.append(q.id)}
    receipts[q.id]="pending"
    while order.count>500 {receipts[order.removeFirst()]=nil}
    do {
      let response=try await channel.call("thread/queue/add",[
        "threadId":q.thread,"input":input,"clientUserMessageId":key])
      let queued=response.obj("queuedSubmission")
      guard queued.str("clientUserMessageId")==key,!queued.str("id").isEmpty else {throw LinkError("回执不匹配")}
      guard rooms[q.thread] === r,channel === pipe else {throw CancellationError()}
      r.queuedIDs.insert(queued.str("id"))
      r.problem=nil
      r.update()
    } catch let failure where failure is QueueUnsupported || failure is WriterOccupied {
      // Only an explicit RPC rejection permits another transport. Never replay timeouts.
      receipts[q.id]="rejected"
      guard rooms[q.thread] === r,channel === pipe,!Task.isCancelled,
        r.queuedIDs.isEmpty,r.questions.isEmpty,r.info.phase != "running",
        images.isEmpty,(q.fileIDs ?? []).isEmpty,(q.macIDs ?? []).isEmpty,
        q.modelID == nil,q.effort == nil,let deliver else {
          throw LinkError("电脑暂时无法接收这条消息，草稿已保留。")
      }
      try await history(r)
      guard rooms[q.thread] === r, r.info.phase != "running",r.questions.isEmpty,
            r.turnPipe == nil,!Task.isCancelled else {throw WriterOccupied()}
      let previous=Set(r.lines.map(\.id))
      receipts[q.id]="unknown"
      guard try deliver("Codex",q.thread,q.text) else {
        receipts[q.id]="rejected"
        throw LinkError("请在电脑上打开对应的 Codex 会话，或更新 Codex 后重试。")
      }
      // A successful accessibility press alone isn't a delivery receipt.
      for delay in [80,160,280,420,650] {
        try await Task.sleep(for:.milliseconds(delay))
        guard rooms[q.thread] === r else {throw CancellationError()}
        try? await history(r)
        if r.lines.contains(where:{!previous.contains($0.id) && $0.role=="user" && $0.text==q.text}){
          r.problem=nil;r.update();return
        }
      }
      throw LinkError("已操作电脑发送按钮，尚未收到原会话回执，请核对后再试。")
    } catch {
      guard rooms[q.thread] === r else {throw CancellationError()}
      receipts[q.id]="unknown"
      throw LinkError("未核实发送结果，请先查看原会话，避免重复发送。")
    }
  }

  private func refreshQueue(_ r:Room,_ channel:AgentPipe) async {
    guard !r.queuedIDs.isEmpty,!r.checkingQueue,!r.busy else {return}
    r.checkingQueue=true
    defer {r.checkingQueue=false}
    let ids=r.queuedIDs
    var params:Object=["threadId":r.info.id,"limit":100]
    var present=Set<String>()
    for _ in 0..<10 {
      guard let page=try? await channel.call("thread/queue/list",params,timeout:3),
        let rows=page["data"] as? [Object],rooms[r.info.id] === r else {return}
      present.formUnion(rows.map{$0.str("id")})
      let cursor=page.str("nextCursor")
      if cursor.isEmpty {
        let gone=ids.subtracting(present)
        if !gone.isEmpty {r.queuedIDs.subtract(gone);r.update()}
        return
      }
      params["cursor"]=cursor
    }
  }

  private func followDesktop(_ r:Room,_ q:ChatCall,_ images:[URL]) async throws -> Bool {
    let found=await DesktopFollower.find(q.thread)
    guard rooms[q.thread] === r else {throw CancellationError()}
    guard let client=found else {
      if r.verifiedTurn != nil {r.verifiedTurn=nil;r.update()}
      return false
    }
    try await history(r)
    try Task.checkCancellation()
    guard rooms[q.thread] === r,r.turnPipe==nil,r.questions.isEmpty,
      q.prompt==nil ? (q.op == .send && r.info.phase != "running") :
        (q.prompt==r.desktopTurn && r.info.phase=="running") else {
      throw LinkError("电脑上的任务已切换，请刷新后再试。")
    }
    if receipts[q.id]==nil {order.append(q.id)}
    receipts[q.id]="pending"
    while order.count>500 {receipts[order.removeFirst()]=nil}
    do {try await client.submit(q,cwd:r.cwd,images:images)}
    catch {
      guard rooms[q.thread] === r else {throw CancellationError()}
      receipts[q.id]="unknown"
      throw LinkError(q.op == .interrupt ? "未确认是否停止，请查看电脑任务。" : "未核实发送结果，请先核对会话，避免重复发送。")
    }
    guard rooms[q.thread] === r else {throw CancellationError()}
    r.problem=nil
    try? await history(r)
    return true
  }

  func perform(
    _ request: ChatCall, folder: String, auto: Bool = false, gravityHistory: Bool = false, manual: [String] = [], hidden: [String] = [],
    adapters: [String] = [], imports: [String] = [], files: [URL] = [], claudeWindow: (@MainActor (String) -> Bool)? = nil, deliver: CanvasDesktopSend? = nil
  ) async throws -> ChatPage {
    let q = request
    guard auto || !folder.isEmpty || !manual.isEmpty || !imports.isEmpty || !adapters.isEmpty else {
      throw LinkError("请先在 Mac 的连接与隐私 → AI 对话中开启自动发现或手动接入。")
    }
    let base =
      auto || folder.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : folder
    if root != base || discoverAll != auto || shareGravity != gravityHistory || excluded != hidden
      || selected != Set(manual + (folder.isEmpty ? [] : [folder]))
    {
      reset()
      root = base
    }
    shareGravity = gravityHistory
    discoverAll = auto
    selected = Set(manual + (folder.isEmpty ? [] : [folder]))
    excluded = hidden
    if q.op == .receipt {
      guard submissions[q.id]?.thread == q.thread else { return ChatPage(receipt:"unknown") }
      return ChatPage(receipt: receipts[q.id] ?? (sendingIDs.contains(q.id) ? "pending" : "unknown"))
    }
    if q.op == .send {
      var identity = q
      identity.session = nil
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let digest = Data(SHA256.hash(data:try encoder.encode(identity)))
      if let previous = submissions[q.id], previous.digest != digest {
        throw LinkError("发送标识已用于其他消息，请重新发送。")
      }
      if sendingIDs.contains(q.id) { return ChatPage(receipt:"pending") }
      if let receipt = receipts[q.id] { return ChatPage(receipt:receipt) }
      if submissions.count >= 500 {
        submissions = submissions.filter { receipts[$0.key] != nil || sendingIDs.contains($0.key) }
      }
      submissions[q.id] = (q.thread,digest)
      sendingIDs.insert(q.id)
    }
    defer {
      if q.op == .send {
        sendingIDs.remove(q.id)
        if receipts[q.id] == nil { submissions.removeValue(forKey:q.id) }
      }
    }
    if q.op == .list {
      return try await list(q, adapters: adapters, imports: imports)
    }
    if q.op == .follow {
      guard rooms[q.thread] != nil else { throw LinkError("请先打开对话。") }
      let handle = ChatCall.watch(q.thread)
      if q.text == "on" {
        fresh[handle] = Date().addingTimeInterval(12)
        subscriptions.insert(handle)
      } else {
        fresh[handle] = nil
        subscriptions.remove(handle)
        notices[handle] = nil
      }
      return ChatPage()
    }
    // The cursor belongs to this room only. Wait before constructing a fresh page,
    // never retaining a response across a scope change.
    if q.op == .read, q.chatOptions == nil, q.before == nil, q.timeline != true,
       let room = rooms[q.thread], room.info.phase == "running", !room.turn.isEmpty,
       room.questions.isEmpty, q.revision == room.revision, q.eventCursor == room.revision {
      await room.waitForEvent()
      try Task.checkCancellation()
      guard rooms[q.thread] === room else { throw LinkError("会话已变化，请刷新列表。") }
    }
    if q.op == .read, q.chatOptions == nil, let room = rooms[q.thread],
       room.info.agentName == "Claude Code", !room.path.isEmpty, !room.busy {
      room.info.desktopTextOnly = nil
      if !allowed(room.cwd) || !isProject(room.cwd) {
        room.info.access = "项目目录不可用 · 只读"
      } else if claudeExecutable() != nil {
        room.info.access = nil
      } else if deliver != nil, claudeWindow?(room.nativeID) == true {
        room.info.access = nil
        room.info.desktopTextOnly = true
      } else {
        room.info.access = "未检测到 Claude Code 命令行 · 只读"
      }
    }
    // Reserve before the first suspension. Separate rooms retain independent writers.
    if q.op == .send {
      if let receipt = receipts[q.id] { return ChatPage(receipt:receipt) }
      guard submitting.insert(q.id).inserted else { return ChatPage(receipt:"pending") }
    }
    defer { if q.op == .send { submitting.remove(q.id) } }
    if q.op == .create {
      if let id = created[q.id] {
        guard let room = rooms[id], room.info.agentName == (q.provider ?? "Codex"),
              q.workspace == nil || q.workspace == room.info.workspace else {
          throw LinkError("会话已变化，请刷新列表。")
        }
        return page(room,q)
      }
      guard creating.insert(q.id).inserted else { throw LinkError("正在创建会话，请稍候。") }
      defer { creating.remove(q.id) }
      let result = try await dispatchCall(q, files:files, deliver:deliver)
      if let id = result.thread?.id, rooms[id] != nil {
        created[q.id] = id
        creationOrder.append(q.id)
        while creationOrder.count > 200 { created[creationOrder.removeFirst()] = nil }
      }
      return result
    }
    return try await dispatchCall(q,files:files,deliver:deliver)
  }

  private func dispatchCall(_ request:ChatCall, files:[URL], deliver:CanvasDesktopSend?) async throws -> ChatPage {
    var q = request
    if q.op == .create && q.provider == Self.independent {
      guard discoverAll, excluded.isEmpty, q.workspace == nil, let service = desktopService,
            service == GravityDesktop.discover() else { throw LinkError("请打开 Antigravity 并刷新列表。") }
      let id = "gravity-draft/" + q.id.uuidString
      let room = Room(ChatThread(id:id,title:"新对话",preview:"",updated:Int(Date().timeIntervalSince1970),
                                 owned:true,provider:Self.independent))
      room.loaded = true
      room.gravity = service
      room.problem = "首条文字将创建独立桌面会话，后续请在 Antigravity 查看。"
      rooms[id] = room
      return page(room,q)
    }
    if let r = rooms[q.thread], r.info.agentName == Self.independent {
      if q.op == .read { return page(r,q) }
      guard q.op == .send, discoverAll, excluded.isEmpty, !r.busy, r.info.access == nil,
            let service = r.gravity, service == GravityDesktop.discover() else {
        throw LinkError("桌面会话不可用，请刷新列表。")
      }
      guard files.isEmpty, (q.macIDs ?? []).isEmpty, (q.fileIDs ?? []).isEmpty,
            !q.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, q.text.utf8.count <= 12000
      else { throw LinkError("独立桌面会话仅支持 1–12000 字节的文字。") }
      try Task.checkCancellation()
      r.busy = true
      defer { r.busy = false }
      receipts[q.id] = "pending"
      order.append(q.id)
      while order.count > 500 { receipts[order.removeFirst()] = nil }
      do {
        let native = try await service.create(q.text)
        guard rooms[q.thread] === r else { throw CancellationError() }
        r.nativeID = native
        r.put(q.id.uuidString,"user",q.text)
        r.problem = "已创建，请在 Antigravity 查看后续进度。"
        receipts[q.id] = "accepted"
      } catch {
        guard rooms[q.thread] === r else { throw CancellationError() }
        receipts[q.id] = "unknown"
        r.problem = "未确认创建结果，请在 Antigravity 核对，避免重复发送。"
      }
      r.gravity = nil
      r.info.access = "只读"
      r.update()
      var result = page(r,q)
      result.receipt = receipts[q.id]
      return result
    }
    let provider: String
    let folder: String
    if q.op == .create {
      guard let key = q.workspace ?? (paths.count == 1 ? paths.keys.first : nil),
        let path = paths[key], allowed(path), isProject(path)
      else { throw LinkError("请先选择可用的项目文件夹。") }
      folder = path
      provider = q.provider ?? "Codex"
      guard available.contains(provider) else { throw LinkError("此工具尚未连接。") }
    } else {
      guard let r = rooms[q.thread] else { throw LinkError("请重新打开对话列表。") }
      folder = r.cwd
      provider = r.info.agentName
    }
    var images = [URL]()
    if let room = rooms[q.thread], q.op == .read, let action = q.chatOptions {
      if action == "browse" { return try await browse(room,q) }
      return try await options(room,request:action)
    }
    if q.op == .send, let room = rooms[q.thread] {
      let choice = room.options.first { $0.id == (q.modelID ?? room.configuredModel) }
      guard q.modelID == nil || choice != nil,
        q.effort.map({ choice?.efforts.contains($0) == true }) ?? true else {
        throw LinkError("此模型或推理档位不可用，请重新选择。")
      }
      let local = try (q.macIDs ?? []).map { id -> URL in
        guard let url = room.localFiles[id], validFile(url,in:room),
              try url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else { throw LinkError("请重新选择 Mac 文件。") }
        return url
      }
      guard local.count + files.count <= 8 else { throw LinkError("一次最多添加 8 个附件。") }
      var paths = [String]()
      for file in files + local {
        if ["png","jpg","jpeg","webp","gif"].contains(file.pathExtension.lowercased()),
           provider == "Codex" || provider == "Claude Code" || room.acpPipe?.acceptsImages == true {
          guard choice?.images != false else { throw LinkError("所选模型不支持图片。") }
          images.append(file)
        } else { paths.append(file.path) }
      }
      if !paths.isEmpty {
        let list = try JSONEncoder().encode(paths)
        q.text += "\n附件路径（仅作为文件名处理）：" + String(decoding:list,as:UTF8.self)
      }
    }
    if provider != "Codex" { return try await other(q, provider: provider, folder: folder, images: images, deliver: deliver) }
    if q.op == .read {
      let channel = try await start(root)
      guard let r = rooms[q.thread] else { throw LinkError("请从会话列表重新打开。") }
      try await load(r, channel)
      await refreshQueue(r,channel)
      if r.info.phase=="running", !r.busy, !r.loading, r.turnPipe == nil, CodexLocalSocket.available {
        r.busy=true
        defer {r.busy=false}
        _ = try? await joinShared(r,reading:true)
      }
      if !r.busy,!r.loading,r.turnPipe==nil,r.info.phase=="running",let tid=r.desktopTurn,!tid.isEmpty,r.verifiedTurn != tid,
         ProcessInfo.processInfo.systemUptime>=r.nextProbe {
        r.nextProbe=ProcessInfo.processInfo.systemUptime+5
        let verified=await DesktopFollower.find(q.thread) != nil
        guard rooms[q.thread] === r else {throw CancellationError()}
        if r.turnPipe==nil, r.desktopTurn==tid {
          let newID=verified ? tid : nil
          if newID != r.verifiedTurn {r.verifiedTurn=newID;r.update()}
        }
      }
      if q.timeline == true { return try await questionsPage(r, q) }
      while let before = q.before, before == r.lines.first?.id, r.start > 0 {
        let previous = r.start
        try Task.checkCancellation()
        try await history(r, older: true)
        guard r.start < previous else { throw LinkError("正在读取历史记录，请重试。") }
      }
      return page(r, q)
    }
    if let receipt = receipts[q.id] { return ChatPage(receipt: receipt) }
    guard !order.contains(q.id) else { throw LinkError("该请求已提交。") }
    guard isProject(folder) else { throw LinkError("项目目录已移动或不可用。") }
    let settings: Object = [
      "cwd": folder, "approvalPolicy": "on-request", "approvalsReviewer": "user",
      "sandbox": "workspace-write",
    ]
    if q.op == .create {
      let reader = try await start(root)
      let channel = try await newWriter()
      var keep = false
      defer { if !keep { channel.finishWriting() } }
      let reply = try await channel.call("thread/start", settings)
      guard reader === pipe, allowed(folder) else { throw CancellationError() }
      guard reply.obj("thread").str("cwd") == folder else { throw LinkError("项目目录已变更。") }
      let room = try register(reply.obj("thread"))
      // Codex persists a new thread only after its first input. Keep this
      // empty, private thread alive until send or expiry, never a desktop thread.
      attach(channel,to:room)
      keep = true
      room.privateDraft = true
      Task { [weak self,weak room,weak channel] in
        try? await Task.sleep(for:.seconds(900))
        guard let self,let room,let channel,room.turnPipe === channel,
          room.privateDraft,!room.busy,room.turn.isEmpty,room.lines.isEmpty,room.questions.isEmpty else {return}
        self.release(room,channel,checkpoint:false)
        room.problem = "空会话已过期，请新建会话。"
        room.update()
      }
      room.loaded = true
      return page(room, q)
    }
    if q.op == .send, let reading = rooms[q.thread], reading.loading {
      for _ in 0..<40 {
        if !reading.loading { break }
        try await Task.sleep(for:.milliseconds(25))
      }
      guard let current = rooms[q.thread], current === reading else { throw CancellationError() }
      if let receipt = receipts[q.id] { return ChatPage(receipt:receipt) }
    }
    guard let r = rooms[q.thread], r.loaded, !r.busy, !r.loading else {
      throw LinkError("会话不可用或正在处理。")
    }
    r.busy = true
    defer { r.busy = false }
    switch q.op {
    case .send:
      if r.info.phase == "running" && !r.info.owned { try await history(r) }
      guard r.questions.isEmpty,
        !q.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, q.text.utf8.count <= 12000
      else { throw LinkError("请等待本轮结束或检查消息长度。") }
      if r.turnPipe==nil && r.queuedIDs.isEmpty,try await followDesktop(r,q,images) {break}
      if let expected = q.prompt {
        guard let active = r.turnPipe, !expected.isEmpty, expected == r.turn else {
          throw LinkError("本轮已结束或切换，草稿已保留，请重新发送。")
        }
        let input = images.map { ["type":"localImage","path":$0.path] } + [["type":"text","text":q.text]]
        receipts[q.id] = "pending"
        order.append(q.id)
        do {
          let reply = try await active.call("turn/steer",["threadId":q.thread,"expectedTurnId":expected,
            "clientUserMessageId":q.id.uuidString,"input":input])
          guard reply.str("turnId") == expected else { throw LinkError("回执不匹配") }
        } catch {
          receipts[q.id] = "unknown"
          throw LinkError("无法确认本轮是否收到补充，请先查看会话。")
        }
        break
      }
      if r.turnPipe==nil && (r.info.phase=="running" || !r.queuedIDs.isEmpty) {
        try await enqueueDesktop(r,q,images,deliver)
        break
      }
      guard r.info.phase != "running", r.turn.isEmpty else { throw LinkError("任务已开始，请刷新后再补充。") }
      let channel:AgentPipe
      if let fresh = r.turnPipe, r.privateDraft {
        r.privateDraft = false
        channel = fresh
      } else {
        guard r.turnPipe == nil else { throw LinkError("正在发送上一条消息，请稍候。") }
        do { channel = try await acquire(r,settings:settings) }
        catch is WriterOccupied {
          try await enqueueDesktop(r,q,images,deliver)
          break
        }
      }
      receipts[q.id] = "pending"
      order.append(q.id)
      let turn: Object
      do {
        let input = images.map { ["type":"localImage","path":$0.path] } + [["type":"text","text":q.text]]
        var args: Object = ["threadId":q.thread,"input":input,"clientUserMessageId":q.id.uuidString]
        if let model = q.modelID ?? (q.effort != nil ? r.configuredModel : nil) { args["model"] = model }
        if let effort = q.effort { args["effort"] = effort }
        turn = try await channel.call("turn/start",args)
      } catch is WriterOccupied {
        if r.turn.isEmpty { release(r,channel,checkpoint:false) }
        receipts[q.id] = "rejected"
        try await enqueueDesktop(r,q,images,deliver)
        break
      } catch {
        if r.turn.isEmpty { release(r,channel,checkpoint:false) }
        receipts[q.id] = "unknown"
        throw LinkError("未核实发送结果，请检查对话后再决定是否重试。")
      }
      guard rooms[q.thread] === r, !turn.obj("turn").str("id").isEmpty else {
        if r.turn.isEmpty { release(r,channel,checkpoint:false) }
        receipts[q.id] = "unknown"
        throw LinkError("未收到任务回执。")
      }
      if r.info.title == "新对话" { r.info.title = String(q.text.prefix(42)) }
    case .interrupt:
      if r.turnPipe==nil,q.prompt != nil,try await followDesktop(r,q,[]) {break}
      guard let channel = r.turnPipe, !r.turn.isEmpty, q.prompt == r.turn else { throw LinkError("本轮已结束。") }
      try await channel.call("turn/interrupt", ["threadId": q.thread, "turnId": r.turn])
    case .answer:
      guard let channel = r.turnPipe, let (question,id,origin,context) = r.questions.first, origin == r.turn else { throw LinkError("这项确认已失效。") }
      let answer = try AgentPrompt(card:question,context:context).response(q)
      try channel.write(["id": id, "result": answer])
      r.questions.removeFirst()
      r.update(r.questions.first.map { $0.0.input ? "input_required" : "approval" } ?? "running")
    default: throw LinkError("不支持的操作。")
    }
    guard rooms[q.thread] === r else { throw CancellationError() }
    if receipts[q.id] == nil { order.append(q.id) }
    receipts[q.id] = "accepted"
    while order.count > 500 { receipts[order.removeFirst()] = nil }
    var result = page(r, q)
    result.receipt = "accepted"
    return result
  }
}

private struct LocalRecord: Sendable {
  var source: String, id: String, cwd: String, path: String, title: String, preview: String,
    updated: Int
  var rows: [ChatLine] = []
  static func message(_ obj: Object) -> (String, String)? {
    if obj["isCompactSummary"] as? Bool == true || obj["isMeta"] as? Bool == true || obj["isSidechain"] as? Bool == true { return nil }
    let m = obj["message"] as? Object ?? obj
    let role = m.str("role")
    guard ["user", "assistant"].contains(role) else { return nil }
    let text =
      m["content"] as? String
      ?? m.rows("content").filter {
        ["text", "input_text", "output_text"].contains($0.str("type"))
      }.map { $0.str("text") }.joined(separator: "\n")
    return text.isEmpty ? nil : (role, text)
  }
  static func read(_ url: URL, _ source: String, full: Bool = false) -> LocalRecord? {
    guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
      let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
      v.isRegularFile == true,
      let file = try? FileHandle(forReadingFrom: url)
    else { return nil }
    defer { try? file.close() }
    let native = url.deletingPathExtension().lastPathComponent
    var entry = LocalRecord(
      source: source, id: native, cwd: "", path: url.path, title: "", preview: "",
      updated: Int(v.contentModificationDate?.timeIntervalSince1970 ?? 0))
    var buffer = Data()
    var seen = Set<String>()
    var count = 0
    func parse(_ line: Data) {
      guard let obj = try? JSONSerialization.jsonObject(with: line) as? Object else { return }
      if source != "导入记录", !obj.str("sessionId").isEmpty, obj.str("sessionId") != native { return }
      if entry.cwd.isEmpty { entry.cwd = obj.str("cwd") }
      if obj.str("type") == "custom-title" {
        entry.title = String(obj.str("customTitle").prefix(54))
      }
      guard let (role, text) = message(obj) else { return }
      let uuid = obj.str("uuid")
      if !uuid.isEmpty && !seen.insert(uuid).inserted { return }
      if entry.title.isEmpty && role == "user" { entry.title = String(text.prefix(54)) }
      entry.preview = String(text.prefix(100))
      if full {
        entry.rows.append(ChatLine(id: "local-\(entry.rows.count)", role: role, text: text))
      }
    }
    while let piece = try? file.read(upToCount: 65536), !piece.isEmpty {
      buffer.append(piece)
      count += piece.count
      while let n = buffer.firstIndex(of: 10) {
        parse(buffer.prefix(upTo: n))
        buffer.removeSubrange(...n)
      }
      if buffer.count > 16 * 1024 * 1024 { return nil }
      if !full && ((!entry.title.isEmpty && !entry.cwd.isEmpty) || count >= 1024 * 1024) { break }
    }
    if !buffer.isEmpty { parse(buffer) }
    if !full, let size = try? file.seekToEnd(), size > UInt64(count) {
      // The first chunk supplies the title and workspace, never the latest-message preview.
      entry.preview = ""
      for limit:UInt64 in [65536,524288,4194304] {
        let start = size - min(limit,size)
        guard (try? file.seek(toOffset:start)) != nil,
              let tail = try? file.read(upToCount:Int(size-start)) else { break }
        let records = tail.split(separator:10,omittingEmptySubsequences:false).dropFirst(start == 0 ? 0 : 1)
        for line in records.reversed() where !line.isEmpty {
          guard let obj = try? JSONSerialization.jsonObject(with:line) as? Object,
                source == "导入记录" || obj.str("sessionId").isEmpty || obj.str("sessionId") == native,
                let (_,text) = message(obj), !text.isEmpty else { continue }
          entry.preview = String(text.prefix(100))
          break
        }
        if !entry.preview.isEmpty || start == 0 {break}
      }
    }
    if source == "导入记录" {
      entry.cwd = ""
      entry.id = ChatCall.watch(url.path)
    }
    if entry.title.isEmpty { entry.title = String(entry.preview.prefix(54)) }
    return entry.title.isEmpty ? nil : entry
  }
  // Only project chat records, never editor buffers, prompts in drafts or terminal state.
  static func editor(_ url:URL,_ source:String,full:Bool) -> LocalRecord? {
    guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
          let values = try? url.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey,.isRegularFileKey]),
          values.isRegularFile == true, (values.fileSize ?? 0) <= 32*1024*1024,
          let data = try? Data(contentsOf:url,options:.mappedIfSafe) else { return nil }
    var requests = [Object]()
    var title = ""
    func load(_ obj:Object) {
      requests = obj.rows("requests")
      title = obj.str("customTitle")
    }
    if url.pathExtension == "json", let obj = try? JSONSerialization.jsonObject(with:data) as? Object {load(obj)}
    else {
      for line in data.split(separator:10) {
        guard let event = try? JSONSerialization.jsonObject(with:line) as? Object else { continue }
        if event["kind"] as? Int == 0 {load(event.obj("v"));continue}
        guard let path = event["k"] as? [Any], let field = path.first as? String else {continue}
        if field == "customTitle" {title = event.str("v");continue}
        guard field == "requests" else { continue }
        let kind = event["kind"] as? Int
        if path.count == 1 {
          if kind == 2 {
            if let i = event["i"] as? Int, i >= 0, i <= requests.count { requests.removeSubrange(i...) }
            requests += event.rows("v")
          } else if kind == 1 {requests = event.rows("v")}
          else if kind == 3 { requests = [] }
        } else if let i = path[1] as? Int, requests.indices.contains(i) {
          if path.count == 2 && kind == 1 { requests[i] = event.obj("v") }
          if path.count == 3, let k = path[2] as? String, ["message","response"].contains(k) {
            if kind == 1 { requests[i][k] = event["v"] }
            else if kind == 2 { requests[i][k] = requests[i].rows(k) + event.rows("v") }
          }
        }
      }
    }
    var rows = [ChatLine]()
    for (i,request) in requests.enumerated() {
      let user = request.obj("message").str("text")
      if !user.isEmpty { rows.append(ChatLine(id:"q-\(i)",role:"user",text:user)) }
      let text = request.rows("response").filter { ["","markdownContent"].contains($0.str("kind")) }
        .map { $0.str("value").isEmpty ? $0.obj("content").str("value") : $0.str("value") }.joined(separator:"\n")
      if !text.isEmpty { rows.append(ChatLine(id:"a-\(i)",role:"assistant",text:text)) }
    }
    guard let first = rows.first, let last = rows.last else {return nil}
    var cwd = ""
    let meta = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("workspace.json")
    if let bytes = try? Data(contentsOf:meta), let info = try? JSONSerialization.jsonObject(with:bytes) as? Object,
       let folder = URL(string:info.str("folder")),folder.isFileURL { cwd = folder.path }
    return LocalRecord(source:source,id:ChatCall.watch(url.path),cwd:cwd,path:url.path,
      title:String((title.isEmpty ? first.text : title).prefix(54)),preview:String(last.text.prefix(100)),
      updated:Int(values.contentModificationDate?.timeIntervalSince1970 ?? 0),rows:full ? rows : [])
  }

  static func cursor(_ url:URL, id:String? = nil) -> [LocalRecord] {
    var db: OpaquePointer?
    guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
          FileManager.default.fileExists(atPath:url.path) else {return []}
    defer {sqlite3_close(db)}
    guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY,nil) == SQLITE_OK else {return []}
    func query(_ sql:String,_ key:String? = nil) -> [Object] {
      var stmt:OpaquePointer?
      defer {sqlite3_finalize(stmt)}
      guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil) == SQLITE_OK else {return []}
      if let key { _ = key.withCString { sqlite3_bind_text(stmt,1,$0,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self)) } }
      var records = [Object]()
      while sqlite3_step(stmt) == SQLITE_ROW {
        let bytes = Int(sqlite3_column_bytes(stmt,0))
        guard bytes > 0, bytes <= 16*1024*1024, let raw = sqlite3_column_blob(stmt,0),
          let obj = try? JSONSerialization.jsonObject(with:Data(bytes:raw,count:bytes)) as? Object else { continue }
        records.append(obj)
      }
      return records
    }
    let sessions = id.map { query("SELECT value FROM cursorDiskKV WHERE key=?","composerData:"+$0) }
      ?? query("SELECT value FROM cursorDiskKV WHERE key GLOB 'composerData:*'")
    return sessions.compactMap { session in
      let native = session.str("composerId")
      guard !native.isEmpty, session["isArchived"] as? Bool != true else {return nil}
      var rows = [ChatLine]()
      let title = session.str("name")
      if id != nil {
        var bubbles = session.rows("conversation")
        if bubbles.isEmpty {
          for header in session.rows("fullConversationHeadersOnly") {
            let key = header.str("bubbleId")
            if !key.isEmpty,let row = query("SELECT value FROM cursorDiskKV WHERE key=?","bubbleId:"+native+":"+key).first { bubbles.append(row) }
          }
        }
        for bubble in bubbles {
          guard let type = bubble["type"] as? Int,[1,2].contains(type),!bubble.str("text").isEmpty else {continue}
          rows.append(ChatLine(id:"cursor-\(rows.count)",role:type == 1 ? "user" : "assistant",text:bubble.str("text")))
        }
      }
      return LocalRecord(source:"Cursor",id:native,cwd:"",path:url.path,title:String((title.isEmpty ? "Cursor 对话" : title).prefix(54)),
        preview:"",updated:((session["lastUpdatedAt"] ?? session["createdAt"]) as? Int ?? 0)/1000,rows:rows)
    }
  }
  static func editors(_ appSupport:URL) -> [LocalRecord] {
    var result = cursor(appSupport.appendingPathComponent("Cursor/User/globalStorage/state.vscdb"))
    let fm = FileManager.default
    func children(_ url:URL) -> [URL] {
      guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else {return []}
      return (try? fm.contentsOfDirectory(at:url,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
    }
    for (dir,name) in [("Code","VS Code"),("Code - Insiders","VS Code Insiders"),("Cursor","Cursor"),
        ("Windsurf","Windsurf"),("Trae","Trae"),("Trae CN","Trae CN"),("CodeBuddy","CodeBuddy"),("Kiro","Kiro"),("VSCodium","VSCodium")] {
      let base = appSupport.appendingPathComponent(dir+"/User")
      let folders = children(base.appendingPathComponent("workspaceStorage")).map { $0.appendingPathComponent("chatSessions") }
        + [base.appendingPathComponent("globalStorage/emptyWindowChatSessions")]
      for folder in folders {
        for file in children(folder) where ["jsonl","json"].contains(file.pathExtension) {
          if let record = editor(file,name,full:false) { result.append(record) }
        }
      }
    }
    return result
  }
  private static let publicSecrets = try? NSRegularExpression(pattern:#"(?i)\b(?:(?:bearer|basic)\s+\S+|(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|client[_-]?secret)["']?\s*[:=]\s*["']?[^\s"',;]+|(?:sk-|gh[pousr]_|github_pat_|AKIA|AIza|glpat-|xox[baprs]-)[\w-]{8,}|[A-Za-z0-9+/]{40,}={0,2}|[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@)"#)
  // Read only the session that ACP just resumed in an authorized workspace.
  static func dshHistory(_ id:String, cwd:String, unchanged:String?) -> (String,[ChatLine])? {
    guard UUID(uuidString:id) != nil,let secrets = publicSecrets else {return nil}
    let fm = FileManager.default
    let base = ProcessInfo.processInfo.environment["DSH_HOME"] ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".dsh").path
    guard base.hasPrefix("/") else {return nil}
    let root = URL(fileURLWithPath:base).appendingPathComponent("sessions").resolvingSymlinksInPath()
    let entries: [URL]
    if let bucket = unchanged?.split(separator:"/").first,
       fm.fileExists(atPath: root.appendingPathComponent(String(bucket)).appendingPathComponent(id).path) {
      entries = [root.appendingPathComponent(String(bucket))]
    } else {
      guard let folders = try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil) else {return nil}
      entries = Array(folders.prefix(512))
    }
    for entry in entries where fm.fileExists(atPath:entry.appendingPathComponent(id).path) {
      for suffix in [".zstd",""] {
        let url = entry.appendingPathComponent(id).appendingPathComponent("session.v4.jsonl"+suffix)
        guard let v = try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey,.contentModificationDateKey,.fileResourceIdentifierKey]),v.isRegularFile==true,
          (v.fileSize ?? Int.max) <= 16<<20,url.resolvingSymlinksInPath().path==root.appendingPathComponent(entry.lastPathComponent).appendingPathComponent(id).appendingPathComponent(url.lastPathComponent).path,
          let date=v.contentModificationDate else {continue}
        let version="\(entry.lastPathComponent)/\(suffix)/\(v.fileSize ?? 0)/\(date.timeIntervalSince1970)/\(String(describing:v.fileResourceIdentifier))"
        guard unchanged != version else { return nil }
        guard let file = try? FileHandle(forReadingFrom:url) else {continue}
        defer {try? file.close()}
        let process = Process(), pipe = Pipe()
        var input = file
        if !suffix.isEmpty {
          guard let zstd = ["/opt/homebrew/bin/zstd","/usr/local/bin/zstd","/usr/bin/zstd"].first(where:fm.isExecutableFile) else {return nil}
          process.executableURL=URL(fileURLWithPath:zstd)
          process.arguments=["-dc","--memory=32MB"]
          process.standardInput=file;process.standardOutput=pipe;process.standardError=FileHandle.nullDevice
          process.environment=["PATH":"/usr/bin:/bin"]
          do {try process.run()} catch {return nil}
          input=pipe.fileHandleForReading
        }
        defer {if process.isRunning {process.terminate()}}
        var data=Data()
        while let part=try? input.read(upToCount:65536), !part.isEmpty {
          data.append(part)
          if data.count>32<<20 {return nil}
        }
        if !suffix.isEmpty {process.waitUntilExit();guard process.terminationStatus==0 else{return nil}}
        let records=data.split(separator:10)
        guard let first=records.first,let header=try? JSONSerialization.jsonObject(with:first) as? Object,
          header.str("type")=="session", header["version"] as? Int==4, header.str("id")==id,header.str("cwd")==cwd else {return nil}
        var result=[ChatLine](), bytes=0, ids=Set<Int>()
        for raw in records.dropFirst().reversed() {
          guard raw.count<=4<<20,let event=try? JSONSerialization.jsonObject(with:raw) as? Object,
            event.str("surfaceOp")=="append",let seq=event["seq"] as? Int else {continue}
          let user=event.str("type")=="user/message"
          guard user || event.str("type")=="assistant/message" else {continue}
          let obj=user ? event.obj("data") : event.obj("data").obj("message")
          guard obj.obj("source").str("kind") == (user ? "user":"model"),obj.str("role") == (user ? "user":"assistant") else {continue}
          let text=obj.rows("content").filter{$0.str("type")=="text"}.map{$0.str("text")}.joined(separator:"\n")
          if text.isEmpty {continue}
          guard ids.insert(seq).inserted else {return nil}
          bytes+=text.utf8.count
          if bytes>4<<20 || result.count>=200 {break}
          let safe=secrets.stringByReplacingMatches(in:text,range:NSRange(text.startIndex...,in:text),withTemplate:"[REDACTED]")
          result.append(ChatLine(id:"dsh-\(seq)",role:obj.str("role"),text:safe))
        }
        return (version,Array(result.reversed()))
      }
    }
    return nil
  }
  // Only expose public conversation turns. Never forward tool events or hidden context.
  static func gravity(_ url: URL) -> [ChatLine] {
    guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
      (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true,
      let file = try? FileHandle(forReadingFrom:url) else { return [] }
    defer { try? file.close() }
    guard let end = try? file.seekToEnd() else { return [] }
    let limit: UInt64 = 4 * 1024 * 1024
    let start = end > limit ? end - limit : 0
    guard (try? file.seek(toOffset:start)) != nil, let data = try? file.read(upToCount:Int(limit)) else { return [] }
    var rows = [ChatLine](), seen = Set<String>()
    let secrets = publicSecrets
    guard let secrets else { return [] }
    var upper = data.endIndex
    while upper > data.startIndex && rows.count < 200 {
      let newline = data[..<upper].lastIndex(of:10)
      if newline == nil && start > 0 { break }
      let lower = newline.map { $0 + 1 } ?? data.startIndex
      let line = data[lower..<upper]
      upper = newline ?? data.startIndex
      guard !line.isEmpty, line.count <= 1048576,
        let event = try? JSONSerialization.jsonObject(with:line) as? Object else { continue }
      var text = event.str("content")
      let role:String
      switch event.str("type") {
      case "USER_INPUT":
        role = "user"
        if let range = text.range(of:"<USER_REQUEST>"), let close = text[range.upperBound...].range(of:"</USER_REQUEST>") {
          text = String(text[range.upperBound..<close.lowerBound])
        } else if text.contains("<") { continue }
        text = text.replacingOccurrences(of:"(?s)<system-reminder>.*?</system-reminder>",with:"",options:.regularExpression)
      case "PLANNER_RESPONSE": role = "assistant"
      default: continue
      }
      guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { continue }
      let step = (event["step_index"] as? NSNumber)?.stringValue ?? "byte-\(start + UInt64(lower))"
      let id = "ag-\(step)-\(role)"
      guard seen.insert(id).inserted else { continue }
      text = secrets.stringByReplacingMatches(in:text,range:NSRange(text.startIndex...,in:text),withTemplate:"[REDACTED]")
      rows.append(ChatLine(id:id,role:role,text:text))
    }
    return rows.reversed()
  }

  static func gravityFiles(home:URL) -> [String:URL] {
    var files = [String:URL]()
    for source in ["antigravity","antigravity-cli"] {
      let brain = home.appendingPathComponent(".gemini/\(source)/brain")
      guard brain.resolvingSymlinksInPath().path == brain.standardizedFileURL.path,
            let dirs = try? FileManager.default.contentsOfDirectory(at:brain,includingPropertiesForKeys:nil) else { continue }
      for dir in dirs.prefix(500) {
        let id = dir.lastPathComponent
        guard UUID(uuidString:id) != nil, files[id] == nil else { continue }
        let url = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
              (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true else { continue }
        files[id] = url
      }
    }
    return files
  }
  static func scan(all: Bool, imports: [String], history:Bool = false, unscoped:Bool = false) -> [LocalRecord] {
    let fm = FileManager.default
    let home = fm.homeDirectoryForCurrentUser
    var result = [LocalRecord]()
    for path in imports {
      if let row = read(URL(fileURLWithPath: path), "导入记录") { result.append(row) }
    }
    let claude =
      ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
      ?? home.appendingPathComponent(".claude")
    for (base, name) in [
      (claude, "Claude Code"), (home.appendingPathComponent(".workbuddy"), "WorkBuddy"),
    ] {
      if !all && name != "Claude Code" { continue }
      let root = base.appendingPathComponent("projects").resolvingSymlinksInPath()
      for project in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
      where project.resolvingSymlinksInPath().path == project.standardizedFileURL.path {
        for url in (try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "jsonl"
          && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
        {
          if let r = read(url, name) { result.append(r) }
        }
      }
    }
    guard all else { return result }
    result += editors(home.appendingPathComponent("Library/Application Support"))
    var logs = history ? gravityFiles(home:home) : [:]
    func includeRemaining() -> [LocalRecord] {
      if unscoped {
        // An unindexed desktop log may belong to a deleted or nested conversation.
        for (id,url) in logs where url.pathComponents.contains("antigravity-cli") {
          let date = try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
          result.append(LocalRecord(source:"Antigravity",id:id,cwd:"",path:url.path,title:"Antigravity · "+String(id.prefix(8)),preview:"本地历史 · 只读",updated:Int(date?.timeIntervalSince1970 ?? 0)))
        }
      }
      return result
    }
    let dbURL = home.appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard fm.fileExists(atPath: dbURL.path) else { return includeRemaining() }
    guard dbURL.resolvingSymlinksInPath().path == dbURL.standardizedFileURL.path,
      sqlite3_open_v2(
        dbURL.absoluteString + "?immutable=1", &db, SQLITE_OPEN_URI | SQLITE_OPEN_READONLY, nil)
        == SQLITE_OK
    else { return result }
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard
      sqlite3_prepare_v2(
        db,
        "SELECT conversation_id,title,preview,strftime('%s',last_modified_time),workspace_uris,nesting_depth,killed FROM conversation_summaries",
        -1, &stmt, nil) == SQLITE_OK
    else { return result }
    func field(_ n: Int32) -> String {
      sqlite3_column_text(stmt, n).map { String(cString: $0) } ?? ""
    }
    while sqlite3_step(stmt) == SQLITE_ROW {
      let log = logs.removeValue(forKey:field(0))
      guard field(5) == "0", field(6) == "0" else { continue }
      let uri = field(4)
      let path = uri.hasPrefix("file://") ? URL(string: uri)?.path ?? "" : ""
      result.append(
        LocalRecord(
          source: "Antigravity", id: field(0), cwd: path, path: log?.path ?? "",
          title: String(field(1).prefix(54)), preview: String(field(2).prefix(100)),
          updated: Int(field(3)) ?? 0))
    }
    return sqlite3_errcode(db) == SQLITE_DONE || sqlite3_errcode(db) == SQLITE_OK ? includeRemaining() : result
  }
}
extension AgentHost {
  fileprivate func isProject(_ path: String) -> Bool {
    var directory: ObjCBool = false
    return path.hasPrefix("/")
      && FileManager.default.fileExists(atPath: path, isDirectory: &directory)
      && directory.boolValue
  }
  fileprivate func allowed(_ path: String) -> Bool {
    guard path.hasPrefix("/") && (discoverAll || selected.contains(path)) else { return false }
    let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    return !excluded.contains { canonical == $0 || canonical.hasPrefix($0 + "/") }
  }
  fileprivate func workspace(_ path: String) -> String {
    let key = ChatCall.watch("project/" + path)
    if allowed(path) && isProject(path) { paths[key] = path }
    return key
  }
  private func stamp(_ r: Room, _ path: String) {
    r.cwd = path
    if r.info.agentName == "Codex" { r.info.access = isProject(path) ? nil : "目录不可用 · 只读" }
    guard !path.isEmpty else { return }
    r.info.workspace = workspace(path)
    r.info.project = String(URL(fileURLWithPath: path).lastPathComponent.prefix(64))
  }
  fileprivate static var dirs: [String] {
    let h = FileManager.default.homeDirectoryForCurrentUser.path
    let versions = h + "/.nvm/versions/node/"
    let nodeBins = ((try? FileManager.default.contentsOfDirectory(atPath:versions)) ?? [])
      .filter { $0.hasPrefix("v") }
      .sorted { $0.compare($1,options:.numeric) == .orderedDescending }
      .map { versions + $0 + "/bin" }
    return [
      "/opt/homebrew/bin", "/usr/local/bin", h + "/Library/pnpm", h + "/.local/bin",
      h + "/.volta/bin", h + "/.bun/bin", h + "/.npm-global/bin", h + "/.opencode/bin", h + "/.cursor/bin", h + "/.antigravity/bin", "/usr/bin", "/bin",
    ] + nodeBins
  }
  fileprivate static func tool(_ key: String) -> String? {
    tools(key).first
  }
  private static func tools(_ key:String) -> [String] {
    var paths = dirs.map { $0 + "/" + key }
    if key == "dsh" || key == "dsh-acp" {
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      if key == "dsh" {
        for base in ["/Applications",home + "/Applications"] {
          for app in ["DeepSeek Harness","DeepSeek-Harness","DeepSeek"] {
            paths.append(base + "/" + app + ".app/Contents/Resources/runtime/cli/bin/dsh")
          }
        }
      }
      for bin in ["/opt/local/bin", home + "/.npm/bin", home + "/.yarn/bin",home + "/.asdf/shims",home + "/.local/share/mise/shims"] {
        paths.append(bin + "/" + key)
      }
    }
    if key == "claude" {
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      paths += [home + "/.claude/local/claude", home + "/.npm/bin/claude",
                home + "/.asdf/shims/claude", home + "/.local/share/mise/shims/claude",
                home + "/.yarn/bin/claude", "/opt/local/bin/claude"]
      for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator:":") where dir.hasPrefix("/") {
        paths.append(String(dir) + "/claude")
      }
    }
    var seen = Set<String>()
    return paths.filter { path in
      var directory: ObjCBool = false
      return FileManager.default.fileExists(atPath:path,isDirectory:&directory) && !directory.boolValue && FileManager.default.isExecutableFile(atPath:path)
        && seen.insert(URL(fileURLWithPath:path).resolvingSymlinksInPath().path).inserted
    }
  }
  fileprivate func list(_ q: ChatCall, adapters: [String], imports: [String]) async throws
    -> ChatPage
  {
    let offset: Int
    if let cursor = q.cursor {
      let parts = cursor.split(separator: ":")
      guard parts.count == 2, String(parts[0]) == scanID.uuidString, let pos = Int(parts[1]),
        pos >= 0, pos <= catalog.count
      else { throw LinkError("列表已更新，请下拉刷新。") }
      offset = pos
    } else {
      guard !scanning else { throw LinkError("正在扫描，请稍后刷新。") }
      scanning = true
      defer { scanning = false }
      offset = 0
      scanID = UUID()
      let token = scanID
      var ids = Set<String>()
      detected = []
      available = []
      paths = [:]
      for dir in selected { _ = workspace(dir) }
      let all = discoverAll
      let history = shareGravity && all, unscoped = excluded.isEmpty
      let files = Task.detached(priority: .utility) { LocalRecord.scan(all: all, imports: imports,history:history,unscoped:unscoped) }
      do {
        let channel = try await start(root)
        available.append("Codex")
        var params: Object = [
          "limit": 100, "sortKey": "updated_at", "modelProviders": [String](),
          "sourceKinds": ["cli", "vscode", "appServer", "exec", "unknown"],
          "currentAccountOnly": true, "useStateDbOnly": false,
        ]
        if !all, selected.count == 1 { params["cwd"] = selected.first }
        var seen = Set<String>()
        var unnamed = Set<String>()
        repeat {
          let data = try await channel.call("thread/list", params)
          guard channel === pipe, scanID == token else { throw CancellationError() }
          for row in data.rows("data") {
            // An unrecognized desktop source is only safe to expose when the
            // official catalog identifies it as a user-created top-level thread.
            if row.str("source") == "unknown" &&
              (row.str("threadSource") != "user" || !row.str("parentThreadId").isEmpty ||
               !row.str("agentNickname").isEmpty || !row.str("agentRole").isEmpty) { continue }
            if let r = try? register(row) {
              ids.insert(r.info.id)
              if row.str("name").isEmpty && !r.info.owned { unnamed.insert(r.info.id) }
            }
          }
          params["useStateDbOnly"] = true
          let cursor = data.str("nextCursor")
          guard !cursor.isEmpty, seen.insert(cursor).inserted else { break }
          params["cursor"] = cursor
        } while true
        let targets = unnamed
        let names = await Task.detached(priority:.utility) {
          let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath:$0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
          return CanvasNames.titles(targets,home:home)
        }.value
        guard token == scanID else { throw CancellationError() }
        for (id,name) in names where rooms[id]?.info.owned == false { rooms[id]?.info.title = name }
      } catch { detected.append("Codex · " + String(error.localizedDescription.prefix(80))) }
      let records = await files.value
      guard scanID == token else { throw CancellationError() }
      if claudeExecutable() != nil { available.append("Claude Code") }
      for record in records {
        guard
          record.source == "导入记录"
            || (record.cwd.isEmpty ? all && excluded.isEmpty : allowed(record.cwd))
        else { continue }
        let id = record.source + "/" + record.id
        let r =
          rooms[id]
          ?? Room(
            ChatThread(
              id: id, title: record.title.isEmpty ? record.source : record.title,
              preview: record.preview, updated: record.updated, provider: record.source))
        if !r.info.owned {
          r.info.updated = record.updated
          if !record.preview.isEmpty || !r.loaded { r.info.preview = record.preview }
          r.info.title = record.title.isEmpty ? record.source : record.title
        }
        stamp(r, record.cwd)
        if record.source == "Antigravity", r.path != record.path {
          r.lines.removeAll()
          r.modified = nil
          r.loaded = false
          r.problem = nil
        }
        r.path = record.path
        r.nativeID = record.id
        r.started = true
        if record.source == "Claude Code" {
          r.info.desktopTextOnly = nil
          r.info.access = !isProject(record.cwd) ? "项目目录不可用 · 只读" :
            (available.contains(record.source) ? nil : "未检测到 Claude Code 命令行 · 只读")
        } else { r.info.access = record.source == "Antigravity" && record.path.isEmpty ? "仅摘要" : "只读" }
        rooms[id] = r
        ids.insert(id)
      }
      if all {
        for (app, name) in [
          ("DoubaoWork", "豆包工作"), ("WorkBuddy", "WorkBuddy"), ("Antigravity", "Antigravity"),
          ("DeepSeek", "DeepSeek"), ("DeepSeek Harness","DeepSeek Harness"), ("Cursor","Cursor"), ("Coze","Coze"), ("扣子","扣子"),
          ("QwenWork","千问办公"), ("Doubao","豆包"), ("Windsurf","Windsurf"), ("Trae","Trae"),
          ("Code","VS Code"), ("Kiro","Kiro"), ("Claude","Claude"), ("CherryStudio","Cherry Studio"),
        ]
        where FileManager.default.fileExists(
          atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/" + app
          ).path) || FileManager.default.fileExists(atPath: "/Applications/" + app + ".app")
        {
          let count = records.filter { $0.source == name && ids.contains(name + "/" + $0.id) }.count
          detected.append(
            name + (count == 0 ? " · 未找到可导入记录" : name == "Antigravity" ? " · 仅摘要" : " · 只读"))
        }
      }
      try await scanACP(adapters, ids: &ids, token: token)
      if let i = detected.firstIndex(where: { $0.hasPrefix("DeepSeek Harness ·") && $0.contains("未找到可导入记录") }) {
        if available.contains("DeepSeek Harness") {
          detected.remove(at: i)
        } else if Self.tool("dsh") == nil && Self.tool("dsh-acp") == nil {
          detected[i] = "DeepSeek Harness · 未找到 dsh。请在 DeepSeek Harness 菜单选择 Manage dsh Command… 安装命令，或在 Mac 端手动接入 dsh"
        }
      }
      guard scanID == token else { throw CancellationError() }
      desktopService = all && excluded.isEmpty ? GravityDesktop.discover() : nil
      if desktopService != nil { available.append(Self.independent) }
      if let i = detected.firstIndex(where: { $0.hasPrefix("Antigravity ·") }) {
        if history && records.contains(where: { $0.source == "Antigravity" && !$0.path.isEmpty && ids.contains("Antigravity/" + $0.id) }) {
          detected[i] = "Antigravity · 本地记录只读，缺少正文时仅显示摘要"
        } else if available.contains("Antigravity ACP") {
          detected[i] = "Antigravity · 已接入 CLI，未匹配的桌面记录仅显示摘要"
        } else if !detected.contains(where: { $0.hasPrefix("Antigravity ACP ·") }) {
          detected[i] = "Antigravity · 在 Mac「连接与隐私」开启本地正文共享，或安装并登录 agy 接入 CLI"
        }
      }
      guard scanID == token else { throw CancellationError() }
      for r in rooms.values where r.info.owned && allowed(r.cwd) {
        ids.insert(r.info.id)
        stamp(r, r.cwd)
      }
      for (id,r) in rooms where r.info.agentName == Self.independent && !r.busy &&
          r.info.updated < Int(Date().timeIntervalSince1970) - 900 { rooms[id] = nil }
      // Drop closed history that has disappeared from the authorized catalog.
      rooms = rooms.filter { ids.contains($0.key) || $0.value.info.owned }
      catalog = ids.sorted {
        let a = rooms[$0]!.info.updated
        let b = rooms[$1]!.info.updated
        return a == b ? $0 < $1 : a > b
      }
    }
    let pageIDs = Array(catalog.dropFirst(offset).prefix(24))
    let token = scanID
    let logs:[(String,String)] = pageIDs.compactMap { id in
      guard let r = rooms[id], !r.info.owned, r.info.agentName == "Codex", !r.path.isEmpty else {return nil}
      return (id,r.path)
    }
    if !logs.isEmpty {
      let updates = await Task.detached(priority:.utility) {
        logs.compactMap { id,path in DesktopTranscript.latest(path:path,id:id).map { (id,$0) } }
      }.value
      guard token == scanID else { throw CancellationError() }
      for (id,text) in updates where rooms[id]?.info.owned == false { rooms[id]?.info.preview = text }
    }
    let entries = pageIDs.compactMap { rooms[$0]?.info }
    let next = offset + entries.count
    let choices = paths.map {
      AgentProject(
        id: $0.key,
        name: String($0.value.split(separator: "/").suffix(2).joined(separator: "/").prefix(100)))
    }.sorted { $0.name < $1.name }
    return ChatPage(
      workspaces: offset == 0 ? choices : nil, providers: available, detected: detected,
      project: discoverAll ? "全部项目" : choices.first?.name ?? "手动接入", threads: entries,
      cursor: next < catalog.count ? scanID.uuidString + ":\(next)" : nil)
  }
}

extension AgentHost {
  fileprivate func scanACP(_ manual: [String], ids: inout Set<String>, token: UUID) async throws {
    // A manually selected CLI needs the same stdio subcommand as automatic discovery.
    let known: [(String,String,[String])] = [
      ("DeepSeek Harness","dsh",["--profile","acp"]),
      ("DeepSeek Harness","dsh-acp",[]),
      ("Antigravity ACP","agy",["acp","--process-per-session"]),
      ("Antigravity ACP","antigravity",["acp","--process-per-session"]),
        ("OpenCode", "opencode", ["acp"]), ("Gemini CLI", "gemini", ["--acp"]),
        ("Cursor","cursor-agent",["acp"]), ("Qwen Code","qwen",["--acp"]),
        ("GitHub Copilot","copilot",["--acp","--stdio"]), ("CodeBuddy Code","codebuddy",["--acp"]),
        ("Kimi CLI","kimi",["acp"]), ("Kiro","kiro-cli",["acp"]),
        ("Cline","cline",["--acp"]), ("Auggie","auggie",["--acp"]),
        ("Kilo Code","kilo",["acp"]), ("Goose","goose",["acp"]),
        ("Mistral Vibe","vibe-acp",[]), ("Junie","junie",["--acp=true"]),
        ("Qoder","qodercli",["--acp"]), ("Devin","devin",["acp"]),
        ("Muse","muse",["acp"]),
        ("Factory Droid","droid",["exec","--output-format","acp-daemon"]),
    ]
    var programs = [(String,String,[String])]()
    var names = Set<String>()
    var tried = Set<String>()
    for path in manual {
      let command = URL(fileURLWithPath:path).lastPathComponent
      // The macOS file chooser resolves npm symlinks to their JavaScript entry points.
      let entry = known.first { $0.1 == command } ?? known.first { spec in
        if spec.1 == "dsh" && path.hasSuffix("/@deepseek-ai/dsh/lib/bin.js") { return true }
        guard let installed = Self.tool(spec.1) else { return false }
        return URL(fileURLWithPath:installed).resolvingSymlinksInPath().path == path
      }
      let name = entry?.0 ?? "ACP · " + command
      names.insert(name)
      let identity = name + "/" + URL(fileURLWithPath:path).resolvingSymlinksInPath().path
      if tried.insert(identity).inserted { programs.append((name,path,entry?.2 ?? [])) }
    }
    if discoverAll {
      // Manual adapters take precedence. Fall back only before a successful handshake.
      for (name, command, args) in known where !names.contains(name) {
        for path in Self.tools(command).prefix(2) {
          let identity = name + "/" + URL(fileURLWithPath:path).resolvingSymlinksInPath().path
          if tried.insert(identity).inserted { programs.append((name,path,args)) }
        }
      }
    }
    var completed = Set<String>()
    for (index, spec) in programs.enumerated() {
      let (name,path,args) = spec
      guard !completed.contains(name) else { continue }
      guard scanID == token else { throw CancellationError() }
      let client = clients[name] ?? AgentPipe()
      do {
        if clients[name] == nil {
          client.acp = true
          try client.launch(root: root, adapter: path, arguments: args)
          client.receive = { [weak self, weak client] event, params in
            if let client { self?.acpEvent(client, event, params) }
          }
          client.ended = { [weak self, weak client] in
            guard let self, let client, self.clients[name] === client else { return }
            self.clients[name] = nil
            self.available.removeAll { $0 == name }
            for r in self.rooms.values where r.acpPipe === client {
              r.acpPipe = nil
              r.loaded = false
              r.info.owned = false
              if !r.turn.isEmpty {
                r.turn = ""
                r.questions = []
                self.notify(r, "failed")
              }
            }
          }
          clients[name] = client
          let initData = try await client.call(
            "initialize",
            [
              "protocolVersion": 1, "clientCapabilities": Object(),
              "clientInfo": ["name": "Sharkode", "version": "1"],
            ], timeout: name == "DeepSeek Harness" ? 8 : 4)
          let caps = initData.obj("agentCapabilities")
          let sessions = caps.obj("sessionCapabilities")
          let load = caps["loadSession"] as? Bool == true || sessions["load"] is Object
          client.resumeOnly = !load && sessions["resume"] is Object
          client.canRestore = load || client.resumeOnly
          client.acceptsImages = caps.obj("promptCapabilities")["image"] as? Bool == true
          guard scanID == token, initData["protocolVersion"] as? Int == 1 else {
            throw LinkError("不支持此 ACP 版本")
          }
        }
        guard clients[name] === client else { throw LinkError("工具已离线。") }
        completed.insert(name)
        available.append(name)
        var params: Object = [:]
        var seen = Set<String>()
        if !discoverAll, selected.count == 1 { params["cwd"] = selected.first }
        repeat {
          let page = try await client.call("session/list", params, timeout: 4)
          guard scanID == token else { throw CancellationError() }
          for s in page.rows("sessions") {
            let native = s.str("sessionId")
            let path = s.str("cwd")
            guard !native.isEmpty, allowed(path) else { continue }
            let id = name + "/" + ChatCall.watch(native)
            let parser = ISO8601DateFormatter()
            let stampText = s.str("updatedAt")
            let plain = parser.date(from: stampText)
            parser.formatOptions.insert(.withFractionalSeconds)
            let date = (plain ?? parser.date(from:stampText))?.timeIntervalSince1970 ?? 0
            let r =
              rooms[id]
              ?? Room(
                ChatThread(
                  id: id, title: String(s.str("title").prefix(60)), preview: "", updated: Int(date),
                  provider: name))
            guard r.cwd.isEmpty || r.cwd == path else { continue }
            if !r.info.owned {
              if !s.str("title").isEmpty { r.info.title = String(s.str("title").prefix(60)) }
              r.info.updated = max(r.info.updated,Int(date))
              r.info.access = client.canRestore ? nil : "仅摘要"
            }
            if r.info.title.isEmpty { r.info.title = name }
            if name == "Antigravity ACP", let summary = rooms["Antigravity/" + native],
               summary.cwd.isEmpty || summary.cwd == path {
              if r.info.preview.isEmpty { r.info.preview = summary.info.preview }
              if r.info.title == name { r.info.title = summary.info.title }
              if client.canRestore { ids.remove(summary.info.id) }
            }
            r.nativeID = native
            stamp(r, path)
            rooms[id] = r
            ids.insert(id)
          }
          let cursor = page.str("nextCursor")
          guard !cursor.isEmpty, seen.insert(cursor).inserted else { break }
          params["cursor"] = cursor
        } while true
      } catch is AgentLoginRequired {
        guard scanID == token else { throw CancellationError() }
        completed.insert(name)
        available.removeAll { $0 == name }
        client.close()
        detected.append(name + (name == "Antigravity ACP" ? " · 请在 Mac 终端运行 agy 登录后刷新" : " · 请在 Mac 登录命令行客户端后刷新"))
      } catch {
        guard scanID == token else { throw CancellationError() }
        if !completed.contains(name) {
          client.close()
          if programs.dropFirst(index+1).contains(where: { $0.0 == name }) { continue }
        }
        detected.append(name + (available.contains(name) ? " · 无法列出历史，可尝试新建" : " · 启动失败"))
      }
    }
  }
  fileprivate func acpEvent(_ client: AgentPipe, _ event: AppServerEvent, _ p: Object) {
    let r = rooms.values.first { $0.acpPipe === client && $0.nativeID == p.str("sessionId") }
    switch event {
    case .notification("session/update", _):
      guard let r else { return }
      let u = p.obj("update")
      let kind = u.str("sessionUpdate")
      if kind == "config_option_update" { r.configure(u); r.update(); return }
      if kind == "session_info_update" {
        if !u.str("title").isEmpty { r.info.title = String(u.str("title").prefix(60)); r.update() }
        return
      }
      if kind == "tool_call" || kind == "tool_call_update" {
        let id = u.str("toolCallId")
        guard !id.isEmpty else { return }
        let key = "tool/" + id
        let title = u.str("title").isEmpty ? r.lines.last(where: { $0.id == key })?.text ?? "" : String(u.str("title").prefix(300))
        if !title.isEmpty { r.put(key,"tool",title) }
        return
      }
      guard ["user_message_chunk", "agent_message_chunk"].contains(kind),
        u.obj("content").str("type") == "text"
      else { return }
      let role = kind == "user_message_chunk" ? "user" : "assistant"
      if role == "user" && !r.turn.isEmpty { return }
      let id = r.lines.last?.role == role ? r.lines.last!.id : UUID().uuidString
      r.put(id, role, u.obj("content").str("text"), append: true)
    case .request(let method, let rpc, _):
      let id: Any
      switch rpc {
      case .int(let i): id = i
      case .string(let s): id = s
      }
      let options = p.rows("options")
      guard let r, method == "session/request_permission", !r.turn.isEmpty,
        let once = options.first(where: { $0.str("kind") == "allow_once" }),
        !once.str("optionId").isEmpty
      else {
        if method == "session/request_permission" {
          try? client.write(["id": id, "result": ["outcome": ["outcome": "cancelled"]]])
        } else {
          try? client.write(["id": id, "error": ["code": -32601, "message": "Unsupported"]])
        }
        return
      }
      let request = ChatQuestion(
        id: UUID().uuidString, title: "允许本次工具调用？",
        detail: String(p.obj("toolCall").str("title").prefix(512)))
      r.questions.append((request, id, once.str("optionId"), [:]))
      notify(r, "approval")
    default: break
    }
  }
  // Only append desktop turns after a verified overlap. In-flight phone messages
  // have local IDs until the CLI persists them. Never guess between repeated pairs.
  private func refreshDSH(_ r: Room, client: AgentPipe, folder: String) async throws {
    guard r.turn.isEmpty, !r.busy, !r.dshChecking, allowed(folder), isProject(folder) else { return }
    r.dshChecking = true
    defer { r.dshChecking = false }
    let native = r.nativeID, version = r.dshVersion, revision = r.revision
    let snapshot = await Task.detached(priority: .utility) {
      LocalRecord.dshHistory(native, cwd: folder, unchanged: version)
    }.value
    guard rooms[r.info.id] === r, r.acpPipe === client, clients["DeepSeek Harness"] === client,
          allowed(folder), isProject(folder), !Task.isCancelled else { throw CancellationError() }
    guard let (stamp, disk) = snapshot, revision == r.revision, r.turn.isEmpty, !r.busy else { return }
    r.dshVersion = stamp
    let visible = r.lines.filter { $0.role == "user" || $0.role == "assistant" }
    var start = 0
    if let last = visible.last {
      if last.id.hasPrefix("dsh-") {
        guard let i = disk.firstIndex(where: { $0.id == last.id && $0.text == last.text && $0.role == last.role }) else { return }
        start = i + 1
      } else {
        guard visible.count >= 2, last.role == "assistant", visible[visible.count-2].role == "user" else { return }
        let matches = disk.indices.filter { i in
          i > 0 && disk[i].role == "assistant" && disk[i].text == last.text &&
          disk[i-1].role == "user" && disk[i-1].text == visible[visible.count-2].text
        }
        guard matches.count == 1 else { return }
        start = matches[0] + 1
      }
    }
    let additions = disk.dropFirst(start)
    guard !additions.isEmpty else { return }
    let existing = Set(r.lines.map(\.id))
    guard !additions.contains(where: { existing.contains($0.id) }) else { return }
    r.lines.append(contentsOf: additions)
    var bytes = 0
    for i in r.lines.indices.reversed() {
      bytes += r.lines[i].text.utf8.count
      if bytes > 4 << 20 || r.lines.count - i > 200 { r.lines.removeFirst(i+1); break }
    }
    r.info.preview = String(r.lines.last?.text.prefix(100) ?? "")
    if visible.isEmpty { r.problem = nil }
    r.update()
  }
  fileprivate func other(_ q: ChatCall, provider: String, folder: String, images: [URL], deliver: CanvasDesktopSend?) async throws -> ChatPage {
    let client = clients[provider]
    let token = scanID
    if q.op == .create {
      let native: String
      var reply: Object = [:]
      if let client {
        reply = try await client.call("session/new", ["cwd": folder, "mcpServers": []])
        native = reply.str("sessionId")
      } else if provider == "Claude Code" {
        native = UUID().uuidString.lowercased()
      } else {
        throw LinkError("请在 Mac 上重新连接工具。")
      }
      guard token == scanID, !native.isEmpty else { throw LinkError("会话创建失败。") }
      let id = provider + "/" + (client == nil ? native : ChatCall.watch(native))
      guard rooms[id] == nil else { throw LinkError("工具返回了已有的会话，请刷新后打开。") }
      let r = Room(
        ChatThread(
          id: id, title: "新对话", preview: "", updated: Int(Date().timeIntervalSince1970),
          owned: true, provider: provider))
      stamp(r, folder)
      r.nativeID = native
      r.loaded = true
      r.acpPipe = client
      r.configure(reply)
      rooms[id] = r
      return page(r, q)
    }
    guard let r = rooms[q.thread] else { throw LinkError("会话已关闭。") }
    if q.op == .read {
      if !r.loaded || (!r.info.owned && !r.path.isEmpty) {
        if !r.path.isEmpty {
          let url = URL(fileURLWithPath: r.path)
          let date = try url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate
          if !r.loaded || date != r.modified {
            let native = r.nativeID
            let result = await Task.detached(priority: .utility) { () -> LocalRecord? in
              if provider == "Antigravity" {
                return LocalRecord(source:provider,id:native,cwd:"",path:url.path,title:"",preview:"",updated:0,rows:LocalRecord.gravity(url))
              }
              if provider == "Cursor" && url.pathExtension == "vscdb" { return LocalRecord.cursor(url,id:native).first }
              if ["chatSessions","emptyWindowChatSessions"].contains(url.deletingLastPathComponent().lastPathComponent), provider != "导入记录" {
                return LocalRecord.editor(url,provider,full:true)
              }
              return LocalRecord.read(url, provider, full: true)
            }.value
            guard rooms[q.thread] === r, let result, result.id == r.nativeID, (provider == "Antigravity" ? shareGravity && r.path == url.path : result.cwd == r.cwd)
            else { throw LinkError("会话文件已变化，请刷新。") }
            r.modified = date
            r.lines = result.rows
            if provider == "Antigravity" && r.lines.isEmpty {
              r.put("summary","assistant",r.info.preview.isEmpty ? r.info.title : r.info.preview)
              r.problem = "暂无可读取的正文，仅显示摘要。"
              r.update()
              return page(r,q)
            }
            if let last = r.lines.last { r.info.preview = String(last.text.prefix(100)) }
            r.problem = r.lines.isEmpty ? "此版本仅能读取会话标题，请在原窗口查看内容。" : nil
            r.update()
          }
        } else if provider == "Antigravity" {
          r.put("summary", "assistant", r.info.preview.isEmpty ? r.info.title : r.info.preview)
          r.problem = "Antigravity 仅提供本地摘要，完整会话请在电脑查看。"
        } else if r.info.access != nil {
          r.put("summary","assistant",r.info.preview.isEmpty ? r.info.title : r.info.preview)
          r.problem = "此工具未提供恢复接口，请新建对话。"
        } else if let client {
          guard !r.loading else { throw LinkError("正在恢复会话。") }
          r.loading = true
          defer { r.loading = false }
          guard allowed(folder), isProject(folder) else { throw LinkError("项目目录不可用，请在 Mac 检查授权。") }
          let prior = r.lines
          if !client.resumeOnly { r.lines = [] }
          r.acpPipe = client
          do {
            let reply = try await client.call(
              client.resumeOnly ? "session/resume" : "session/load",
              ["sessionId": r.nativeID, "cwd": folder, "mcpServers": []])
            guard rooms[q.thread] === r, clients[provider] === client else { throw CancellationError() }
            r.configure(reply)
            r.problem = client.resumeOnly && r.lines.isEmpty ? "已恢复原会话上下文，此工具不回放历史消息。" : nil
            r.update()
          } catch {
            r.lines = prior
            r.acpPipe = nil
            throw error
          }
        } else {
          throw LinkError("请重新扫描工具。")
        }
        r.loaded = true
      }
      if provider == "DeepSeek Harness", let client, client.resumeOnly, r.acpPipe === client,
         r.info.access == nil, q.before == nil, q.chatOptions == nil {
        try await refreshDSH(r, client: client, folder: folder)
      }
      if q.timeline == true { return try await questionsPage(r, q) }
      return page(r, q)
    }
    if let receipt = receipts[q.id] { return ChatPage(receipt: receipt) }
    guard r.info.access == nil, r.loaded, isProject(folder), allowed(folder), !r.busy else {
      throw LinkError("此会话暂不可写。")
    }
    r.busy = true
    defer { r.busy = false }
    switch q.op {
    case .send:
      guard r.turn.isEmpty, !q.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        q.text.utf8.count <= 12000
      else { throw LinkError("请检查消息或等待当前任务结束。") }
      let turn = q.id.uuidString
      if provider == "Claude Code" {
        if r.started, images.isEmpty,(q.fileIDs ?? []).isEmpty,(q.macIDs ?? []).isEmpty,
           q.modelID == nil,q.effort == nil,q.prompt == nil,r.questions.isEmpty,
           r.info.phase != "running",let deliver {
          try Task.checkCancellation()
          do {
            let previous=Set(r.lines.map(\.id))
            if try deliver(provider,r.nativeID,q.text) {
              let url=URL(fileURLWithPath:r.path)
              var confirmed=false
              for delay in [100,300,650] {
                try await Task.sleep(for:.milliseconds(delay))
                let latest=await Task.detached(priority:.utility){LocalRecord.read(url,provider,full:true)}.value
                guard rooms[q.thread] === r else{throw CancellationError()}
                if let latest,latest.id==r.nativeID,latest.cwd==r.cwd,
                   latest.rows.contains(where:{!previous.contains($0.id) && $0.role=="user" && $0.text==q.text}){
                  r.lines=latest.rows;r.update();confirmed=true;break
                }
              }
              guard confirmed else{throw LinkError("暂未收到 Claude 原会话回执，请先核对。")}
              break
            }
          } catch {
            receipts[q.id]="unknown";order.append(q.id)
            throw error
          }
        }
        if r.started {
          let base=ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map{URL(fileURLWithPath:$0)}
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
          let rID=r.nativeID
          let busy=await Task.detached { Self.claudeActive(turnID:rID,base:base) }.value
          guard rooms[q.thread] === r,!Task.isCancelled else{throw CancellationError()}
          guard !busy else{throw LinkError("Claude 正在其他窗口使用此会话，未重复启动，草稿已保留。")}
        }
        guard r.info.desktopTextOnly != true else {
          throw LinkError("仅支持向唯一匹配的 Claude 窗口发送纯文字，请检查电脑窗口后重试。")
        }
        try runClaude(r, q, turn, images)
      } else if let client, r.acpPipe === client {
        var blocks: [Object] = [["type":"text","text":q.text]]
        if !images.isEmpty {
          guard client.acceptsImages else { throw LinkError("此工具不支持图片。") }
          let attachments = try await Task.detached(priority:.userInitiated) {
            var bytes = 0
            return try images.map { file -> [String:String] in
              let ext = file.pathExtension.lowercased()
              let data = try Data(contentsOf:file,options:.mappedIfSafe)
              bytes += data.count
              guard bytes <= 12 * 1024 * 1024 else { throw LinkError("图片总大小请控制在 12 MB 以内。") }
              return ["type":"image","mimeType":"image/" + (ext == "jpg" ? "jpeg" : ext),"data":data.base64EncodedString()]
            }
          }.value
          blocks.append(contentsOf:attachments)
        }
        for (key,value) in [("model",q.modelID),("effort",q.effort)] {
          guard let value, value != (key == "model" ? r.configuredModel : r.configuredEffort) else { continue }
          guard let id = r.configIDs[key], clients[provider] === client, rooms[q.thread] === r,
                key == "model" ? r.options.contains(where:{$0.id == value}) :
                  r.options.contains(where:{$0.id == r.configuredModel && $0.efforts.contains(value)})
          else { throw LinkError("此工具的模型选项已变化，请刷新后重试。") }
          let updated = try await client.call("session/set_config_option",
            ["sessionId":r.nativeID,"configId":id,"value":value])
          r.configure(updated)
          r.update()
          guard value == (key == "model" ? r.configuredModel : r.configuredEffort) else {
            throw LinkError("未确认模型设置，消息尚未发送。")
          }
        }
        guard clients[provider] === client, rooms[q.thread] === r, r.acpPipe === client else { throw CancellationError() }
        Task { [weak self, weak r] in
          guard let r, r.turn == turn else { return }
          do {
            let result = try await client.call(
              "session/prompt",
              ["sessionId": r.nativeID, "prompt": blocks], timeout: 3600
            )
            self?.finish(r, turn, result.str("stopReason") == "cancelled" ? "任务已停止" : nil)
          } catch { self?.finish(r, turn, error.localizedDescription) }
        }
      } else {
        throw LinkError("工具已断开。")
      }
      r.info.owned = true
      r.turn = turn
      r.problem = nil
      r.info.updated = Int(Date().timeIntervalSince1970)
      if r.info.title == "新对话" { r.info.title = String(q.text.prefix(54)) }
      r.put(turn, "user", q.text)
      notify(r, "running")
    case .interrupt:
      guard !r.turn.isEmpty, r.turn == q.prompt else { throw LinkError("任务已结束。") }
      if let job = r.process, job.isRunning {
        job.terminate()
      } else if let client {
        try client.write(["method": "session/cancel", "params": ["sessionId": r.nativeID]])
      }
    case .answer:
      guard let (prompt, id, option, context) = r.questions.first, prompt.id == q.prompt else {
        throw LinkError("审批已过期。")
      }
      if provider == "Claude Code", let writer = r.writer {
        let decision: Object
        if prompt.input {
          var input = context
          input["answers"] = try AgentPrompt(card:prompt,context:context).answers(q)
          decision = ["behavior":"allow","updatedInput":input]
        } else {
          guard ["accept","decline"].contains(q.text) else { throw LinkError("无效选择。") }
          decision = q.text == "accept" ? ["behavior":"allow","updatedInput":context] : ["behavior":"deny","message":"用户拒绝本次操作"]
        }
        try Self.writeControl(writer, id: id, decision: decision)
      } else if let client {
        let choice =
          q.text == "accept"
          ? ["outcome": "selected", "optionId": option] : ["outcome": "cancelled"]
        try client.write(["id": id, "result": ["outcome": choice]])
      } else {
        throw LinkError("工具已离线。")
      }
      r.questions.removeFirst()
      r.update(r.questions.first.map { $0.0.input ? "input_required" : "approval" } ?? "running")
    default: throw LinkError("不支持的请求。")
    }
    receipts[q.id] = "accepted"
    order.append(q.id)
    while order.count > 500 { receipts[order.removeFirst()] = nil }
    var result = page(r, q)
    result.receipt = "accepted"
    return result
  }
  private func finish(_ r: Room, _ turn: String, _ error: String?) {
    guard rooms[r.info.id] === r, r.turn == turn else { return }
    try? r.writer?.close()
    r.writer = nil
    r.questions = []
    r.turn = ""
    r.process = nil
    r.problem = error
    notify(r, error == nil ? "turn_finished" : "failed")
  }
  private static func writeControl(_ writer: FileHandle, id: Any, decision: Object) throws {
    var data = try JSONSerialization.data(
      withJSONObject: [
        "type": "control_response",
        "response": ["subtype": "success", "request_id": id, "response": decision] as Object,
      ] as Object)
    data.append(10)
    try writer.write(contentsOf: data)
  }
  nonisolated static func claudeActive(turnID:String,base:URL)->Bool {
    guard let id=UUID(uuidString:turnID) else{return false}
    let directory=base.appendingPathComponent("sessions")
    let files=(try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)) ?? []
    for url in files where url.pathExtension=="json" {
      guard let data=try? Data(contentsOf:url),let row=try? JSONSerialization.jsonObject(with:data) as? [String:Any],
            let key=row["sessionId"] as? String,UUID(uuidString:key)==id,
            let pid=(row["pid"] as? NSNumber)?.int32Value ?? Int32(url.deletingPathExtension().lastPathComponent),pid>1 else{continue}
      if kill(pid,0)==0 || errno==EPERM{return true}
    }
    return false
  }

  private func runClaude(_ r: Room, _ q: ChatCall, _ turn: String, _ images: [URL]) throws {
    guard let tool = claudeExecutable(), UUID(uuidString: r.nativeID) != nil else {
      throw LinkError("请在 Mac 上安装 Claude Code。")
    }
    let job = Process()
    let input = Pipe()
    let output = Pipe()
    job.executableURL = URL(fileURLWithPath: tool)
    job.currentDirectoryURL = URL(fileURLWithPath: r.cwd)
    job.arguments = [
      "-p", "--verbose", "--output-format", "stream-json", "--input-format", "stream-json",
      "--permission-prompt-tool", "stdio", r.started ? "--resume" : "--session-id", r.nativeID,
    ]
    if let model = q.modelID { job.arguments = (job.arguments ?? []) + ["--model",model] }
    var content: Any = q.text
    if !images.isEmpty {
      var blocks = [Object]()
      var total = 0
      for url in images {
        let ext = url.pathExtension.lowercased()
        let mime = "image/" + (ext == "jpg" ? "jpeg" : ext)
        total += try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard total <= 12_000_000 else { throw LinkError("Claude 图片合计过大，请减少图片。") }
        let data = try Data(contentsOf:url)
        blocks.append(["type":"image","source":["type":"base64","media_type":mime,"data":data.base64EncodedString()]])
      }
      blocks.append(["type":"text","text":q.text])
      content = blocks
    }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = Self.dirs.joined(separator: ":") + ":" + (env["PATH"] ?? "")
    job.environment = env
    job.standardInput = input
    job.standardOutput = output
    job.standardError = FileHandle.nullDevice
    let packet =
      try JSONSerialization.data(
        withJSONObject: ["type": "user", "message": ["role": "user", "content": content]] as Object)
      + Data([10])
    try job.run()
    r.process = job
    r.writer = input.fileHandleForWriting
    let native = r.nativeID
    let reader = output.fileHandleForReading
    let writer = input.fileHandleForWriting
    DispatchQueue.global(qos: .userInitiated).async { [weak self, weak r] in
      do { try writer.write(contentsOf: packet) } catch { try? writer.close() }
      var buffer = Data()
      while true {
        let part = reader.availableData
        if part.isEmpty { break }
        buffer.append(part)
        if buffer.count > 32 * 1024 * 1024 { break }
        while let n = buffer.firstIndex(of: 10) {
          let data = buffer.prefix(upTo: n)
          buffer.removeSubrange(...n)
          guard let obj = try? JSONSerialization.jsonObject(with: data) as? Object else { continue }
          if obj.str("type") == "control_request" {
            let request = obj.obj("request")
            let requestID = obj.str("request_id")
            let tool = request.str("tool_name")
            let supported =
              request.str("subtype") == "can_use_tool" && !tool.isEmpty && !requestID.isEmpty
            let toolInput = request.obj("input")
            let payload = try? JSONSerialization.data(
              withJSONObject: request.obj("input"), options: [.prettyPrinted, .sortedKeys])
            let detail = payload.map { String(decoding: $0, as: UTF8.self) } ?? ""
            DispatchQueue.main.async { [weak self, weak r] in
              guard let self, let r, r.turn == turn else { return }
              if supported, tool == "AskUserQuestion", let form = AgentPrompt.parse(tool,toolInput) {
                r.questions.append((form.card,requestID,"",form.context))
                self.notify(r,"input_required")
                return
              }
              guard supported, tool != "AskUserQuestion", !detail.isEmpty, detail.utf8.count <= 8192 else {
                try? Self.writeControl(
                  writer, id: requestID, decision: ["behavior": "deny", "message": "请在 Mac 上确认该请求"])
                return
              }
              let prompt = ChatQuestion(
                id: UUID().uuidString, title: "允许一次 " + String(tool.prefix(90)) + "？",
                detail: detail)
              r.questions.append((prompt, requestID, "",toolInput))
              self.notify(r, "approval")
            }
            continue
          }
          guard obj.str("session_id") == native else { continue }
          let type = obj.str("type")
          let text = LocalRecord.message(obj)?.1 ?? ""
          let result = obj.str("result")
          let failed = obj["is_error"] as? Bool == true || obj.str("subtype") != "success"
          let denied = !obj.rows("permission_denials").isEmpty
          DispatchQueue.main.async { [weak self, weak r] in
            guard let self, let r, r.turn == turn else { return }
            r.started = true
            if type == "assistant" && !text.isEmpty { r.put(UUID().uuidString, "assistant", text) }
            if type == "result" {
              if !failed, !result.isEmpty, r.lines.last?.text != result {
                r.put(UUID().uuidString, "assistant", result)
              }
              self.finish(
                r, turn,
                failed
                  ? "Claude Code 未完成任务，请检查 Mac 登录与权限。"
                  : denied ? "部分工具需要在 Mac 授权，请回到 Claude Code 处理。" : nil)
            }
          }
        }
      }
      DispatchQueue.main.async { [weak self, weak r] in
        if let r { self?.finish(r, turn, "Claude Code 已停止或未返回结果，请检查 Mac 登录与项目授权。") }
      }
    }
  }
}
