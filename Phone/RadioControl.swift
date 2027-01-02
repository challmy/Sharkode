import SwiftUI
import AVFAudio


struct RadioControl: View {
    @Environment(\.locale) private var locale
    @ObservedObject var model: PhoneModel
    @ObservedObject var voice: Voice
    @Binding var enter: Bool
    @State private var captureTask: Task<Void, Never>?
    @Binding var holding: Bool
    @State private var askSpeechConsent=false
    @Binding var cancelled: Bool
    @State private var original = ""
    private var showsActions: Bool { (!model.draft.isEmpty || sendingPulse) && !holding && !voice.preparing && !voice.recording }
    @Binding var sendingPulse: Bool
    var orb = false
    let openEditor: () -> Void
    @State private var pulseReset: Task<Void,Never>?
    @AppStorage("sendMotion") private var sendMotion = true
    @AppStorage("stationHaptics") private var haptics = true
    private var keyHeight: CGFloat { vertical == .compact ? 50 : 64 }
    private var canSend: Bool {
        !model.draft.isEmpty && model.draft.utf8.count <= 12000 && model.online && model.snapshot?.inputEnabled == true && !model.sending && !voice.recording && (!voice.preparing || voice.finalizing)
    }
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.verticalSizeClass) private var vertical

    var body: some View {
        Group {
            if orb {
                talkKey.frame(width:48,height:48)
                    .clipShape(Circle())
            } else {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let sendWidth = max(74, keyHeight * 1.35)
                let editWidth = max(50, keyHeight - 2)
                let splitGap = (keyHeight * 0.23).rounded()
                let inset: CGFloat = showsActions ? 0 : 20
                let leftWidth = width - 2 * inset - (showsActions ? sendWidth + splitGap : 0)
                ZStack(alignment: .leading) {
                    RadioShells(width: width, height: keyHeight, sendWidth: sendWidth,
                                splitGap: splitGap, expanded: showsActions, holding: holding, cancelled: cancelled)
                        .opacity(showsActions ? 1 : 0)
                        .accessibilityHidden(true).allowsHitTesting(false)
                    HStack(spacing: 0) {
                        talkKey
                        HStack(spacing: 0) {
                            Rectangle().fill(.white.opacity(0.26)).frame(width: 1, height: 19)
                            Button(action: openEditor) {
                                RadioActionIcon(kind: .edit, size: min(25, keyHeight * 0.43))
                                    .frame(width: editWidth - 1, height: keyHeight).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(.white)
                             .accessibilityLabel(locale.interfaceText("用键盘编辑")).disabled(model.sending)
                        }
                        .frame(width: showsActions ? editWidth : 0, alignment: .leading).clipped()
                        .opacity(showsActions ? 1 : 0).allowsHitTesting(showsActions).accessibilityHidden(!showsActions)
                    }.frame(width: max(0,leftWidth), height: keyHeight).offset(x: inset)
                    Button {
                        if voice.finalizing { voice.stop() }
                        sendDraft()
                    } label: {
                        RadioActionIcon(kind: model.sending ? .busy : (sendingPulse ? .delivered : .send),
                                         size: min(25, keyHeight * 0.43))
                            .padding(8)
                            .offset(x:model.sending && !reduce ? -5 : 0)
                            .animation(reduce ? nil : .spring(duration:0.3),value:model.sending)
                            .scaleEffect(sendingPulse && !reduce ? 1.10 : 1)
                         .frame(width: sendWidth, height: keyHeight).contentShape(Capsule())
                    }.buttonStyle(.plain).disabled(!canSend || !showsActions)
                     .opacity(showsActions ? (canSend || sendingPulse || model.sending ? 1 : 0.55) : 0)
                     .offset(x: width - sendWidth + (showsActions ? 0 : 12))
                     .accessibilityHidden(!showsActions).allowsHitTesting(showsActions)
                     .accessibilityLabel(locale.interfaceText("发送到电脑"))
                }.frame(width: width, height: keyHeight, alignment: .leading)
                 .animation(reduce ? nil : .spring(duration: 0.44, bounce: 0.08), value: showsActions)
            }
            .frame(height: keyHeight).padding(.horizontal, -20)
            .anchorPreference(key:RadioBounds.self,value:.bounds) { $0 }

        }.padding(.horizontal, 20).padding(.vertical, vertical == .compact ? 5 : 12)
            }
        }
            .onChange(of:model.delivery) { _,_ in
                pulseReset?.cancel()
                if haptics { UIImpactFeedbackGenerator(style:.light).impactOccurred(intensity:0.65) }
                if sendMotion {
                    withAnimation(reduce ? nil : .spring(response:0.26,dampingFraction:0.68)) { sendingPulse = true }
                    pulseReset = Task {
                    try? await Task.sleep(for:.milliseconds(1050))
                    guard !Task.isCancelled else { return }
                    withAnimation(reduce ? nil : .easeOut(duration:0.16)) { sendingPulse = false }
                    }
                }
            }
            .onChange(of: model.draft) { _, _ in if !holding && !voice.recording { model.preserveDraft() } }

            .sensoryFeedback(.selection,trigger:cancelled) { _,_ in haptics }
            .alert("使用阿里云实时语音识别？",isPresented:$askSpeechConsent){
                Button("同意使用"){if let a=model.account{UserDefaults.standard.set(true,forKey:CloudVoiceConsent.key(a))}}
                Button("取消",role:.cancel){}
            }message:{Text("按住说话时，录音会通过 Sharkode 实时发送给阿里云（北京）并转换成文字。上滑取消会停止传输并丢弃本次草稿。你可以在设置中撤回同意。")}
            .onDisappear { pulseReset?.cancel(); sendingPulse=false; holding = false; cancelled=false; captureTask?.cancel(); voice.stop() }
    }
    private func sendDraft() { Task { await model.act(.type(model.draft, enter), displayed:model.snapshot) } }
    @Environment(\.colorScheme) private var scheme
    private var talkKey: some View {
        let phase:VoicePhase = cancelled ? .error : voice.finalizing ? .thinking : voice.recording ? .listening : voice.preparing ? .connecting : model.sending ? .disabled : .idle
        let label=locale.interfaceText(cancelled ? "松开取消" : holding ? "上滑取消" : voice.finalizing ? "正在转写…" : "按住说话")
        return VoicePill(orb:orb,level:CGFloat(voice.levels.last ?? 0),phase:phase,text:label,embedded:showsActions || orb,standardVoice:true,pressed:holding)
                    .environment(\.colorScheme,showsActions || orb ? .dark:scheme)
                    .frame(maxWidth:.infinity,minHeight:orb ? 48 : keyHeight)
                    .contentShape(Rectangle())
                    .overlay {
                        PressSurface(haptics:haptics, down:{
                            guard !model.sending, !voice.finalizing else {return}
                            holding = true; cancelled = false; begin()
                        }, move:{ delta in
                            if holding {cancelled = delta < (cancelled ? -34 : -44)}
                        },
                        up:{ interrupted, duration in
                            let quickEdit = !orb && !interrupted && !cancelled && duration < 0.28 && original.isEmpty && !model.sending
                            release(discard:cancelled || quickEdit)
                            if quickEdit { Task { @MainActor in await Task.yield(); openEditor() } }
                        })
                    }
                    .accessibilityElement().accessibilityLabel(locale.interfaceText("对讲录音")).accessibilityAddTraits(.isButton)
                    .accessibilityHint(locale.interfaceText("双击开始，再次双击结束"))
                    .accessibilityAction(named:"键盘输入") { openEditor() }
                    .accessibilityAction { if voice.recording { voice.finishPhrase() } else if !voice.preparing && !model.sending { begin() } }
    }
    private func begin() {
        original = model.draft
        let saved = original, target=model.target?.id, device=model.computers.first?.id, owner=model.historyAccount
        captureTask = Task {
            guard let a=model.account else{return}; let consent=UserDefaults.standard.bool(forKey:CloudVoiceConsent.key(a))
            if AVAudioApplication.shared.recordPermission == .undetermined || !consent {
                // Defer a first-use permission sheet until the finger has committed to recording.
                try? await Task.sleep(for:.milliseconds(300))
            }
            guard !Task.isCancelled, model.target?.id==target, model.computers.first?.id==device, model.historyAccount==owner else { return }
            guard consent else {askSpeechConsent=true;return}
            await voice.start(account:model.account) { text in
                guard model.target?.id==target, model.computers.first?.id==device, model.historyAccount==owner else {return}
                model.draft = saved.isEmpty ? text : saved + " " + text
            }
        }
    }
    private func release(discard: Bool) {
        guard holding else { return }
        if discard {
            var transaction=Transaction(animation:nil)
            transaction.disablesAnimations=true
            withTransaction(transaction) {
                captureTask?.cancel()
                voice.stop()
                model.draft=original
                holding=false
                cancelled=false
            }
            model.preserveDraft()
            return
        }
        holding = false
        if voice.recording { voice.finishPhrase() }
        else if !voice.finalizing {
            // The timer or a disconnected socket may have ended capture
            // before touch-up. Keep the last transcript, including its prefix.
            captureTask?.cancel()
            if voice.preparing { voice.stop() }
        }
        cancelled = false
        model.preserveDraft()
    }
}

