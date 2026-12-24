// swiftc Shared/Protocol.swift Mac/SelectionDispatch.swift Tests/SelectionDispatchTests.swift -o /tmp/selection-tests
import Foundation

@main @MainActor struct SelectionDispatchTests {
  @MainActor final class Access {
    var granted = true
  }

  static func main() async {
    let dispatcher = SelectionDispatch()
    let access = Access()
    let allowed: SelectionDispatch.Access = { access.granted }
    let selected = "  第二项\n只发这段 🦈 "
    let room = ChatThread(id: "chosen", title: "会话", preview: "", updated: 0, workspace: "project")
    var q = ChatCall(op: .dispatch, text: selected, workspace: "project", provider: "Codex")
    var calls = [ChatCall]()
    func run(_ q: ChatCall, target: ChatThread, revoke: Bool = false,
             drop: Bool = false) async -> String? {
      let response = await dispatcher.submit(q, allowed: allowed, validTarget: { true }) { call in
        calls.append(call)
        precondition(call.id == q.id && call.workspace == "project" && call.provider == "Codex")
        precondition(call.fileIDs == nil && call.macIDs == nil && call.prompt == nil)
        if call.op == .send {
          precondition(call.thread == target.id && call.text == selected)
          if drop { throw CancellationError() }
          return ChatPage(receipt: "accepted")
        }
        precondition(call.text.isEmpty && call.thread == q.thread)
        let pending = await dispatcher.submit(q, allowed: allowed, validTarget: { true }) { _ in
          fatalError("reentrant request created another conversation")
        }
        precondition(pending.receipt == "pending")
        if revoke { access.granted = false }
        return ChatPage(thread: target)
      }
      return response.receipt
    }

    // Lost reply after acceptance. The same ID also protects a new conversation.
    _ = await run(q, target: room)
    precondition(dispatcher.receipt(q.id) == "accepted")
    let cached = await run(q, target: room)
    precondition(cached == "accepted" && calls.map(\.op) == [.create, .send])
    calls.removeAll()
    q.thread = room.id
    q.id = UUID()
    let lost = await run(q, target: room, drop: true)
    let retry = await run(q, target: room)
    precondition(lost == "unknown" && retry == lost && calls.map(\.op) == [.read, .send])
    calls.removeAll()
    for field in ["project", "provider", "running", "approval", "turn", "readOnly", "other"] {
      var target = room
      switch field {
      case "project": target.workspace = "different"
      case "provider": target.provider = "different"
      case "turn": target.turn = "active"
      case "readOnly": target.access = "read only"
      case "other": target = ChatThread(id: "another", title: room.title, preview: "", updated: 0, workspace: "project")
      default: target.phase = field
      }
      q.id = UUID()
      let result = await run(q, target: target)
      precondition(result == "rejected" && calls.map(\.op) == [.read])
      calls.removeAll()
    }
    q.id = UUID()
    let busy = await dispatcher.submit(q, allowed: allowed, validTarget: { true }) { call in
      if call.op == .read { return ChatPage(thread: room) }
      throw SelectionDispatch.Busy()
    }
    precondition(busy.receipt == "rejected")
    q.id = UUID()
    q.fileIDs = [UUID()]
    _ = await run(q, target: room)
    precondition(calls.isEmpty)
    q.fileIDs = nil
    q.id = UUID()
    _ = await run(q, target: room, revoke: true)
    q.id = UUID()
    q.thread = ""
    _ = await run(q, target: room)
    precondition(calls.map(\.op) == [.read])
    access.granted = true
    q.id = UUID()
    var wrote = false
    _ = await dispatcher.submit(q, allowed: allowed, validTarget: { true }) { call in
      if call.op == .create { return ChatPage(thread: room) }
      await Task.yield()
      access.granted = false
      try SelectionDispatch.checkAccess()
      wrote = true
      return ChatPage(receipt: "accepted")
    }
    precondition(!wrote && SelectionDispatch.access == nil)
    print("PASS selection only, exact destination, busy/read-only, lost ACK, concurrent replay, revocation")
  }
}
