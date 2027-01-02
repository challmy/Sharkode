import SwiftUI
import WidgetKit

struct Entry: TimelineEntry {
    let date: Date
    let counts: GlanceState?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: .now, counts: GlanceState(updated: .now, running: 2, waiting: 1))
    }
    private var current: Entry {
        let state = GlanceState.current
        return Entry(date: .now, counts: (state?.expires ?? .distantPast) > .now ? state : nil)
    }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : current)
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let first = current
        var entries = [first]
        if let state = first.counts { entries.append(Entry(date: state.expires, counts: nil)) }
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct Glance: View {
    @Environment(\.widgetFamily) private var family
    let entry: Entry
    var body: some View {
        let state = entry.counts
        let urgent = (state?.waiting ?? 0) > 0
        let symbol = urgent ? "hand.raised.fill" : "terminal.fill"
        Group {
            if family == .accessoryCircular {
                VStack(spacing: 0) {
                    Image(systemName: symbol).widgetAccentable()
                    if let state { Text("\(urgent ? state.waiting : state.running)").font(.headline) }
                }
            } else {
                VStack(alignment: .leading) {
                    Label("Sharkode", systemImage: symbol).font(.headline).widgetAccentable()
                    if let state {
                        Text("\(state.waiting) 待处理 · \(state.running) 进行中")
                        Text(state.updated, style: .time).foregroundStyle(.secondary)
                    } else { Text("轻点查看任务") }
                }
            }
        }.privacySensitive().containerBackground(.clear, for: .widget)
    }
}

@main struct GlanceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Sharkode.tasks", provider: Provider()) { Glance(entry: $0) }
            .configurationDisplayName("Sharkode").description("上次查看的近期会话中，待处理和进行中的任务数。")
            .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}
