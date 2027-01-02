import AppIntents
import SwiftUI
import WidgetKit

enum CardFinish: String, CaseIterable {
    case diamond, chrome, pearl, sunset

    var kind: String { "Sharkode.Finish." + rawValue }
    var name: LocalizedStringKey {
        switch self {
        case .diamond: "冰钻 · 永久 Pro"
        case .chrome: "流银 · Pro"
        case .pearl: "深海 · 远程控制"
        case .sunset: "余晖 · Canvas"
        }
    }
    var destination: StationShortcut {
        switch self {
        case .diamond, .chrome: .membership
        case .pearl: .devices
        case .sunset: .canvas
        }
    }
    var detail: LocalizedStringKey {
        switch self {
        case .diamond, .chrome: "点卡片查看会员权益，快捷键可打开常用功能。卡面仅作装饰。"
        case .pearl: "打开电脑列表、选择窗口或扫码配对。"
        case .sunset: "打开 Canvas、搜索会话或查看指令记录。"
        }
    }
}

// Only the extension reads this preference. It has no access to the account or its entitlements.
struct ChangeCardLight: AppIntent {
    static var title: LocalizedStringResource = "切换光泽"
    static var isDiscoverable: Bool { false }
    @Parameter(title: "卡面") var finish: String
    init() {}
    init(_ style: CardFinish) { finish = style.rawValue }

    func perform() async throws -> some IntentResult {
        guard let style = CardFinish(rawValue: finish) else { return .result() }
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: style.kind), forKey: style.kind)
        // WidgetKit reloads the timeline after a button interaction.
        return .result()
    }
}

struct CardEntry: TimelineEntry {
    let date: Date
    let lit: Bool
}

struct CardProvider: TimelineProvider {
    let style: CardFinish
    func placeholder(in context: Context) -> CardEntry { CardEntry(date: .now, lit: false) }
    func getSnapshot(in context: Context, completion: @escaping (CardEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<CardEntry>) -> Void) {
        let now = Date()
        let interval = 600.0
        let current = Int(now.timeIntervalSinceReferenceDate / interval)
        let inverted = UserDefaults.standard.bool(forKey: style.kind)
        let entries = (0...72).map { step in
            let date = step == 0 ? now : Date(timeIntervalSinceReferenceDate: Double(current + step) * interval)
            return CardEntry(date: date, lit: (current + step).isMultiple(of: 2) == inverted)
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct CardArtwork: View {
    let style: CardFinish
    let lit: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width, h = geometry.size.height
            ZStack {
                switch style {
                case .diamond, .chrome:
                    let asset = style == .diamond ? "CardIce" : "CardMercury"
                    let width = max(w, h * 1200 / 576)
                    ZStack {
                        Image(asset).resizable()
                        Image(asset + "Lit").resizable().opacity(lit ? 1 : 0)
                    }.frame(width: width, height: width * 576 / 1200)
                        .position(x: style == .diamond ? w - width/2 : w/2, y: h/2)
                    LinearGradient(colors: [.clear, .black.opacity(0.67)], startPoint: UnitPoint(x:0.5,y:0.47), endPoint:.bottom)
                case .pearl, .sunset:
                    TidalField(warm:style == .sunset, lit:lit)
                }
                LinearGradient(colors: [.clear, .white.opacity(0.16), .clear], startPoint:.leading, endPoint:.trailing)
                    .frame(width: w * 0.44, height: h * 2)
                    .rotationEffect(.degrees(24))
                    .position(x: lit ? w * 1.18 : -w * 0.18, y:h/2)
            }.frame(width:w, height:h).clipped()
        }.animation(reduced ? nil : .easeInOut(duration: 1.85), value: lit)
            .accessibilityHidden(true)
    }
}

private struct TidalField: View {
    let warm: Bool
    let lit: Bool
    var body: some View {
        let tint = warm ? Color(red:1,green:0.47,blue:0.23) : Color(red:0.23,green:0.86,blue:1)
        let dark = warm ? Color(red:0.11,green:0.06,blue:0.09) : Color(red:0.02,green:0.08,blue:0.14)
        GeometryReader { proxy in
            let w = proxy.size.width, h = proxy.size.height
            ZStack {
                dark
                RadialGradient(colors:[tint.opacity(0.75),tint.opacity(0.19),.clear],
                    center:UnitPoint(x:lit ? 0.79 : 0.96,y:0.22),startRadius:0,endRadius:h*0.95)
                Canvas { context, size in
                    for i in 0..<46 {
                        let t = CGFloat(i)/45
                        var path = Path()
                        path.move(to:CGPoint(x:-w*0.2,y:h*(0.26+t*0.4)))
                        path.addCurve(to:CGPoint(x:1.2*w,y:h*(0.33-t*0.65)),
                            control1:CGPoint(x:w*0.42,y:h*(0.92-t*0.9)),
                            control2:CGPoint(x:w*0.72,y:h*(0.96-t*0.32)))
                        context.stroke(path,with:.linearGradient(Gradient(colors:[.clear,tint,.white,tint]),
                            startPoint:.zero,endPoint:CGPoint(x:w,y:h*0.25)),lineWidth:i%9 == 0 ? 1.1 : 0.45)
                    }
                }.offset(x:lit ? 14 : -14,y:lit ? -6 : 6)
                LinearGradient(colors:[dark.opacity(0.62),.clear], startPoint:.leading,endPoint:.trailing)
                LinearGradient(colors:[.clear,dark],startPoint:.center,endPoint:.bottom)
            }
        }
    }
}

struct FinishFace: View {
    let style: CardFinish
    let lit: Bool
    let wide: Bool
    var fullColor: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var title: Text {
        switch style {
        case .diamond: Text(verbatim:"Pro Lifetime")
        case .chrome: Text(verbatim:"Pro")
        case .pearl: Text("我的电脑")
        case .sunset: Text("Canvas")
        }
    }

