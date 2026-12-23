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