private struct RadioActionIcon: View {
    enum Kind { case send, edit, busy, delivered }
    let kind: Kind
    let size: CGFloat
    var body: some View {
        Group {
            if kind == .busy {
                ProgressView().controlSize(.small).tint(.white)
            } else {
                Path { p in
                    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                        CGPoint(x: x * size / 24, y: y * size / 24)
                    }
                    switch kind {
                    case .send:
                        p.move(to: point(12, 2.6))
                        p.addLine(to: point(21, 11.9)); p.addLine(to: point(15.4, 11.9))
                        p.addLine(to: point(15.4, 21.1)); p.addLine(to: point(8.6, 21.1))
                        p.addLine(to: point(8.6, 11.9)); p.addLine(to: point(3, 11.9))
                        p.closeSubpath()
                    case .edit:
                        p.move(to: point(3.5, 20.5)); p.addLine(to: point(5, 15))
                        p.addLine(to: point(16.3, 3.7))
                        p.addQuadCurve(to: point(19.2, 3.7), control: point(17.8, 2.2))
                        p.addLine(to: point(20.3, 4.8))
                        p.addQuadCurve(to: point(20.3, 7.7), control: point(21.8, 6.2))
                        p.addLine(to: point(9, 19)); p.closeSubpath()
                        p.move(to: point(14.7, 5.3)); p.addLine(to: point(18.7, 9.3))
                    case .delivered:
                        p.move(to: point(3.5, 12)); p.addLine(to: point(9.5, 18))
                        p.addLine(to: point(21, 6))
                    case .busy: break
                    }
                }.stroke(.white, style: StrokeStyle(lineWidth: size * 0.10, lineCap: .round, lineJoin: .round))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

// Both shells stay mounted. At rest the send end sits inside the talk capsule.
// One spring moves their inner edges apart without scaling the corner radius.
private struct RadioShells: View {
    let width, height, sendWidth, splitGap: CGFloat
    let expanded, holding, cancelled: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorScheme) private var scheme
    private var ink: Color {
        if cancelled { return Color.red }
        if scheme == .dark { return Color(white:0.18) }
        // Both layouts use 35% of the sRGB interval from black to #1D1D1D.
        return Color(.sRGB, white: 10.0 / 255.0, opacity: 1)
    }
    private let shape = Capsule(style: .continuous)
    @ViewBuilder private var glass: some View {
        if #available(iOS 26.0, *) {
            Color.clear.glassEffect(.clear, in: shape).environment(\.colorScheme, .dark)
        } else { shape.fill(.ultraThinMaterial) }
    }
    private var enamel: some View {
        ZStack {
            shape.inset(by: solid ? 0 : 1.8).fill(ink)
            if !solid {
                shape.strokeBorder(LinearGradient(stops: [
                    .init(color: .white.opacity(holding ? 0.72 : 0.55), location: 0),
                    .init(color: .black.opacity(0.75), location: 0.32),
                    .init(color: .black.opacity(0.75), location: 0.70),
                    .init(color: .white.opacity(0.28), location: 1)
                ], startPoint: .top, endPoint: .bottom), lineWidth: 1.3)
            }
        }
    }
    private func shells<Face: View>(@ViewBuilder _ surface: () -> Face) -> some View {
        // Only the painted ends extend outwards. Touch surfaces stay on screen.
        let bleed: CGFloat = expanded ? 120 : 0
        let inset: CGFloat = expanded ? 0 : 20
        return ZStack(alignment: .leading) {
            surface().frame(width: expanded ? sendWidth + bleed : height, height: height)
                .offset(x: expanded ? width - sendWidth : width - inset - height)
                .opacity(expanded ? 1 : 0)
            surface().frame(width: max(height, width - 2 * inset - (expanded ? sendWidth + splitGap : 0) + bleed), height: height)
                .offset(x: inset - bleed)
        }.frame(width: width, height: height, alignment: .leading)
    }
    var body: some View {
        ZStack {
            if !solid {
                if #available(iOS 26.0, *) {
                    shells { glass }
                } else { shells { glass } }
            }
            // Paint the opaque core outside the system glass compositing group.
            // Otherwise the backdrop can lift even a nominally black fill.
            shells { enamel }
        }
    }
}

