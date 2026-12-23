import Foundation

@MainActor final class NoteDispatcher {
    typealias Call = (ChatCall) async throws -> ChatPage
    static let desktop = "Antigravity 桌面"
    private let store: CanvasNotebook
    private var active = [UUID: Int]()

    init(store: CanvasNotebook = .shared) { self.store = store }

    static func accepts(_ room: ChatThread, _ target: NoteDispatch) -> Bool {
        room.agentName == target.provider && room.workspace == target.workspace &&
        !room.id.isEmpty && room.liveID == nil && !room.id.hasPrefix("live/") &&
        room.access == nil && room.turn == nil &&
        !["running","approval","input_required"].contains(room.phase) &&
        (target.thread == nil || target.thread == room.id)
    }

    // The host also checks authorization inside its Agent call, after awaits.
    func submit(device: UUID, request: NoteDispatch, authorized: () -> Bool,
                validate: () -> Bool, call: Call) async throws -> NoteJob {
        guard authorized() else { throw CancellationError() }
        active[request.id, default: 0] += 1
        defer {
            active[request.id, default: 1] -= 1
            if active[request.id] == 0 { active[request.id] = nil }
        }
        let (reservation, fresh) = try await store.reserve(device, request)
        guard fresh else { return reservation }
        var job = reservation
        guard authorized(), validate() else {
            job.state = "unavailable"
            try await store.record(device, job, replacing: "preparing")
            return job
        }
        let new = request.thread == nil
        let opening = ChatCall(op: new ? .create : .read, thread: request.thread ?? "",
                               id: job.createID, workspace: request.workspace, provider: request.provider)
        let page: ChatPage
        do { page = try await call(opening) }
        catch {
            job.state = new ? "creationUnknown" : "unavailable"
            try await store.record(device, job, replacing: "preparing")
            return job
        }
        guard let target = page.thread, Self.accepts(target, request), page.question == nil,
              page.waitingForDesktop != true, authorized() else {
            job.state = "unavailable"
            try await store.record(device, job, replacing: "preparing")
            return job
        }
        job.thread = target.id
        job.title = String(target.title.prefix(120))
        job.project = target.project.map { String($0.prefix(100)) }
        job.state = "sending"
        try await store.record(device, job, replacing: "preparing")
        guard authorized() else { throw CancellationError() }
        let message = ChatCall(op: .send, thread: target.id, id: job.sendID, text: request.body,
                               workspace: request.workspace, provider: request.provider)
        do {
            let sent = try await call(message)
            job.state = Self.state(sent.receipt)
            job.turn = sent.dispatchTurn
        } catch {
            // The original send may have reached the Agent. Only query the receipt.
            let receipt = authorized() ? try? await call(ChatCall(op: .receipt, id: job.sendID)) : nil
            job.state = Self.state(receipt?.receipt)
        }
        try await store.record(device, job, replacing: "sending")
        return job
    }

    private static func state(_ receipt: String?) -> String {
        switch receipt {
        case "accepted": return "accepted"
        case "rejected": return "rejected"
        default: return "unknown"
        }
    }

    func history(device: UUID, note: UUID, offset: Int, authorized: () -> Bool,
                 observe: (String, String) async -> String?, call: Call) async throws -> ChatPage {
        let entries = try await store.jobs(device, note)
        var jobs = [NoteJob]()
        for var job in entries.dropFirst(offset).prefix(8) {
            guard authorized() else { throw CancellationError() }
            let old = job.state
            if active[job.id] == nil {
                if job.state == "preparing" { job.state = "creationUnknown" }
                if ["sending","unknown"].contains(job.state) {
                    let receipt = try? await call(ChatCall(op: .receipt, id: job.sendID))
                    job.state = Self.state(receipt?.receipt)
                }
                if ["accepted","running","approval","input_required"].contains(job.state),
                   let thread = job.thread, let turn = job.turn {
                    // Never project an unrelated turn's status onto an old note.
                    job.state = await observe(thread, turn) ?? "accepted"
                }
                if old != job.state {
                    do { try await store.record(device, job, replacing: old) }
                    catch CanvasNotebook.Problem.conflict {
                        // A parallel refresh may already have confirmed a later state.
                        if let latest = try await store.jobs(device, note).first(where: { $0.id == job.id }) {
                            job = latest
                        }
                    }
                }
            }
            jobs.append(job)
        }
        return ChatPage(noteJobs: jobs, more: entries.count > offset + jobs.count)
    }
}
