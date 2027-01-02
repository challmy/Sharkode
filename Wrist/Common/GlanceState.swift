import Foundation

// Share only aggregate counts with the complication, never titles or screen content.
struct GlanceState: Codable {
    let updated: Date
    let running: Int
    let waiting: Int
    static let validity: TimeInterval = 900
    var expires: Date { updated.addingTimeInterval(Self.validity) }
    static var current: Self? {
        get {
            guard let data = storage?.data(forKey: "counts") else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
        set {
            if let value = newValue { storage?.set(try? JSONEncoder().encode(value), forKey: "counts") }
            else { storage?.removeObject(forKey: "counts") }
        }
    }
    private static let storage = UserDefaults(suiteName: "group.org.example.community.mobile.wrist")
}