struct TranscriptBalloon: View {
    let text: String
    let available: CGFloat
    let maximumHeight: CGFloat
    let solid: Bool
    var dark = false
    var emitting = false
    var departure:Date? = nil
    @AppStorage("voiceEffect") private var effect=0
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.colorScheme) private var scheme
    private var blackBubble:Bool { !dark && scheme == .light }
    private var ink: Color { dark || blackBubble ? .white : Station.ink }
    let canClear: Bool
    let edit: () -> Void
    let clear: () -> Void
    @Environment(\.locale) private var locale
    @ScaledMetric private var fontSize: CGFloat = 16
    var body: some View {
        let font = UIFont.systemFont(ofSize:fontSize)
        let gutter: CGFloat = canClear ? 44 : 17
        let width = min(max(80,min(available-32,360)), max(108,ceil((text as NSString).size(withAttributes:[.font:font]).width)+gutter+18))
        let measure = max(1,width-gutter-18)
        let rect = (text as NSString).boundingRect(with:CGSize(width:measure,height:10000),
            options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:font],context:nil)
        let height = min(maximumHeight,max(ceil(font.lineHeight),ceil(rect.height)))
        HStack(alignment:.top,spacing:0) {
            if emitting && !reduce && effect != 2 {
                SpeechFlight(text:text,measure:measure,height:height,fontSize:fontSize,ink:ink,amber:effect==1)
            } else {transcript(width:measure,height:height)}
            if canClear {
                Button(action:clear) {
                    Image(systemName:"xmark").font(.system(size:10,weight:.semibold)).foregroundStyle(ink)
                        .frame(width:23,height:23).background(ink.opacity(0.065),in:Circle())
                        .overlay { Circle().strokeBorder(ink.opacity(0.15),lineWidth:0.65) }
                        .frame(width:44,height:44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(locale.interfaceText("清除草稿"))
            } else { Color.clear.frame(width:gutter,height:1) }
        }.frame(minHeight:44,alignment:.center).padding(.bottom,7)
         .background {
            if blackBubble { BalloonShape().fill(.black) }
            else if dark { BalloonShape().fill(Color(white:0.14)) }
            else if solid { BalloonShape().fill(Station.paper) }
            else { BalloonShape().fill(.regularMaterial) }
         }
         .overlay { BalloonShape().stroke(ink.opacity(0.22),lineWidth:0.7).allowsHitTesting(false) }
         .shadow(color:(blackBubble ? Color.black:ink).opacity(0.10),radius:7,y:3)
         .modifier(BalloonDeparture(start:departure,effect:effect,text:text,fontSize:fontSize,measure:measure,height:height))
    }
    private func transcript(width measure:CGFloat,height:CGFloat) -> some View {
        ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment:.leading,spacing:0) {
                        Text(text).font(.system(size:fontSize)).foregroundStyle(ink)
                            .frame(maxWidth:.infinity,alignment:.leading)
                        Color.clear.frame(height:1).id("tail")
                    }
                }.scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize).frame(width:measure,height:height)
                 .onAppear { proxy.scrollTo("tail",anchor:.bottom) }
                 .onChange(of:text) { _,_ in proxy.scrollTo("tail",anchor:.bottom) }
            }.padding(.leading,18).padding(.vertical,12)
             .contentShape(Rectangle()).onTapGesture(perform:edit)
             .accessibilityElement(children:.ignore).accessibilityLabel(text).accessibilityAddTraits(.isButton)
             .accessibilityIdentifier("transcript-balloon").accessibilityHint(locale.interfaceText("轻点编辑草稿"))
             .accessibilityAction { edit() }
    }
}

