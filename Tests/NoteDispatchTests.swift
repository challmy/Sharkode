// swiftc Shared/{Protocol,CanvasNote}.swift Mac/{CanvasNotebook,NoteDispatcher}.swift Tests/NoteDispatchTests.swift -o build/dispatch-test
import Foundation

@main struct NoteDispatchTests {
    @MainActor static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let device = UUID(), note = UUID(), store = CanvasNotebook(root: dir)
        let service = NoteDispatcher(store: store)
        let text = "一、私事\n二、调研 A\n三、其他\n四、保留"
        let a = try await store.access(device, change: .init(id: note, revision: nil, text: text, archived: false))[0]
        func make(_ revision: UUID, _ body: String, _ thread: String? = nil, _ id: UUID = UUID()) -> NoteDispatch {
            .init(id: id, note: note, revision: revision, body: body, provider: "Codex", workspace: "ws", thread: thread)
        }
        var target = ChatThread(id: "correct", title: "同名", preview: "内容", updated: 1, workspace: "ws", project: "示例")
        var sent = [ChatCall](), created = [UUID](), phase = "approval"
        var drop = false, receipt = "unknown", permitted = true, revoke = false
        let run: NoteDispatcher.Call = { call in
            switch call.op {
            case .create:
                created.append(call.id)
                try await Task.sleep(for: .milliseconds(15))
                if revoke { permitted = false }
                return ChatPage(thread: target)
            case .read: return ChatPage(thread: target)
            case .send:
                precondition(call.thread == target.id && call.fileIDs == nil && call.macIDs == nil && call.prompt == nil)
                sent.append(call)
                if drop { throw CancellationError() }
                return ChatPage(dispatchTurn: "turn-\(sent.count)", receipt: "accepted")
            case .receipt: return ChatPage(receipt: receipt)
            default: fatalError("unexpected side effect")
            }
        }
        @MainActor func dispatch(_ request: NoteDispatch, using dispatcher: NoteDispatcher? = nil) async throws -> NoteJob {
            try await (dispatcher ?? service).submit(device: device, request: request, authorized: { permitted },
                                                       validate: { true }, call: run)
        }
        @MainActor func history(_ dispatcher: NoteDispatcher, _ offset: Int = 0) async throws -> [NoteJob] {
            try await dispatcher.history(device: device, note: note, offset: offset, authorized: { permitted },
                observe: { thread, turn in thread == "correct" && turn == "turn-1" ? phase : nil }, call: run).noteJobs!
        }
        let request = make(a.revision, "二、调研 A")
        let first = Task { @MainActor in try await dispatch(request) }
        let second = Task { @MainActor in try await dispatch(request) }
        _ = try await (first.value,second.value)
        precondition(created.count == 1 && sent.count == 1 && sent[0].text == "二、调研 A")
        let entries = try await history(service)
        precondition(entries[0].state == "approval" && entries[0].createID == created[0] && entries[0].sendID == sent[0].id)
        let b = try await store.access(device, change: .init(id: note, revision: a.revision, text: "正文 B · 任务 C", archived: false))[0]
        let reopened = NoteDispatcher(store: CanvasNotebook(root: dir))
        _ = try await dispatch(request, using: reopened)
        precondition(created.count == 1 && sent.count == 1)
        for invalid in [make(a.revision,"调研 A"),make(b.revision,"虚构"),make(b.revision,"任务 C",nil,request.id)] {
            do { _ = try await dispatch(invalid); fatalError("unexpected send") }
            catch is CanvasNotebook.Problem {}
        }
        let c = try await dispatch(make(b.revision,"任务 C","correct"))
        precondition(c.turn == "turn-2" && created.count == 1 && sent[1].text == "任务 C")
        phase = "turn_finished"
        let results = try await history(service)
        precondition(results[0].state == "accepted" && results[1].state == "turn_finished")
        precondition(results[1].request.body == request.body && results[0].request.body == "任务 C")
        let body = try await CanvasNotebook(root: dir).access(device)
        let isolated = try await store.jobs(UUID(), note)
        precondition(body == [b] && isolated.isEmpty)
        print("PASS selection, concurrent duplicate, restart, stale/conflicting input, exact turns, A/B/C, isolation")
        let follow = make(b.revision,"任务 C","correct")
        for mode in ["thread","workspace","provider","readonly","running","approval","input_required","turn"] {
            let original = target
            switch mode {
            case "thread": target = ChatThread(id:"wrong",title:"同名",preview:"",updated:1,workspace:"ws")
            case "workspace": target.workspace = "other"
            case "provider": target.provider = "Claude Code"
            case "readonly": target.access = "只读"
            case "turn": target.turn = "busy"
            default: target.phase = mode
            }
            let blocked = try await dispatch(make(b.revision,"任务 C","correct"))
            precondition(blocked.state == "unavailable" && sent.count == 2)
            target = original
        }
        revoke = true
        let denied = try await dispatch(make(b.revision,"任务 C"))
        precondition(denied.state == "unavailable" && sent.count == 2)
        do { _ = try await dispatch(follow); fatalError("revoked access") } catch is CancellationError {}
        permitted = true
        revoke = false
        drop = true
        let lost = try await dispatch(follow)
        let retry = try await dispatch(follow,using: reopened)
        precondition(lost.state == "unknown" && retry.state == "unknown" && sent.count == 3)
        receipt = "accepted"
        let after = try await history(reopened)
        let older = try await history(reopened,8)
        precondition(after.count == 8 && after[0].state == "accepted" && older.last?.state == "turn_finished" && sent.count == 3)
        let interrupted = make(b.revision,"正文 B")
        _ = try await store.reserve(device,interrupted)
        let recovered = try await history(reopened)
        precondition(recovered.first?.state == "creationUnknown")
        _ = try await dispatch(interrupted,using: reopened)
        precondition(sent.count == 3 && created.count == 2)
        print("PASS target guards, revoked permission, lost receipt, history pagination, interrupted creation")
        target = ChatThread(id:"gravity-draft/test", title:"新对话", preview:"", updated:1, provider:NoteDispatcher.desktop)
        let gravity = NoteDispatch(id:UUID(),note:note,revision:b.revision,body:"任务 C",provider:NoteDispatcher.desktop,workspace:nil,thread:nil)
        drop = false
        let independent = try await dispatch(gravity)
        precondition(independent.state == "accepted" && sent.count == 4 && sent.last?.provider == NoteDispatcher.desktop)
        let archived = try await store.access(device,change:.init(id:note,revision:b.revision,text:b.text,archived:true))[0]
        do { _ = try await dispatch(make(archived.revision,"正文 B")); fatalError("archived note sent") }
        catch CanvasNotebook.Problem.conflict {}
        print("PASS independent desktop, archived guard")
    }
}
