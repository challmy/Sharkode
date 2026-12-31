import ActivityKit
import Foundation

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