private struct BalloonShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height - 7, mid = w*0.45
        let r = min(21,h/2)
        var p = Path()
        p.move(to:CGPoint(x:r,y:0))
        p.addLine(to:CGPoint(x:w-r,y:0)); p.addQuadCurve(to:CGPoint(x:w,y:r), control:CGPoint(x:w,y:0))
        p.addLine(to:CGPoint(x:w,y:h-r)); p.addQuadCurve(to:CGPoint(x:w-r,y:h),control:CGPoint(x:w,y:h))
        p.addLine(to:CGPoint(x:mid+11,y:h)); p.addCurve(to:CGPoint(x:mid-2,y:h+7),control1:CGPoint(x:mid+5,y:h),control2:CGPoint(x:mid+1,y:h+7))
        p.addCurve(to:CGPoint(x:mid-12,y:h),control1:CGPoint(x:mid-6,y:h+7),control2:CGPoint(x:mid-5,y:h))
        p.addLine(to:CGPoint(x:r,y:h)); p.addQuadCurve(to:CGPoint(x:0,y:h-r),control:CGPoint(x:0,y:h))
        p.addLine(to:CGPoint(x:0,y:r)); p.addQuadCurve(to:CGPoint(x:r,y:0),control:.zero)
        p.closeSubpath()
        return p
    }
}

