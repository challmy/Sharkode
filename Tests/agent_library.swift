import Foundation

@main struct LibraryTests {
  @MainActor static func main() async throws {
    let root = FileManager.default.currentDirectoryPath
    precondition(ProcessInfo.processInfo.environment["CODEX_HOME"] == root + "/local")
    let client = AgentHost()
    defer { client.reset() }
    func call(_ q: ChatCall) async throws -> ChatPage {
      try await client.perform(q, folder: root, adapters: [root + "/adapter"])
    }
    let p = try await call(ChatCall(op: .list))
    guard let project = p.workspaces?.first,
      let acp = p.threads.first(where: { $0.agentName == "ACP · adapter" })
    else { throw LinkError("missing ACP: " + (p.detected ?? []).joined()) }
    do {
      _ = try await call(ChatCall(op: .create, workspace: "/tmp", provider: "Claude Code"))
      fatalError("path accepted")
    } catch {}
    let h = try await call(ChatCall(op: .read, thread: acp.id))
    precondition(h.lines.first?.text == "history")
    func turn(_ id: String, _ message: String = "hello") async throws {
      var approved = false
      var q = ChatCall(op: .send, thread: id, text: message)
      var files = [URL]()
      if id != acp.id && message == "hello" {
        let models = try await call(ChatCall(op:.read,thread:id,chatOptions:"models"))
        precondition(models.models?.contains { $0.id == "sonnet" } == true)
        q.modelID = "sonnet"
        let photo = URL(fileURLWithPath:root).appendingPathComponent("example.png")
        try Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR4nGOYoGBAU8QwasGoBaMWjFowasGoBaMWjFowasGoBaMWDBULAMqGgC70CPGnAAAAAElFTkSuQmCC")!.write(to:photo)
        files = [photo]
      }
      for _ in 0..<2 {
        let result = try await client.perform(q,folder:root,adapters:[root + "/adapter"],files:files)
        precondition(result.receipt == "accepted")
      }
      for _ in 0..<200 {
        try await Task.sleep(for: .milliseconds(100))
        let read = try await call(ChatCall(op: .read, thread: id))
        if let prompt = read.question {
          approved = true
          _ = try await call(ChatCall(op: .answer, thread: id, text: "accept", prompt: prompt.id))
        }
        if read.thread?.phase == "failed" { throw LinkError(read.note ?? "failed") }
        if read.thread?.phase == "turn_finished" {
          precondition(read.lines.last?.text == "fixture reply")
          if id == acp.id || message == "sharkode_write_fixture" { precondition(approved) }
          return
        }
      }
      throw LinkError("timeout")
    }
    try await turn(acp.id)
    print("PASS ACP history, prompt, permission, finish, deduplication")
    guard p.providers?.contains("Claude Code") == true else {
      throw LinkError("Claude CLI missing")
    }
    let page = try await call(ChatCall(op: .create, workspace: project.id, provider: "Claude Code"))
    let id = page.thread!.id
    try await turn(id)
    client.reset()
    let refreshed = try await call(ChatCall(op: .list))
    guard refreshed.threads.contains(where: { $0.id == id }) else {
      throw LinkError(
        "Claude history missing " + id + " found "
          + String(describing: refreshed.threads.map { $0.id }))
    }
    let first = try await call(ChatCall(op: .read, thread: id))
    precondition(first.lines.last?.text == "fixture reply")
    try await turn(id)
    try await turn(id, "sharkode_write_fixture")
    let output = try String(contentsOfFile: root + "/local-only.txt", encoding: .utf8)
    precondition(output == "ok")
    let desktop = AgentHost(claudeExecutable: { nil })
    defer { desktop.reset() }
    let catalog = try await desktop.perform(ChatCall(op:.list),folder:root)
    precondition(catalog.threads.first { $0.id == id }?.access != nil)
    let read = ChatCall(op:.read,thread:id)
    let blocked = try await desktop.perform(read,folder:root,claudeWindow:{_ in false},deliver:{_,_,_ in fatalError()})
    precondition(blocked.thread?.access != nil)
    let matched = try await desktop.perform(read,folder:root,claudeWindow:{ "Claude Code/" + $0 == id },deliver:{_,_,_ in fatalError()})
    precondition(matched.thread?.desktopTextOnly == true && matched.thread?.access == nil)
    do {
      _ = try await desktop.perform(ChatCall(op:.send,thread:id,text:"test"),folder:root,deliver:{_,_,_ in false})
      fatalError("delivered to stale window")
    } catch { precondition(error.localizedDescription.contains("唯一匹配")) }
    let send = ChatCall(op:.send,thread:id,text:"desktop-only")
    let delivered = try await desktop.perform(send,folder:root,deliver:{provider,native,text in
      precondition(provider + "/" + native == id)
      let projectRoot = root + "/local/claude/projects"
      let files = FileManager.default.enumerator(atPath:projectRoot)!.allObjects.compactMap { $0 as? String }
      let file = files.first { $0.hasSuffix("/" + native + ".jsonl") }!
      let handle = try FileHandle(forWritingTo:URL(fileURLWithPath:projectRoot + "/" + file))
      defer { try? handle.close() }
      try handle.seekToEnd()
      let event:[String:Any] = ["sessionId":native,"cwd":root,"message":["role":"user","content":text]]
      try handle.write(contentsOf:Data([10]) + JSONSerialization.data(withJSONObject:event) + Data([10]))
      return true
    })
    precondition(delivered.receipt == "accepted" && delivered.lines.last?.text == send.text)
    let again = try await desktop.perform(send,folder:root,deliver:{_,_,_ in fatalError("duplicate")})
    precondition(again.receipt == "accepted")
    print("PASS Claude desktop match, removal, confirmation and deduplication without CLI")
    print("PASS Claude creation, rediscovery, local history, resume and tool permission")
  }
}
