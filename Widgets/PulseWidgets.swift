import ActivityKit
import SwiftUI
import WidgetKit

struct Entry: TimelineEntry { let date: Date }
struct StationProvider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(placeholder(in: context)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

struct DevicesWidget: Widget {
    let kind = "PulseLink.Devices"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: StationProvider()) { _ in
            VStack(alignment: .leading) {
                HStack { Image("PulseMark").resizable().frame(width: 27, height: 27); Text("Sharkode").font(.subheadline.weight(.semibold)) }
                Spacer()
                HStack { Text("我的电脑").font(.title3.weight(.medium)); Spacer(); Image(systemName: "arrow.up.right") }
            }.foregroundStyle(.black).containerBackground(Color(red: 0.973, green: 0.969, blue: 0.953), for: .widget)
                .widgetURL(URL(string: "sharkode://devices"))
        }.configurationDisplayName("我的电脑").description("打开已绑定的电脑列表。").supportedFamilies([.systemSmall])
    }
}

private extension StationActivity.ContentState {
    var symbol:String? {
        switch eventKind {
        case "running":return "waveform"
        case "turn_finished","finished":return "checkmark.circle.fill"
        case "input_required":return "ellipsis.message.fill"
        case "approval":return "hand.raised.fill"
        case "failed","turn_failed":return "exclamationmark.triangle.fill"
        default:return nil
        }
    }
    var tint:Color {
        switch eventKind {
        case "failed","turn_failed":return Color(red:1,green:0.47,blue:0.43)
        case "approval":return Color(red:1,green:0.56,blue:0.22)
        case "input_required":return Color(red:1,green:0.77,blue:0.34)
        case "running":return Color(red:0.54,green:0.79,blue:1)
        case "turn_finished","finished":return Color(red:0.42,green:1,blue:0.72)
        default:return watchedCount == nil ? Color(red:0.46,green:0.78,blue:1) : Color(red:0.42,green:1,blue:0.81)
        }
    }
}

// The extension composites the Pro card's baked reflection. SwiftUI animates
// transforms on ActivityKit updates without running a display link in a widget.
private struct ExpandedReceipt: View {
    let attributes: StationActivity
    let state: StationActivity.ContentState
    let activityID: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var watching: Bool { state.watchedCount != nil }
    private var polished: Bool { state.polished == true }
    var lockScreen = false
    private var accent: Color { state.tint }
    private var status: LocalizedStringKey? {
        switch state.eventKind {
        case "running":return "任务中"
        case "turn_finished":return "本轮回复已完成"
        case "finished":return "任务已完成"
        case "failed","turn_failed":return "任务失败"
        case "input_required":return "需要你回答"
        case "approval":return "等你审批"
        default:return watching ? nil : "指令已送达"
        }
    }
    private var source: String {
        if let app=state.eventSource,!app.isEmpty{return app}
        let name = watching ? state.sources ?? "" : attributes.window
        return name.isEmpty ? "Sharkode" : name
    }