    private var signature: some View {
        Image("SharkodeWordmark").renderingMode(.template).resizable().scaledToFit()
            .frame(maxWidth:wide ? 108 : 76).accessibilityLabel("Sharkode")
    }

    private var links: [StationShortcut] {
        switch style.destination {
        case .canvas: [.search, .history]
        case .devices: [.windows, .scanner]
        case .membership: [.canvas, .devices]
        default: []
        }
    }

    var body: some View {
        let compactGem = style == .diamond && !wide
        let ink: Color = fullColor ? .white : .primary
        let utility = style == .sunset || style == .pearl
        let actions = wide ? links : [links[utility ? 0 : (compactGem ? 0 : 1)]]
        VStack(alignment:.leading, spacing:0) {
            HStack {
                if !compactGem { signature }
                Spacer(minLength:0)
                if fullColor && !utility {
                    Button(intent:ChangeCardLight(style)) {
                        Image(systemName:"sparkles").font(.system(size:15))
                            .rotationEffect(.degrees(lit ? 16 : -12))
                            .animation(reduced ? nil : .easeInOut(duration:0.7),value:lit)
                            .frame(width:44,height:44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("切换光泽")
                }
            }.frame(height:32).padding(.trailing,-7)
            Spacer(minLength: 0)
            HStack(spacing: wide ? 7 : 2) {
                VStack(alignment:.leading, spacing:3) {
                    if compactGem { signature }
                    title.font(.system(size:wide ? 24 : 18,weight:.semibold, design:.serif).italic())
                        .minimumScaleFactor(compactGem ? 0.54 : 0.68).lineLimit(1)
                        .accessibilityLabel(style.destination.title)
                }
                Spacer(minLength:0)
                ForEach(actions, id: \.self) { route in
                    Link(destination:route.url) {
                        VStack(spacing:4) {
                            Image(systemName:route.glyph).font(.system(size:17,weight:.medium))
                            if wide {
                                Text(route.title).font(.system(size:11,weight:.medium)).lineLimit(1)
                            }
                        }.frame(width:wide ? 65 : 44,height:wide ? 54 : 44)
                            .background(ink.opacity(0.12),in:RoundedRectangle(cornerRadius:16))
                            .overlay(RoundedRectangle(cornerRadius:16).stroke(ink.opacity(0.23),lineWidth:0.6))
                            .contentShape(Rectangle())
                    }.accessibilityLabel(route.title)
                }
            }.font(.system(size:18, weight:.medium))
                .buttonStyle(.plain).padding(.trailing,-4)
        }.padding(.horizontal,compactGem ? 15 : 18).padding(.top,20).padding(.bottom,13)
            .foregroundStyle(ink)
            .shadow(color:fullColor ? .black.opacity(0.75) : .clear,radius:2,y:1)
    }
}

private struct FinishTile: View {
    let style: CardFinish
    let entry: CardEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var mode
    @Environment(\.showsWidgetContainerBackground) private var background

    var body: some View {
        FinishFace(style:style, lit:entry.lit, wide:family == .systemMedium,
                   fullColor:background && mode == .fullColor)
            .containerBackground(for:.widget) {
                CardArtwork(style:style, lit:entry.lit)
            }
            .widgetURL(style.destination.url)
    }
}

protocol FinishWidget: Widget { var style: CardFinish { get } }
struct DiamondWidget: FinishWidget { let style = CardFinish.diamond }
struct ChromeWidget: FinishWidget { let style = CardFinish.chrome }
struct PearlWidget: FinishWidget { let style = CardFinish.pearl }
struct SunsetWidget: FinishWidget { let style = CardFinish.sunset }

extension FinishWidget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind:style.kind, provider:CardProvider(style:style)) { entry in
            FinishTile(style:style, entry:entry)
        }.configurationDisplayName(style.name).description(style.detail)
            .supportedFamilies([.systemSmall,.systemMedium])
            .contentMarginsDisabled()
    }
}
