// swiftc Shared/CanvasNote.swift Mac/CanvasNotebook.swift Tests/CanvasNotebookTests.swift -o build/notebook-test
import Foundation

@main struct CanvasNotebookTests {
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let device = UUID(), id = UUID(), store = CanvasNotebook(root: dir)
        func write(_ text: String, _ revision: UUID? = nil, _ archived: Bool = false) async throws -> CanvasNote {
            try await store.access(device, change: .init(id: id, revision: revision, text: text, archived: archived))[0]
        }
        let a = try await write("任务 A")
        let retry = try await write("任务 A")
        precondition(a == retry)
        let b = try await write("正文 B\n第二行", a.revision)
        do {
            _ = try await write("旧稿", a.revision)
            fatalError("stale write accepted")
        } catch CanvasNotebook.Problem.conflict {}
        let other = try await store.access(UUID())
        precondition(other.isEmpty)
        let reopened = try await CanvasNotebook(root: dir).access(device)
        precondition(reopened == [b] && a.text == "任务 A")
        let archived = try await write(b.text, b.revision, true)
        let restored = try await write(b.text, archived.revision)
        precondition(!restored.archived && restored.text == b.text)
        for text in [" ", String(repeating: "字", count: 2667)] {
            do { _ = try await write(text, restored.revision); fatalError("invalid write") }
            catch CanvasNotebook.Problem.invalid {}
        }
        let file = dir.appendingPathComponent(device.uuidString + ".json")
        let broken = Data("invalid".utf8)
        try broken.write(to: file)
        do { _ = try await write("new"); fatalError("corrupt file overwritten") } catch is DecodingError {}
        let check = try Data(contentsOf: file)
        precondition(check == broken)
        print("PASS create, retry, edit, conflict, reopen, isolation, archive, restore, UTF-8, corruption")
    }
}
