import Foundation

// No persistent identifiers, account tokens or pairing material cross this boundary.
enum WristCommand: Codable {
    case home
    case room(UUID)
    case submit(UUID, WristAction)
    case follow(UUID, enabled: Bool)
    case picture(UUID)
    case voice(UUID, pilot: Bool)
}

enum WristAction: Codable, Equatable {
    case text(String), allow, reject
}

struct WristRow: Codable, Identifiable {
    let id: UUID
    let title, source, phase: String
    var followed: Bool

    var urgent: Bool { phase == "approval" || phase == "input_required" }
    var rank: Int { urgent ? 0 : phase == "running" ? 1 : followed ? 2 : 3 }
    var status: String {
        switch phase {
        case "approval": return "等待审批"
        case "input_required": return "需要补充"
        case "running": return "进行中"
        case "failed": return "执行失败"
        case "finished", "completed": return "已完成"
        default: return "最近会话"
        }
    }
}

struct WristHome: Codable {
    let id: UUID
    let computer: String
    var rows: [WristRow]
    var following: [String]
    let note: String?
    let preview: String?
    let voice: Bool
}

struct WristLine: Codable {
    let user: Bool
    let text: String
}

struct WristRoom: Codable {
    enum Mode: Codable, Equatable {
        case message, answer, approval(turnOnly: Bool), blocked(String)
        func permits(_ action: WristAction) -> Bool {
            switch (self, action) {
            case (.approval, .allow), (.approval, .reject): return true
            case (.message, .text(let value)), (.answer, .text(let value)):
                return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 4000
            default: return false
            }
        }
    }
    let ticket: UUID
    let mode: Mode
    let lines: [WristLine]
    let question: String?
    let following: Bool?
    struct Choice: Codable {
        let title: String
        let note: String
    }
    var choices: [Choice] = []
}

enum WristReply: Codable {
    case home(WristHome), room(WristRoom), picture(Data), notice(String), failure(String)
    case followed(Bool, [String])
    static let maxSize = 48_000
    func encoded() -> Data {
        let encoder = PropertyListEncoder()
        if let data = try? encoder.encode(self), data.count <= Self.maxSize { return data }
        return (try? encoder.encode(WristReply.failure("内容过长，请在 iPhone 查看。"))) ?? Data()
    }
}
