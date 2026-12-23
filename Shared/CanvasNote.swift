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
