import Foundation

@main struct ChatIntegration {
  @MainActor static func main() async throws {
    let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions=tmp.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at:sessions,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:tmp)}
    let sessionID=UUID().uuidString
    let marker=sessions.appendingPathComponent("test.json")
    try JSONSerialization.data(withJSONObject:["sessionId":sessionID,"pid":ProcessInfo.processInfo.processIdentifier]).write(to:marker)
    precondition(AgentHost.claudeActive(turnID:sessionID,base:tmp))
    precondition(!AgentHost.claudeActive(turnID:UUID().uuidString,base:tmp))
    try FileManager.default.removeItem(at:marker)
    precondition(!AgentHost.claudeActive(turnID:sessionID,base:tmp))
    let rpc = Data(
      #"{"jsonrpc":"2.0","method":"item/commandExecution/requestApproval","id":17,"params":{}}"#
        .utf8)
    let message = try JSONDecoder().decode(AppServerMessage.self, from: rpc)
    guard case .approvalRequested(_, .int(17), _) = AppServerEventParser().parse(message).first
    else { throw LinkError("approval parser") }
    let form = AgentPrompt.parse("item/tool/requestUserInput",["questions":[
      ["id":"a","question":"Where?","options":[["label":"Mac","description":"Local"]]],
      ["id":"b","question":"When?"]]])!
    let card = try JSONDecoder().decode(ChatQuestion.self,from:JSONEncoder().encode(form.card))
    precondition(card.fields?.count == 2 && card.fields?.first?.notes == ["Local"])
    var reply = ChatCall(op:.answer,prompt:card.id,answers:["a":"Mac"])
    precondition((try? form.response(reply)) == nil)
    reply.answers?["b"] = "Now"
    let result = try form.response(reply)["answers"] as? [String:[String:[String]]]
    precondition(result?["b"]?["answers"] == ["Now"])
    reply.prompt = "expired"
    precondition((try? form.response(reply)) == nil)
    precondition(AgentPrompt.parse("item/tool/requestUserInput",["questions":[["id":"p","question":"PIN","isSecret":true]]]) == nil)
    let claude = AgentPrompt.parse("AskUserQuestion",["questions":[["question":"Pick","multiSelect":true]]])!
    precondition(claude.card.fields?.first?.multiple == true)
    let grant = AgentPrompt.parse("item/permissions/requestApproval",["permissions":["network":["enabled":true]]])!
    let allow = try grant.response(ChatCall(op:.answer,text:"accept",prompt:grant.card.id))
    let deny = try grant.response(ChatCall(op:.answer,text:"decline",prompt:grant.card.id))
    precondition(allow["scope"] as? String == "turn" && (allow["permissions"] as? [String:Any])?["network"] != nil)
    precondition((deny["permissions"] as? [String:Any])?.isEmpty == true)
    let client = AgentHost()
    defer { client.reset() }
    let root = FileManager.default.currentDirectoryPath
    func call(_ request: ChatCall) async throws -> ChatPage {
      try await client.perform(request, folder: root)
    }
    let list = try await call(ChatCall(op: .list))
    if CommandLine.arguments.contains("--read-only") {
      print("Threads:", list.threads.count)
      for item in list.threads.prefix(3) {
        let p = try await call(ChatCall(op: .read, thread: item.id))
        print("Items:", p.lines.count, "more:", p.more)
      }
      return
    }
    guard ProcessInfo.processInfo.environment["CODEX_HOME"] == root + "/local", list.threads.isEmpty
    else { throw LinkError("isolated project required") }
    let chat = try await call(ChatCall(op: .create))
    let id = chat.thread!.id
    let key = ChatCall.watch(id)
    client.follow([key])
    let catalog = try await call(ChatCall(op: .read, thread:id, chatOptions:"models"))
    guard let model = catalog.models?.first(where: { $0.images && !$0.efforts.isEmpty }) else {
      throw LinkError("model/list did not supply a vision model")
    }
    precondition(catalog.configuredModel == "gpt-5.4")
    var q = ChatCall(op: .send, thread: id, text: "Reply with only hello")
    q.modelID = model.id
    q.effort = "unsupported-test-effort"
    let invalid = try? await call(q)
    precondition(invalid == nil)
    q.effort = model.efforts.first
    let photo = URL(fileURLWithPath:root).appendingPathComponent("test.png")
    let pdf = URL(fileURLWithPath:root).appendingPathComponent("test.txt")
    try Data("fixture".utf8).write(to:pdf)
    try Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAKklEQVR4nGOYoGBAU8QwasGoBaMWjFowasGoBaMWjFowasGoBaMWDBULAMqGgC70CPGnAAAAAElFTkSuQmCC")!.write(to:photo)
    let folder = URL(fileURLWithPath:root).appendingPathComponent("test-folder")
    let fm = FileManager.default
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    try fm.createSymbolicLink(at:folder.appendingPathComponent("alias"),withDestinationURL:pdf)
    try Data().write(to:folder.appendingPathComponent(".hidden"))
    for i in 0..<43 { try Data().write(to:folder.appendingPathComponent("item-\(i).txt")) }
    let roots = try await call(ChatCall(op:.read,thread:id,chatOptions:"browse"))
    let base = roots.chosenFiles!.first!
    let children = try await call(ChatCall(op:.read,thread:id,chatOptions:"browse",folderID:base.id))
    let sub = children.chosenFiles!.first { $0.name == "test-folder" }!
    let firstPage = try await call(ChatCall(op:.read,thread:id,chatOptions:"browse",folderID:sub.id))
    precondition(firstPage.chosenFiles?.count == 36 && firstPage.cursor != nil)
    let second = try await call(ChatCall(op:.read,thread:id,chatOptions:"browse",folderID:sub.id,cursor:firstPage.cursor))
    precondition(second.chosenFiles?.count == 7 && second.cursor == nil)
    let invalidFolder = try? await call(ChatCall(op:.read,thread:id,chatOptions:"browse",folderID:UUID()))
    precondition(invalidFolder == nil)
    q.macIDs = [children.chosenFiles!.first { $0.name == "test.txt" }!.id]
    let first = try await client.perform(q,folder:root,files:[photo])
    precondition(first.receipt == "accepted")
    let dup = try await call(q)
    precondition(dup.receipt == "accepted")
    var changed = q
    changed.text += "!"
    do { _ = try await call(changed); fatalError("changed payload accepted") } catch is LinkError {}
    let foreign = try await call(ChatCall(op:.receipt,thread:"other",id:q.id))
    precondition(foreign.receipt == "unknown")
    let check = try await call(ChatCall(op: .receipt, thread: id, id: q.id))
    precondition(check.receipt == "accepted")
    for _ in 0..<120 {
      try await Task.sleep(for: .milliseconds(100))
      let p = try await call(ChatCall(op: .read, thread: id))
      if p.thread?.phase == "failed" {
        print("failure:", p.note ?? "")
        throw LinkError("turn failed")
      }
      if p.thread?.phase == "turn_finished" {
        let start = p.lines.last!
        precondition(p.revision == nil && p.more && p.partialLine == true && p.eventCursor == nil)
        let history = try await call(ChatCall(op: .read, thread: id, before: start.id))
        precondition(history.lines.filter { $0.role == "user" }.count == 1)
        let timeline = try await call(ChatCall(op: .read, thread: id, timeline: true))
        precondition(timeline.cursor == "questions" && !timeline.more)
        precondition(timeline.lines.map(\.id) == history.lines.filter { $0.role == "user" }.map(\.id))
        let matches = try await call(ChatCall(op:.read,thread:id,timeline:true,searchText:"HELLO星"))
        precondition(matches.cursor == "matches" && matches.lines.contains { $0.id == start.id && $0.role == "assistant" })
        let rest = try await call(
          ChatCall(op: .read, thread: id, offsets: [start.id: ChatPosition(start.text)]))
        precondition(rest.lines.last?.offset == start.text.utf8.count)
        precondition(
          start.text + rest.lines.last!.text == "hello" + String(repeating: "星", count: 6000))
        precondition(client.next(key)?["kind"] == "running")
        precondition(client.next(key)?["kind"] == "turn_finished")
        let delta = try await call(ChatCall(op: .read, thread: id, revision: rest.revision))
        precondition(delta.lines.isEmpty)
        guard rest.thread?.owned == false else { throw LinkError("writer still held") }
        if CommandLine.arguments.contains("--shared") {
          try await Task.sleep(for:.milliseconds(300))
          try await sharedFixture(client,id,root)
          return
        }
        try id.write(toFile:"ready",atomically:true,encoding:.utf8)
        if CommandLine.arguments.contains("--ipc") {
          func waitForTurn(_ running:Bool) async throws ->ChatThread {
            for _ in 0..<100 {
              try await Task.sleep(for:.milliseconds(50))
              let page=try await call(ChatCall(op:.read,thread:id))
              if let t=page.thread,running ? t.turn != nil : t.phase=="turn_finished" {return t}
            }
            throw LinkError("IPC status timeout")
          }
          for _ in 0..<80 where !fm.fileExists(atPath:"ipc-ready") {try await Task.sleep(for:.milliseconds(40))}
          let first=try await waitForTurn(true)
          let stale=try? await call(ChatCall(op:.send,thread:id,text:"wrong turn",prompt:"expired"))
          precondition(stale==nil)
          let q=ChatCall(op:.send,thread:id,text:"phone extra",prompt:first.turn)
          let ack=try await call(q)
          let replay=try await call(q)
          precondition(ack.receipt=="accepted" && replay.receipt=="accepted")
          _=try await waitForTurn(false)
          _=try await call(ChatCall(op:.send,thread:id,text:"phone starts"))
          let second=try await waitForTurn(true)
          precondition(second.turn != first.turn)
          _=try await call(ChatCall(op:.interrupt,thread:id,prompt:second.turn))
          for _ in 0..<80 where !fm.fileExists(atPath:"ipc-done") {try await Task.sleep(for:.milliseconds(50))}
          precondition(fm.fileExists(atPath:"ipc-done"))
          let lost=ChatCall(op:.send,thread:id,text:"lost reply")
          for _ in 0..<80 {
            let page=try await call(ChatCall(op:.read,thread:id))
            if page.thread?.phase=="turn_finished" {break}
            try await Task.sleep(for:.milliseconds(60))
          }
          let missing=try? await call(lost)
          precondition(missing==nil)
          let check=try await call(lost)
          precondition(check.receipt=="unknown")
          print("PASS IPC fixture and isolated Codex owner: stale turn, steer, dedup, start, interrupt, desktop continues, lost receipt")
          return
        }
        for _ in 0..<80 where !fm.fileExists(atPath:"occupied") { try await Task.sleep(for:.milliseconds(50)) }
        guard fm.fileExists(atPath:"occupied") else { throw LinkError("desktop could not resume") }
        let idle=ChatCall(op:.send,thread:id,text:"phone while idle")
        let queued=try await call(idle)
        let replayIdle=try await call(idle)
        precondition(queued.receipt=="accepted" && queued.waitingForDesktop==true && queued.note==nil && replayIdle.receipt=="accepted")
        var sentBusy=false
        for _ in 0..<650 {
          try await Task.sleep(for:.milliseconds(60))
          let page=try await call(ChatCall(op:.read,thread:id))
          if !sentBusy && page.thread?.phase=="running" && page.thread?.owned==false {
            let busy=ChatCall(op:.send,thread:id,text:"phone while busy")
            let extra=try await call(busy)
            precondition(extra.receipt=="accepted" && extra.waitingForDesktop==true && extra.note==nil)
            sentBusy=true
          }
          if fm.fileExists(atPath:"done") && page.thread?.phase=="turn_finished" && page.waitingForDesktop != true && page.note==nil {break}
        }
        guard sentBusy && fm.fileExists(atPath:"done") else {throw LinkError("missing queued turns")}
        let later=try await call(ChatCall(op:.read,thread:id,timeline:true))
        guard later.lines.count==4 && later.lines.prefix(3).map(\.text)==["desktop followup","phone while busy","phone while idle"] else {throw LinkError("missing or duplicate turn")}
        let resumed=try await call(ChatCall(op:.send,thread:id,text:"mobile followup"))
        precondition(resumed.receipt == "accepted")
        try await Task.sleep(for:.milliseconds(150))
        let active = try await call(ChatCall(op:.read,thread:id))
        let tid = active.thread!.turn!
        let stale = try? await call(ChatCall(op:.send,thread:id,text:"wrong",prompt:"stale"))
        precondition(stale == nil)
        let add = ChatCall(op:.send,thread:id,text:"additional input",prompt:tid)
        let result = try await call(add)
        let replay = try await call(add)
        precondition(result.receipt == "accepted" && replay.receipt == "accepted")
        for _ in 0..<100 {
          try await Task.sleep(for:.milliseconds(60))
          let page = try await call(ChatCall(op:.read,thread:id))
          if page.thread?.owned == false && page.thread?.phase == "turn_finished" {break}
        }
        let final = try await call(ChatCall(op:.read,thread:id,timeline:true))
        precondition(final.lines.count == 6 && final.lines.first?.text == "additional input")
        print("PASS chat, receipts, watch, desktop writer: idle queue → busy queue → desktop continues → phone")
        return
      }
    }
    throw LinkError("timeout")
  }
}
