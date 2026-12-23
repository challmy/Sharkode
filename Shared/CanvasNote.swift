import Foundation

struct CanvasNote: Codable, Identifiable, Equatable {
    let id: UUID
    let revision: UUID
    let text: String
    let modified: TimeInterval
    let archived: Bool
}

struct CanvasNoteChange: Codable {
    let id: UUID
    let revision: UUID?
    let text: String
    let archived: Bool
}

// A request refers to one saved revision. It cannot carry chat drafts, tool
// approvals, attachments or an instruction to steer an existing turn.
struct NoteDispatch: Codable, Equatable {
    let id: UUID
    let note: UUID
    let revision: UUID
    let body: String
    let provider: String
    let workspace: String?
    let thread: String?
}

struct NoteJob: Codable, Identifiable {
    let request: NoteDispatch
    var id: UUID { request.id }
    let created: TimeInterval
    let createID: UUID
    let sendID: UUID
    var thread: String?
    var title: String?
    var project: String?
    var turn: String?
    var state: String
}