struct DraftEditor: View {
    @Environment(\.locale) private var locale
    @Binding var text: String
    @Binding var enter: Bool
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    var body: some View {
        NavigationStack {
            TextEditor(text: $text).scrollContentBackground(.hidden).font(.title3).padding().background(Station.paper).focused($editing).accessibilityIdentifier("draft")
                .navigationTitle(locale.interfaceText("编辑指令")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarLeading) { Menu { Picker(locale.interfaceText("发送方式"), selection: $enter) { Text(locale.interfaceText("输入并回车")).tag(true); Text(locale.interfaceText("仅输入")).tag(false) } } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel(locale.interfaceText("发送方式")) }; ToolbarItem(placement: .confirmationAction) { Button(locale.interfaceText("完成")) { dismiss() } } }.onAppear { editing = true }
        }.presentationBackground(Station.paper).presentationDetents([.medium, .large])
    }
}

struct PressSurface: UIViewRepresentable {
    var haptics: Bool
    var down: () -> Void
    var move: (CGFloat) -> Void
    var up: (Bool, TimeInterval) -> Void
    func makeUIView(context:Context) -> TouchView {
        let view = TouchView()
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ view:TouchView,context:Context) { view.handlers = self }
    final class TouchView: UIView {
        var handlers: PressSurface?
        var origin: CGFloat = 0
        private var beganAt: TimeInterval = 0
        let feedback = UIImpactFeedbackGenerator(style:.heavy)
        override func didMoveToWindow() { super.didMoveToWindow(); if window != nil { feedback.prepare() } }
        override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent?) {
            guard let touch=touches.first else {return}
            beganAt = touch.timestamp
            origin = touch.location(in:window).y
            if handlers?.haptics == true { feedback.impactOccurred(intensity:1) }
            handlers?.down()
        }
        override func touchesMoved(_ touches:Set<UITouch>,with event:UIEvent?) {
            if let touch=touches.first { handlers?.move(touch.location(in:window).y-origin) }
        }
        override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent?) {
            if let touch=touches.first { handlers?.move(touch.location(in:window).y-origin) }
            handlers?.up(false, (touches.first?.timestamp ?? .infinity) - beganAt); feedback.prepare()
        }
        override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent?) { handlers?.up(true, .infinity) }
    }
}

