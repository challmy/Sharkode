import ActivityKit
import Foundation

// Widget URLs only navigate. They never contain credentials, device IDs or commands.
enum StationShortcut: String, CaseIterable {
    case canvas, windows, devices, history, membership, scanner, search
    static let deck: [Self] = [.canvas, .windows, .devices, .history]

    var url: URL { URL(string: "sharkode://" + rawValue)! }

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["sharkode", "pulselink"].contains(scheme),
              let host = url.host?.lowercased(), url.port == nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else { return nil }
        self.init(rawValue: host)
    }
}

struct StationActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let delivered: Date
        var watchedCount: Int?
        var sources: String?
        var devices: String?
        var polished: Bool?
        var eventKind: String?
        var eventID: String?
        var eventSource: String?
        var eventTask: String?
        var eventAt: Int?
    }
    var supportsUpdates: Bool? = nil
    var language: String? = nil
    let computer: String
    let window: String
}

import AppIntents

struct PolishIsland: LiveActivityIntent {
    static var title: LocalizedStringResource = "切换光泽"
    static var isDiscoverable: Bool { false }
    @Parameter(title:"Activity") var activityID: String
    init() {}
    init(_ id: String) { activityID = id }

    func perform() async throws -> some IntentResult {
        guard let item = Activity<StationActivity>.activities.first(where: { $0.id == activityID }) else {
            return .result()
        }
        let old = item.content
        var state = old.state
        state.polished = !(state.polished ?? false)
        await item.update(ActivityContent(state:state,staleDate:old.staleDate,relevanceScore:old.relevanceScore))
        return .result()
    }
}
