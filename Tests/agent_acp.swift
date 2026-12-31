import Foundation

@main struct CanvasAdaptersTest {
  @MainActor static func main() async throws {
    let root = FileManager.default.currentDirectoryPath
    let adapters = Array(CommandLine.arguments.dropFirst())
    let client = AgentHost()
    defer { client.reset() }
    func call(_ q:ChatCall, files:[URL] = []) async throws -> ChatPage {
      try await client.perform(q,folder:root,adapters:adapters,files:files)
    }
    let p = try await call(ChatCall(op:.list))
    guard let workspace = p.workspaces?.first, p.providers?.contains("DeepSeek Harness") == true else {
      throw LinkError("DeepSeek discovery: " + (p.detected ?? []).joined())
    }
    let real = ProcessInfo.processInfo.environment["CANVAS_LIVE_CLI"] == "1"
    if real {
      guard p.detected?.contains(where:{$0.contains("agy 登录")}) == true,
            p.providers?.contains("Antigravity ACP") == false else { throw LinkError("Antigravity login: " + (p.detected ?? []).joined()) }
    } else {
      guard let ag = p.threads.first(where:{$0.agentName=="Antigravity ACP"}) else { throw LinkError("missing agy") }
      let history = try await call(ChatCall(op:.read,thread:ag.id))
      precondition(history.lines.last?.text == "loaded" && ag.updated > 0)
      let path=URL(fileURLWithPath:root).appendingPathComponent("test.png")
      try Data([1,2,3]).write(to:path)
      _ = try await call(ChatCall(op:.send,thread:ag.id,text:"image"),files:[path])
      try await waitForReply(ag.id,"image received")
      guard let readOnly = p.threads.first(where:{$0.agentName=="OpenCode"}) else {throw LinkError("missing opencode")}
      precondition(readOnly.access != nil)
      _ = try await call(ChatCall(op:.read,thread:readOnly.id))
      do { _ = try await call(ChatCall(op:.send,thread:readOnly.id,text:"no"));fatalError("read-only") } catch {}
    }
    func waitForReply(_ id:String,_ expected:String) async throws {
      for _ in 0..<200 {
        let state = try await call(ChatCall(op:.read,thread:id))
        if state.thread?.phase == "failed" { throw LinkError(state.note ?? "failed") }
        if state.thread?.phase == "turn_finished" {
          guard state.lines.last?.text == expected else { throw LinkError("missing streamed answer") }
          return
        }
        try await Task.sleep(for:.milliseconds(75))
      }
      throw LinkError("prompt timeout")
    }
    let creation = ChatCall(op:.create,workspace:workspace.id,provider:"DeepSeek Harness")
    let page = try await call(creation)
    let replay = try await call(creation)
    precondition(replay.thread?.id == page.thread?.id)
    if !real {
      let independent = ChatCall(op:.create,provider:"Antigravity 桌面")
      do { _ = try await call(independent); fatalError("manual scope") } catch {}
    }
    let id = page.thread!.id
    let choices = try await call(ChatCall(op:.read,thread:id,chatOptions:"models"))
    guard let choice = choices.models?.first, choice.efforts.contains("low"), choices.configuredModel == choice.id else {throw LinkError("model options")}
    var q=ChatCall(op:.send,thread:id,text:"fixture")
    q.effort="low"
    if !real { q.modelID = choices.models?.last?.id }
    _ = try await call(q)
    _ = try await call(q)
    if !real {
      let start = try await call(ChatCall(op:.read,thread:id))
      guard let cursor=start.eventCursor else {throw LinkError("missing live cursor")}
      var read=ChatCall(op:.read,thread:id)
      read.revision=start.revision
      read.eventCursor=cursor
      let next=try await call(read)
      guard next.revision != start.revision, next.lines.last?.text.hasPrefix("fixture ") == true else {throw LinkError("did not wake on chunk")}
    }
    try await waitForReply(id,"fixture reply")
    let config = try await call(ChatCall(op:.read,thread:id,chatOptions:"models"))
    precondition(config.configuredEffort=="low")
    client.reset()
    try await Task.sleep(for:.milliseconds(350))
    let fresh = try await call(ChatCall(op:.list))
    guard fresh.threads.contains(where:{$0.id==id}) else {throw LinkError("no restored session")}
    let resumed = try await call(ChatCall(op:.read,thread:id))
    if real && FileManager.default.isExecutableFile(atPath:"/opt/homebrew/bin/zstd") {
      if resumed.lines.map(\.text) != ["fixture","fixture reply"] {throw LinkError("fixture replay mismatch "+String(describing:resumed.lines.map{$0.text})+" "+(resumed.note ?? ""))}
    } else if resumed.lines.isEmpty { precondition(resumed.note?.contains("回放") == true) }
    _ = try await call(ChatCall(op:.send,thread:id,text:"second"))
    try await waitForReply(id,"fixture reply")
    if !real {
      let native = "00000000-0000-4000-8000-000000000123"
      let directory = URL(fileURLWithPath:ProcessInfo.processInfo.environment["DSH_HOME"]!)
        .appendingPathComponent("sessions/project/").appendingPathComponent(native)
      try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
      let log = directory.appendingPathComponent("session.v4.jsonl")
      func write(_ texts:[String], _ cwd:String) throws {
        var rows:[[String:Any]] = [["type":"session","id":native,"version":4,"cwd":cwd]]
        for (i,text) in texts.enumerated() {
          let user = i % 2 == 0
          let role = user ? "user":"assistant"
          let message:[String:Any] = ["role":role,"source":["kind":user ? "user":"model"],"content":[["type":"text","text":text]]]
          let payload:[String:Any] = user ? message : ["message":message]
          rows.append(["seq":i,"type":role+"/message","surfaceOp":"append","data":payload])
        }
        let data = try rows.map{String(decoding:try JSONSerialization.data(withJSONObject:$0),as:UTF8.self)}.joined(separator:"\n")
        try Data(data.utf8).write(to:log,options:.atomic)
      }
      let texts = ["second","fixture reply","电脑新增","新回复"]
      try write(texts,root+"/other")
      let rejected = try await call(ChatCall(op:.read,thread:id))
      precondition(rejected.lines.count == 2)
      try write(["second","fixture reply"]+texts,root)
      let ambiguous = try await call(ChatCall(op:.read,thread:id))
      precondition(ambiguous.lines.count == 2)
      try write(texts,root)
      let synced = try await call(ChatCall(op:.read,thread:id))
      precondition(synced.lines.map(\.text) == texts)
      try write(texts+["第三轮","第三轮回复"],root)
      if FileManager.default.isExecutableFile(atPath:"/opt/homebrew/bin/zstd") {
        let process=Process()
        process.executableURL=URL(fileURLWithPath:"/opt/homebrew/bin/zstd")
        process.arguments=["-q","-f",log.path,"-o",log.path+".zstd"]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus==0)
        try FileManager.default.removeItem(at:log)
      }
      let next = try await call(ChatCall(op:.read,thread:id))
      precondition(next.lines.count == 6 && next.lines.last?.text == "第三轮回复")
      let matches = try await call(ChatCall(op:.read,thread:id,timeline:true,searchText:"回复"))
      precondition(matches.cursor == "matches" && matches.lines.map(\.text) == ["第三轮回复","新回复"])
      let older = try await call(ChatCall(op:.read,thread:id,before:matches.lines.first!.id,timeline:true,searchText:"回复"))
      precondition(older.lines.map(\.text) == ["新回复"])
      let same = try await call(ChatCall(op:.read,thread:id,revision:next.revision))
      precondition(same.lines.isEmpty && same.revision == next.revision)
    }
    print("PASS discovery, model options, prompt, deduplication, restart and resume", real ? "official CLIs" : "fixtures")
  }
}
