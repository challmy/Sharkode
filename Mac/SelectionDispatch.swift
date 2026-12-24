import Foundation

/// A confirmed selection is a one-shot operation. Keep only IDs and outcomes,
/// never the selection, source conversation, attachments or a second chat log.
@MainActor final class SelectionDispatch {
  struct Busy: Error {}
  typealias Access = @MainActor @Sendable () -> Bool
  @TaskLocal static var access: Access?
  private var active = Set<UUID>()
  private var outcomes = [UUID: String]()
  private var order = [UUID]()

  static func checkAccess() throws {
    if let access, !access() { throw CancellationError() }
  }

  static func accepts(_ room: ChatThread, _ q: ChatCall) -> Bool {
    !room.id.isEmpty && (q.thread.isEmpty || q.thread == room.id) &&
    room.liveID == nil && !room.id.hasPrefix("live/") && room.access == nil &&
    room.agentName == q.provider && room.workspace == q.workspace &&
    room.turn == nil && !["running", "approval", "input_required"].contains(room.phase)
  }

  func receipt(_ id: UUID) -> String? { active.contains(id) ? "pending" : outcomes[id] }

  func submit(_ q: ChatCall, allowed: @escaping Access, validTarget: () -> Bool,
              perform: (ChatCall) async throws -> ChatPage) async -> ChatPage {
    guard allowed() else { return ChatPage(receipt: "rejected") }
    if let result = receipt(q.id) { return ChatPage(receipt: result) }
    active.insert(q.id)
    var result = "rejected"
    defer {
      active.remove(q.id)
      outcomes[q.id] = result
      order.append(q.id)
      if order.count > 500 { outcomes[order.removeFirst()] = nil }
    }
    guard q.op == .dispatch, let provider = q.provider, !provider.isEmpty,
          let workspace = q.workspace, !workspace.isEmpty, q.prompt == nil,
          q.fileIDs == nil, q.macIDs == nil, q.text.utf8.count <= 12000,
          !q.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          validTarget() else { return ChatPage(receipt: result) }

    return await Self.$access.withValue(allowed) {
      // Rebuild both calls from an allowlist. In particular, never forward
      // source thread options, files or an active turn to steer.
      let open = ChatCall(op: q.thread.isEmpty ? .create : .read, thread: q.thread,
                          id: q.id, workspace: workspace, provider: provider)
      do {
        try Self.checkAccess()
        let page = try await perform(open)
        guard allowed(), let room = page.thread, Self.accepts(room, q),
              page.question == nil, page.waitingForDesktop != true else {
          return ChatPage(receipt: result)
        }
        let send = ChatCall(op: .send, thread: room.id, id: q.id, text: q.text,
                            workspace: workspace, provider: provider)
        result = "unknown"
        result = try await perform(send).receipt ?? "unknown"
      } catch is Busy {
        result = "rejected"
      } catch {
        // Once a create or send may have reached the writer, never replay it.
        if q.thread.isEmpty { result = "unknown" }
      }
      return ChatPage(receipt: result)
    }
  }
}
