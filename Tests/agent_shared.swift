// Appended to AgentHost.swift in an isolated test binary for private transport access.
@MainActor func sharedFixture(_ host:AgentHost,_ id:String,_ root:String) async throws {
  let desktop=AgentPipe()
  try await desktop.connectShared()
  defer {desktop.close()}
  try await desktop.call("initialize",["clientInfo":["name":"desktopFixture","version":"1"]])
  try desktop.write(["method":"initialized"])
  try await desktop.call("thread/resume",["threadId":id])
  func send(_ text:String) async throws ->String {
    try await desktop.call("turn/start",["threadId":id,"input":[["type":"text","text":text]]]).obj("turn").str("id")
  }
  func phone(_ q:ChatCall) async throws ->ChatPage {try await host.perform(q,folder:root,files:[])}
  func waitFor(_ running:Bool) async throws ->ChatThread {
    for _ in 0..<100 {
      try await Task.sleep(for:.milliseconds(60))
      if let t=try await phone(ChatCall(op:.read,thread:id)).thread,
        running ? t.turn != nil : (!t.owned && t.phase != "running") {return t}
    }
    throw LinkError("shared status timeout")
  }
  let tid=try await send("desktop first")
  let active=try await waitFor(true)
  precondition(active.turn==tid)
  let add=ChatCall(op:.send,thread:id,text:"phone extra",prompt:tid)
  let result=try await phone(add)
  precondition(result.receipt=="accepted")
  _=try await waitFor(false)
  let idle=try await phone(ChatCall(op:.send,thread:id,text:"phone idle"))
  precondition(idle.receipt=="accepted")
  _=try await waitFor(false)
  let transcript=try await desktop.call("thread/read",["threadId":id,"includeTurns":true]).obj("thread")
  let texts=transcript.rows("turns").flatMap{$0.rows("items")}.filter{$0.str("type")=="userMessage"}.flatMap{$0.rows("content")}.map{$0.str("text")}
  guard texts.suffix(3).elementsEqual(["desktop first","phone extra","phone idle"]) else {throw LinkError("desktop missing messages")}
  let second=try await send("desktop again")
  let next=try await waitFor(true)
  precondition(next.turn==second)
  _=try await phone(ChatCall(op:.interrupt,thread:id,prompt:second))
  _=try await waitFor(false)
  print("PASS shared server: desktop → steer → idle phone send → desktop → interrupt")
}
