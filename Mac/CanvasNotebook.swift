import Foundation

// One file per pairing. Both the Mac editor and remote requests use this actor.
actor CanvasNotebook {
    static let shared = CanvasNotebook()
    static let changed = Notification.Name("canvas.notebook.changed")
    private let root: URL

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Sharkode/CanvasNotes")) {
        self.root = root
    }

    enum Problem: LocalizedError {
        case conflict, invalid, full
        var errorDescription: String? {
            switch self {
            case .conflict: return "另一端已修改这条笔记。请重新读取，或将草稿另存为新笔记。"
            case .invalid: return "请填写正文，每条笔记最多 8000 字节。"
            case .full: return "笔记本已达同步上限，请缩短正文。"
            }
        }
    }

    func access(_ device: UUID, change: CanvasNoteChange? = nil) throws -> [CanvasNote] {
        let file = root.appendingPathComponent(device.uuidString + ".json")
        var notes: [CanvasNote]
        do {
            notes = try JSONDecoder().decode([CanvasNote].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            notes = []
        }
        guard let change else { return notes }
        guard !change.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              change.text.utf8.count <= 8000 else { throw Problem.invalid }
        let old = notes.first { $0.id == change.id }
        // Retrying a write with a lost acknowledgement must not duplicate it.
        if old?.text == change.text && old?.archived == change.archived { return notes }
        guard old?.revision == change.revision else { throw Problem.conflict }
        notes.removeAll { $0.id == change.id }
        notes.insert(CanvasNote(id: change.id, revision: UUID(), text: change.text,
                                modified: Date().timeIntervalSince1970, archived: change.archived), at: 0)
        let data = try JSONEncoder().encode(notes)
        guard data.count <= 96 * 1024 else { throw Problem.full }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        NotificationCenter.default.post(name: Self.changed, object: device)
        return notes
    }
}

extension CanvasNotebook {
    private func journal(_ device: UUID, _ note: UUID) -> URL {
        root.appendingPathComponent(device.uuidString + "-" + note.uuidString + ".jobs")
    }

    func jobs(_ device: UUID, _ note: UUID) throws -> [NoteJob] {
        do {
            return try JSONDecoder().decode([NoteJob].self, from: Data(contentsOf: journal(device, note)))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    // Atomic reservation precedes *both* side effects, including creating a
    // conversation. An interrupted reservation is never replayed on restart.
    func reserve(_ device: UUID, _ request: NoteDispatch) throws -> (NoteJob, Bool) {
        var entries = try jobs(device, request.note)
        if let prior = entries.first(where: { $0.id == request.id }) {
            guard prior.request == request else { throw Problem.conflict }
            return (prior, false)
        }
        let notes = try access(device)
        guard let note = notes.first(where: { $0.id == request.note }),
              note.revision == request.revision, !note.archived else { throw Problem.conflict }
        guard !request.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.body.utf8.count <= 8000, note.text.range(of: request.body, options: .literal) != nil,
              !request.provider.isEmpty, request.provider.utf8.count <= 256,
              (request.workspace?.utf8.count ?? 0) <= 128, (request.thread?.utf8.count ?? 0) <= 1024
        else { throw Problem.invalid }
        let entry = NoteJob(request: request, created: Date().timeIntervalSince1970,
                            createID: UUID(), sendID: UUID(), state: "preparing")
        entries.insert(entry, at: 0)
        try writeJobs(device, request.note, entries)
        return (entry, true)
    }

    private func writeJobs(_ device: UUID, _ note: UUID, _ entries: [NoteJob]) throws {
        let data = try JSONEncoder().encode(entries)
        guard data.count < 4 * 1024 * 1024 else { throw Problem.full }
        try data.write(to: journal(device, note), options: .atomic)
    }

    func record(_ device: UUID, _ entry: NoteJob, replacing state: String) throws {
        var entries = try jobs(device, entry.request.note)
        guard let index = entries.firstIndex(where: { $0.id == entry.id }),
              entries[index].state == state else { throw Problem.conflict }
        entries[index] = entry
        try writeJobs(device, entry.request.note, entries)
    }
}