struct RadioBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct RecordingHalo: ViewModifier {
    let active:Bool
    let level:CGFloat
    let safeBottom:CGFloat
    @AppStorage("voiceLight") private var enabled=true
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.verticalSizeClass) private var vertical
    func body(content:Content)->some View {
        content.background(alignment:.bottom) {
            if active && enabled && !solid {
                RecordingGlow(level:level,reduced:reduced)
                    .frame(height:(vertical == .compact ? 175 : 310)+safeBottom)
                    .offset(y:safeBottom).transition(.opacity)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

private struct RecordingGlow: View {
    let level: CGFloat
    let reduced: Bool
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(minimumInterval:1/30, paused:reduced)) { timeline in
            Canvas { context, size in
                let phase = reduced ? 0 : timeline.date.timeIntervalSince(start)
                let w = size.width, h = size.height
                let bands: [(Color, CGFloat, Double, CGFloat)] = [
                    (.indigo,0.12,0.8,0.80), (.cyan,0.55,1.7,0.67), (.purple,0.89,3.6,0.93)
                ]
                for (color, origin, delay, height) in bands {
                    let sway = CGFloat(sin(phase*0.88+delay))
                    let breath = CGFloat(cos(phase*1.45+delay))
                    let x = w*(origin+sway*0.12)
                    let reach = h*(height + breath*0.09 + (reduced ? 0 : level*0.13))
                    var layer = context
                    layer.translateBy(x:x,y:h*(0.99+breath*0.05))
                    layer.scaleBy(x:w*0.87,y:reach)
                    let box = CGRect(x:-1,y:-1,width:2,height:2)
                    layer.fill(Path(ellipseIn:box),with:.radialGradient(
                        Gradient(stops:[.init(color:color.opacity(0.47),location:0),
                                        .init(color:color.opacity(0.20),location:0.43),
                                        .init(color:.clear,location:1)]),
                        center:.zero,startRadius:0,endRadius:1))
                }
            }
        }
    }
}

struct SkyPad:View {
    @ObservedObject var mic:SkyTalk
    @ObservedObject var model:PhoneModel
    @Environment(\.scenePhase) var phase
    @AppStorage("stationHaptics") private var haptics=true
    let orb:Bool
    @Environment(\.verticalSizeClass) private var vertical
    private var phaseLabel:(VoicePhase,String) {
        if !model.online || model.snapshot?.inputEnabled != true {return (.disabled,"等待电脑")}
        if mic.setup != nil || ["失败","中断","未响应","重试","出错"].contains(where:mic.status.contains) {return (.error,"连接异常")}
        if mic.confirmHandsFree {return (.idle,"等待确认")}
        if mic.status.contains("思考") || mic.status.contains("处理") {return (.thinking,"正在思考")}
        if mic.status.contains("操作") {return (.speaking,"正在操作")}
        if mic.connecting || mic.status.contains("连接模型") || (!mic.active && (mic.handsFree || !mic.pilot)) {return (.connecting,"正在连接")}
        if !mic.active {return (.idle,"按住 · Pilot")}
        return (.listening,mic.pilot ? "Pilot · 正在听":"SkyDive · 传音中")
    }
    @State private var showingReply=false
    @State private var replyFailed=false
    @State private var clearReply:Task<Void,Never>?
    private var pill:some View {
        let state=phaseLabel
        let replying=showingReply && state.0 == .listening && !mic.pilotReply.isEmpty
        let current:VoicePhase=replying ? (replyFailed ? .error:.speaking):state.0
        let message=replying ? (replyFailed ? "需要确认":"已回复"):state.1
        return VoicePill(orb:orb,level:CGFloat(mic.power),phase:current,text:message)
            .onChange(of:mic.pilotReply){_,text in
                clearReply?.cancel()
                showingReply = !text.isEmpty
                replyFailed=["没能","未能","暂停本轮","还没有","未处理","无法","未确认"].contains(where:text.contains)
                clearReply=Task {try? await Task.sleep(for:.seconds(1.6));if !Task.isCancelled {showingReply=false}}
            }
            .onDisappear{clearReply?.cancel()}
    }
    var body:some View {
        Group {
            if mic.handsFree || !mic.pilot {
                Button {mic.exitMode()} label:{
                    pill
                }.buttonStyle(.plain).accessibilityLabel(phaseLabel.1+"，点按结束免提传音")
            } else {
        pill
        .overlay {
            PressSurface(haptics:haptics,down:{
                guard model.online, model.snapshot?.inputEnabled==true, !model.switchingPreview,
                      model.target?.isDisplay==true else {return}
                mic.begin(model.pairing?.device)
            },move:{_ in},up:{cancelled,_ in if mic.active || mic.connecting {mic.stop(commit:!cancelled)}})
            .clipShape(Capsule())
        }
            }
        }
        .frame(maxWidth:orb ? 48:.infinity)
        .padding(.horizontal,orb ? 0:20)
        .onChange(of:phase){_,v in if v != .active && !mic.handsFree {mic.stop()}}
        .onChange(of:model.attachmentRevision){_,_ in if !mic.handsFree {mic.stop()}}
        .onChange(of:model.online && !model.switchingPreview && model.snapshot?.inputEnabled==true){_,valid in if !valid && !mic.handsFree {mic.stop()}}
        .onDisappear {if !mic.handsFree {mic.stop()}}
    }
}

// Only a pure suffix extension can launch new particles.
private struct TranscriptDelta {
    let append:Bool
    let changed:Range<Int>
    init(_ old:String,_ new:String) {
        let prefix=zip(old,new).prefix(while:{$0==$1}).count
        append=prefix == old.count
        let suffix=zip(old.dropFirst(prefix).reversed(),new.dropFirst(prefix).reversed()).prefix(while:{$0==$1}).count
        changed=prefix..<(new.count-suffix)
    }
}

private struct SpeechFlight:View {
    let text:String
    let measure,height,fontSize:CGFloat
    let ink:Color
    let amber:Bool
    @Environment(\.verticalSizeClass) var vertical
    struct Letter {
        let birth:Double
        let points:GravityInk
        let center:CGPoint
    }
    @State private var flights=[Int:Letter]()
    @State private var correction=0..<0
    @State private var correctedAt:Double=0
    @State private var previousLength=0
    @State private var prior=""
    private func transcript(_ now:Double)->Text {
        let current=prior == text
        let visible=current ? (flights.filter{now-$0.value.birth<0.32}.keys.min() ?? text.count) : (text.hasPrefix(prior) ? prior.count:text.count)
        let cut=text.index(text.startIndex,offsetBy:min(text.count,visible))
        let progress=min(1,max(0,(now-correctedAt)/0.24))
        let tail=Text(String(text[cut...])).foregroundColor(.clear)
        guard current,progress<1,!correction.isEmpty,correction.upperBound<=visible else {
            return Text(String(text[..<cut])).foregroundColor(ink)+tail
        }
        let start=text.index(text.startIndex,offsetBy:correction.lowerBound)
        let end=text.index(start,offsetBy:correction.count)
        let base=Text(String(text[..<start])).foregroundColor(ink)
        let revised=String(text[start..<end])
        let glow:Color=amber ? Color(red:1,green:0.81,blue:0.48):Color(red:0.58,green:0.86,blue:1)
        return base + Text(revised).foregroundColor(progress<0.32 ? glow.opacity(0.65+progress):ink.opacity(0.8+0.2*progress)) + Text(String(text[end..<cut])).foregroundColor(ink) + tail
    }
    @State private var finish:Double=0
    @State private var resting=true
    var body:some View {
        TimelineView(.animation(paused:resting)) { tick in
            let now=tick.date.timeIntervalSinceReferenceDate
            transcript(now)
                .font(.system(size:fontSize)).fixedSize(horizontal:false,vertical:true)
                .frame(width:measure,height:height,alignment:.bottomLeading).clipped()
                .overlay(alignment:.top) {
                    Canvas { ctx,size in
                        let compact=vertical == .compact
                        let sx=size.width/2+(compact ? -38:-48)
                        let sy=height+(compact ? 60:90)
                        var white=Path(),color=Path()
                        for (_,item) in flights {
                            let p=CGFloat((now-item.birth)/0.32)
                            if p<0 || p>=1 {continue}
                            for (i,d) in item.points.dots.enumerated() {
                                let seed=CGFloat((i*709)%991)/991
                                let u=max(0,min(1,(p-seed*0.19)/0.81))
                                let v=u*u*(3-2*u)
                                let wave=sin(.pi*u)
                                let x=80+sx+(item.center.x+d.x-sx)*v+wave*(10+seed*14)*sin(5*u)
                                let y=sy+(item.center.y+d.y-sy)*v-wave*(5+seed*10)
                                let q=0.38+seed*0.38
                                let rect=CGRect(x:x-q,y:y-q,width:2*q,height:2*q)
                                if i%2==0{white.addEllipse(in:rect)}else{color.addEllipse(in:rect)}
                            }
                        }
                        ctx.fill(color,with:.color(amber ? .orange:.cyan))
                        ctx.fill(white,with:.color(.white))
                    }.frame(width:measure+160,height:height+130).allowsHitTesting(false)
                }
        }
        .padding(.leading,18).padding(.vertical,12)
        .onChange(of:text,initial:true){_,new in update(new)}
        .task(id:finish){
            guard finish>0 else{return}
            try? await Task.sleep(for:.seconds(max(0,finish-Date.timeIntervalSinceReferenceDate)))
            if !Task.isCancelled {flights.removeAll();resting=true}
        }
        .accessibilityElement(children:.ignore).accessibilityLabel(text)
    }
    private func update(_ value:String) {
        let now=Date.timeIntervalSinceReferenceDate
        let delta=TranscriptDelta(prior,value)
        // A revised hypothesis already belongs in the bubble, even if it grew.
        // Speech recognition may retract words and immediately restore them.
        let restoring=now-correctedAt<0.65 && prior.count<previousLength
        guard delta.append && !restoring else {
            previousLength=max(restoring ? previousLength:0,prior.count)
            prior=value
            flights.removeAll()
            correction=delta.changed
            correctedAt=now
            resting=correction.isEmpty
            finish=now+0.25
            return
        }
        let common=delta.changed.lowerBound
        let chars=Array(value)
        let first=max(0,chars.count-18)
        let storage=NSTextStorage(string:value,attributes:[.font:UIFont.systemFont(ofSize:fontSize)])
        let layout=NSLayoutManager()
        let container=NSTextContainer(size:CGSize(width:measure,height:100000))
        container.lineFragmentPadding=0
        layout.addTextContainer(container);storage.addLayoutManager(layout);layout.ensureLayout(for:container)
        let offset=height-ceil(layout.usedRect(for:container).height)
        var next=[Int:Letter]()
        var index=String(chars.prefix(first)).utf16.count
        for n in first..<chars.count {
            let glyph=String(chars[n])
            defer {index+=glyph.utf16.count}
            let existing=n<common ? flights[n]:nil
            if n<common && existing==nil {continue}
            let birth=existing?.birth ?? now+Double(n-max(first,common))*min(0.048,0.32/Double(max(1,chars.count-common)))
            if now-birth>=0.32 {continue}
            let range=layout.glyphRange(forCharacterRange:NSRange(location:index,length:glyph.utf16.count),actualCharacterRange:nil)
            let rect=layout.boundingRect(forGlyphRange:range,in:container)
            next[n]=Letter(birth:birth,points:existing?.points ?? GravityInk(glyph,size:fontSize),center:CGPoint(x:rect.midX,y:offset+rect.midY))
        }
        prior=value;flights=next;resting=next.isEmpty
        finish=(next.values.map(\.birth).max() ?? now)+0.33
    }
}

// The disappearing copy exists only after acknowledgement. Sample visible
// strokes once, keeping the amount of work independent of the draft length.
private struct BalloonDeparture:ViewModifier {
    let start:Date?
    let effect:Int
    let text:String
    let fontSize,measure,height:CGFloat
    @State private var points=[CGPoint]()

    @ViewBuilder func body(content:Content)->some View {
        if let start {
            let particles=points
            TimelineView(.animation) { tick in
                let p=min(1,max(0,tick.date.timeIntervalSince(start)/0.5))
                content
                    .mask {
                        LinearGradient(colors:[.clear,.white],
                            startPoint:UnitPoint(x:1.48*p-0.32,y:0.5),
                            endPoint:UnitPoint(x:1.48*p,y:0.5))
                    }
                    .overlay {
                        Canvas { ctx,size in
                            let glyphs=effect == 0 ? ["0","1","+","X"].map {
                                ctx.resolve(Text($0).font(.system(size:5,weight:.medium,design:.monospaced)).foregroundColor(.white))
                            } : []
                            var dust=Path(),stars=Path()
                            for (i,d) in particles.enumerated() {
                                let seed=Double((i*773)%997)/997
                                let age=(p-0.59*d.x/size.width-seed*0.06)/0.35
                                guard age>0,age<1 else {continue}
                                let theta=Double(i)*2.39996
                                let drift=age*(8+seed*29)
                                let x=d.x+drift*(0.85+cos(theta))
                                let y=d.y+drift*(sin(theta)-0.55)
                                if !glyphs.isEmpty && i%9==0 {
                                    var stamp=ctx
                                    stamp.opacity=1-age
                                    stamp.draw(glyphs[i%4],at:CGPoint(x:x,y:y))
                                } else {
                                    let r=(0.72+seed*0.95)*(1-age*age)
                                    let rect=CGRect(x:x-r,y:y-r,width:r*2,height:r*2)
                                    if i%4==0 { stars.addEllipse(in:rect) } else {dust.addEllipse(in:rect)}
                                }
                            }
                            let tint:Color=effect == 1 ? .orange : effect == 0 ? .cyan:.mint
                            ctx.fill(dust,with:.color(tint.opacity(0.85)))
                            ctx.fill(stars,with:.color(effect == 1 ? .yellow:.white))
                        }
                    }
            }
            .onAppear { points=sample() }
        } else { content }
    }

    private func sample()->[CGPoint] {
        let font=UIFont.systemFont(ofSize:fontSize)
        let string=text as NSString
        let options:NSStringDrawingOptions=[.usesLineFragmentOrigin,.usesFontLeading]
        let attributes:[NSAttributedString.Key:Any]=[.font:font,.foregroundColor:UIColor.white]
        let lines=ceil(string.boundingRect(with:CGSize(width:measure,height:100000),options:options,attributes:attributes,context:nil).height)
        let size=CGSize(width:ceil(measure+62),height:ceil(max(44,height+24)+7))
        let w=Int(size.width),h=Int(size.height)
        let format=UIGraphicsImageRendererFormat()
        format.scale=1
        let image=UIGraphicsImageRenderer(size:size,format:format).image { context in
            let cg=context.cgContext
            cg.setStrokeColor(UIColor.white.cgColor)
            cg.addPath(BalloonShape().path(in:CGRect(origin:.zero,size:size)).cgPath)
            cg.strokePath()
            cg.clip(to:CGRect(x:18,y:12,width:measure,height:height))
            string.draw(with:CGRect(x:18,y:12+height-lines,width:measure,height:lines),options:options,attributes:attributes,context:nil)
        }
        guard let cg=image.cgImage,let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0),let data=ctx.data else{return []}
        ctx.draw(cg,in:CGRect(origin:.zero,size:size))
        let pixels=data.assumingMemoryBound(to:UInt8.self)
        var samples=[CGPoint]()
        for y in 0..<h {
            for x in 0..<w where pixels[y*w+x]>65 && (x+3*y)%4==0 {
                samples.append(CGPoint(x:x,y:y))
            }
        }
        let step=max(1,(samples.count+1199)/1200)
        return stride(from:0,to:samples.count,by:step).map {samples[$0]}
    }
}