    // WidgetKit interpolates content updates, but may present an already
    // rendered frame when expanding. Keep both resting finishes complete.
    private var metal: some View {
        GeometryReader { area in
            let width = area.size.width
            let height = area.size.height
            let reverse = polished != (((state.watchedCount ?? 0) % 2 == 1) != (state.eventKind != nil))
            let moving = !reduceMotion && reverse
            let light = LinearGradient(colors:[accent.opacity(0.7),.white,accent,accent.opacity(0.75),.white],
                                       startPoint:.bottomLeading,endPoint:.topTrailing)
            ZStack {
                ForEach(0..<2) { layer in
                    Image("IslandChrome").renderingMode(.template).resizable()
                        .frame(width:width * 1.36,height:height * 1.65)
                        .foregroundStyle(light)
                        .rotationEffect(.degrees(layer == 0 ? -6 : 174))
                        .offset(x:(moving ? -1 : 1) * width * (layer == 0 ? 0.15 : -0.14))
                        .opacity((layer == 0) == reverse ? 0.34 : 0.96)
                }
                Image("IslandChrome").renderingMode(.template).resizable()
                    .frame(width:width*0.8,height:height*1.15)
                    .foregroundStyle(light)
                    .rotationEffect(.degrees(158))
                    .offset(x:width * (moving ? -0.39 : -0.26),y:-height*0.24)
                    .opacity(0.88)
                if !reduceMotion {
                    // A new event can have the same kind as the previous one.
                    // Move a narrow reflection on insertion even in that case.
                    if let event=state.eventID {
                        LinearGradient(colors:[.clear,accent.opacity(0.56),.white.opacity(0.8),.clear],
                                       startPoint:.leading,endPoint:.trailing)
                            .frame(width:width*0.32,height:height*1.6)
                            .rotationEffect(.degrees(20))
                            .offset(x:width*0.82)
                            .id(event)
                            .transition(.asymmetric(insertion:.offset(x:-width*1.64).animation(.easeInOut(duration:1.45)),removal:.identity))
                    }
                    LinearGradient(colors:[.clear,accent.opacity(0.24),.white.opacity(0.65),accent.opacity(0.18),.clear],
                                   startPoint:.leading,endPoint:.trailing)
                        .frame(width:width * 0.42,height:height * 1.5)
                        .rotationEffect(.degrees(22))
                        .offset(x:width * (moving ? 0.85 : -0.85))
                        .mask {
                            Image("IslandChrome").resizable().frame(width:width,height:height)
                        }
                }
            }
            .frame(width:width,height:height).clipped()
            .mask {
                LinearGradient(stops:[.init(color:.clear,location:0),.init(color:.white,location:0.12),
                                      .init(color:.white,location:0.89),.init(color:.clear,location:1)],
                               startPoint:.top,endPoint:.bottom)
                    .mask(LinearGradient(colors:[.clear,.white,.white,.white,.white,.white,.white,.white,.white,.clear],
                                         startPoint:.leading,endPoint:.trailing))
            }
            .overlay {
                RadialGradient(colors:[.black.opacity(0.79),.black.opacity(0.46),.clear],
                               center:UnitPoint(x:0.24,y:0.51),startRadius:12,endRadius:width*0.53)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration:1.65),value:reverse)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    var body: some View {
        HStack(spacing:6) {
            VStack(alignment:.leading,spacing:6) {
                if lockScreen {
                    HStack(spacing:6) {
                        Image("PulseMark").renderingMode(.template).resizable().scaledToFit().frame(width:19,height:16)
                        Text(verbatim:"Sharkode").font(.caption.weight(.semibold))
                        if watching {Text(state.delivered,style:.timer).font(.caption.monospacedDigit()).foregroundStyle(accent)}
                        else {Text(state.delivered,style:.time).font(.caption.monospacedDigit()).foregroundStyle(accent)}
                    }
                }
                HStack(spacing:7) {
                    ViewThatFits(in:.horizontal) {
                        Text(verbatim:source).fixedSize()
                        Text(verbatim:watching ? source.components(separatedBy:" · ").first ?? source : source)
                            .minimumScaleFactor(0.73)
                    }.font(.system(size:22,weight:.semibold,design:.rounded))
                    if let count=state.watchedCount {
                        HStack(spacing:3) {
                            Image(systemName:"bell.fill").font(.system(size:10))
                            Text(verbatim:String(count)).font(.system(size:13,weight:.bold,design:.rounded).monospacedDigit())
                                .contentTransition(.numericText(value:Double(count)))
                        }.foregroundStyle(accent).fixedSize()
                    }
                }
                HStack(spacing:5) {
                    let device=watching ? state.devices ?? "" : attributes.computer
                    if let status {
                        Text(status).foregroundStyle(accent).layoutPriority(1).minimumScaleFactor(0.8)
                        if !device.isEmpty {Text("·")}
                    } else { Image(systemName:"desktopcomputer").font(.system(size:11)) }
                    if !device.isEmpty {Text(verbatim:device)}
                }.font(.system(size:12,weight:.medium)).foregroundStyle(Color(white:0.78))
            }.lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
            Button(intent:PolishIsland(activityID)) {
                Image(systemName:state.symbol ?? (watching ? "sparkle" : "checkmark"))
                    .contentTransition(.symbolEffect(.replace))
                    .font(.system(size:watching ? 25:20,weight:.semibold))
                    .rotationEffect(.degrees(!reduceMotion && polished && watching && state.symbol == nil ? 180 : 0))
                    .frame(width:44,height:44)
                    .shadow(color:accent.opacity(0.75),radius:8)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("切换光泽")
        }
        .frame(height:lockScreen ? 110 : 86)
        .padding(.horizontal,23)
        .background {
            metal.mask {
                LinearGradient(stops:[.init(color:.clear,location:0),.init(color:.white,location:lockScreen ? 0.08 : 0.26),.init(color:.white,location:1)],startPoint:.top,endPoint:.bottom)
            }.padding(.top,lockScreen ? 0 : -23).padding(.bottom,lockScreen ? 0 : -8)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration:0.6),value:state.eventID)
        .animation(reduceMotion ? nil : .easeInOut(duration:1.25),value:polished)
        .animation(reduceMotion ? nil : .smooth(duration:0.55),value:state.watchedCount)
        .padding(.bottom,lockScreen ? 0 : 7)
        .foregroundStyle(.white)
        .environment(\.locale,Locale(identifier:attributes.language ?? "zh-Hans"))
    }
}

struct ReceiptActivity: Widget {
    private let mint=Color(red:0.49,green:0.94,blue:0.78)
    private func badge(_ count:Int)->some View {
        HStack(spacing:3) {
            Image(systemName:"bell.fill").font(.system(size:12))
            Text(verbatim:count>99 ? "99+" : String(count)).font(.caption.bold().monospacedDigit())
        }.foregroundStyle(mint)
    }
    private var receiptFin: some View {
        Image("PulseMark").renderingMode(.template).resizable().scaledToFit()
            .frame(width:22,height:18).foregroundStyle(.white).accessibilityHidden(true)
    }
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: StationActivity.self) { context in
            ExpandedReceipt(attributes:context.attributes,state:context.state,activityID:context.activityID,lockScreen:true)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
                .environment(\.colorScheme,.dark)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    receiptFin.padding(.leading,19).padding(.top,7)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Group {
                        if context.state.watchedCount != nil {
                            Text(context.state.delivered,style:.timer)
                                .multilineTextAlignment(.trailing).frame(width:65)
                                .foregroundStyle(context.state.tint)
                        } else {
                            Text(context.state.delivered,style:.time)
                                .foregroundStyle(Color(red:0.55,green:0.84,blue:1))
                        }
                    }.font(.system(size:13,weight:.medium,design:.rounded).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .padding(.top,8).padding(.trailing,19)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ExpandedReceipt(attributes:context.attributes,state:context.state,activityID:context.activityID)
                }
            } compactLeading: { receiptFin }
              compactTrailing: {
                  if let symbol=context.state.symbol {
                      HStack(spacing:3) {
                          Image(systemName:symbol).contentTransition(.symbolEffect(.replace))
                          if let count=context.state.watchedCount,count>1 {Text(String(count)).monospacedDigit()}
                      }.font(.caption.bold()).foregroundStyle(context.state.tint)
                  } else if let count=context.state.watchedCount {badge(count)}
                  else {Image(systemName:"checkmark.circle.fill").foregroundStyle(mint)}
              }
              minimal: {
                  if let symbol=context.state.symbol {Image(systemName:symbol).foregroundStyle(context.state.tint)}
                  else {receiptFin}
              }
            .keylineTint(context.state.tint.opacity(0.4))
        }
    }
}

@main struct PulseWidgets: WidgetBundle {
    var body: some Widget { DevicesWidget(); ReceiptActivity() }
}
