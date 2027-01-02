import SwiftUI
import DistortionWavesKit
import PhotosUI
import UniformTypeIdentifiers
import UserNotifications
import CoreImage
import AVFoundation
import ImageIO
import AuthenticationServices

@main
struct PulsePhoneApp: App {
    @UIApplicationDelegateAdaptor(WatchNotifications.self) var notifications
    var body: some Scene { WindowGroup { RemoteDesktopView().modifier(ReleaseReminder()).modifier(StartupNotificationPermission()).modifier(InterfaceLocale()) } }
}

private struct StartupNotificationPermission: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @AppStorage("Sharkode.notificationSettingsHintShown") private var shown = false
    @State private var showSettings = false
    func body(content: Content) -> some View {
        content.task(id: phase) {
            guard phase == .active else { return }
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard !Task.isCancelled else { return }
            switch settings.authorizationStatus {
            case .notDetermined:
                // Do not also subscribe this phone to maintenance announcements.
                shown = true
                if (try? await center.requestAuthorization(options: [.alert, .sound])) == true {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            case .denied where !shown:
                shown = true
                showSettings = true
            case .authorized, .provisional, .ephemeral:
                UIApplication.shared.registerForRemoteNotifications()
            default: break
            }
        }.alert("任务提醒", isPresented: $showSettings) {
            Button("打开设置") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
            Button("取消", role: .cancel) {}
        } message: { Text("允许通知后，关注的任务完成、需要审批或等待你回答时，可以在锁屏收到提醒。") }
    }
}

// Keep the large SwiftUI workspace and canvas out of the same evaluation
// stack on physical devices. Each layer owns its own update boundary.
private struct WorkspaceLayer:View {
    let render:()->AnyView
    var body:some View {render()}
}

// A recognizing ancestor drag can cancel UIKit presses (including push-to-talk).
// Observe touch-down only, declining every touch before recognition begins.
struct WorkspaceActivityObserver: UIViewRepresentable {
    final class Anchor: UIView, UIGestureRecognizerDelegate {
        let observer = UITapGestureRecognizer()
        override func willMove(toWindow next: UIWindow?) {
            observer.view?.removeGestureRecognizer(observer)
            super.willMove(toWindow:next)
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window else { return }
            observer.delegate = self
            observer.cancelsTouchesInView = false
            observer.delaysTouchesBegan = false
            observer.delaysTouchesEnded = false
            window.addGestureRecognizer(observer)
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if bounds.contains(touch.location(in:self)), !RelayIdle.shared.paused {
                RelayIdle.shared.touch()
            }
            return false
        }
    }
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {}
}

struct VoiceChoices:View {
    let source:CGRect
    struct Selection {
        let pilot:Bool
        var badge:CGRect?=nil

        func waveSource(entry:CGRect)->CGRect { badge ?? entry }
    }
    let select:(Selection)->Void
    let cancel:()->Void
    static func supportsSkydive(_ windows:[WindowTarget])->Bool {
        windows.contains { !$0.isDisplay && $0.app.trimmingCharacters(in:.whitespacesAndNewlines).caseInsensitiveCompare("ChatGPT") == .orderedSame }
    }
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var revealed=false

    @State private var picked:Bool?
    static let exitMilliseconds=160

    struct Dissolve:ViewModifier,Animatable {
        let chosen:Bool
        var animatableData:Double
        private func smooth(_ start:Double,_ end:Double)->Double {
            let t=min(1,max(0,(animatableData-start)/(end-start)))
            return t*t*(3-2*t)
        }
        var scale:Double {
            chosen ? 1-0.14*smooth(0,0.26)+0.23*smooth(0.26,0.64) : 1
        }
        var haze:Double {chosen ? smooth(0.52,1):smooth(0,0.69)}
        func body(content:Content)->some View {
            content.scaleEffect(scale).blur(radius:12*haze).opacity(1-haze)
        }
    }

    private struct SilverLogo:View,Animatable {
        let pilot:Bool
        var phase:Double
        var animatableData:Double {
            get {phase}
            set {phase=newValue}
        }
        var body:some View {
            let angle=(pilot ? -1.0 : 1.0)*360*(1-phase)
            let tilt=sin(angle * .pi/180)
            Group {
                if pilot {Image("PilotMark").renderingMode(.template).resizable().scaledToFit()}
                else {Image(systemName:"sparkles").resizable().scaledToFit()}
            }
            .foregroundStyle(.white)
            .padding(4)
            .drawingGroup()
            .layerEffect(ShaderLibrary.voiceSilver(.boundingRect,.float(Float(tilt))),maxSampleOffset:CGSize(width:3,height:3))
            .shadow(color:.black.opacity(0.7),radius:0.5,y:1)
            .shadow(color:.black.opacity(0.32),radius:4,y:4)
            .rotation3DEffect(.degrees(angle),axis:(0,1,0),perspective:0.38)
        }
    }

    // One low-contrast oval with a uniform core spanning both marks.
    private static let shade=Gradient(stops:[
        .init(color:.black,location:0),
        .init(color:.black,location:0.40),
        .init(color:.black.opacity(0.94),location:0.50),
        .init(color:.black.opacity(0.70),location:0.61),
        .init(color:.black.opacity(0.34),location:0.73),
        .init(color:.black.opacity(0.08),location:0.87),
        .init(color:.clear,location:1)
    ])

    private var expanded:Bool {revealed || reduce}
    // Both the rendered mark and the wave use this rect, excluding the caption and hit padding.
    static func badgeFrame(pilot:Bool,center:CGPoint,spread:CGFloat,size:CGFloat)->CGRect {
        CGRect(x:center.x+(pilot ? spread : -spread)-size/2,y:center.y-17-size/2,width:size,height:size)
    }
    private func choice(_ pilot:Bool, badge:CGRect)->some View {
        let size=badge.width
        return Button {
            guard picked == nil else {return}
            if !reduce {
                withAnimation(.linear(duration:0.14)){picked=pilot}
            }
            select(Selection(pilot:pilot,badge:badge))
        } label:{
            SilverLogo(pilot:pilot,phase:expanded ? 1:0)
                .frame(width:size,height:size)
                .overlay(alignment:.bottom) {
                    Text(verbatim:pilot ? "Pilot":"SkyDive")
                        .font(.system(size:16,weight:.semibold,design:.rounded)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.75).shadow(radius:3,y:1)
                        .offset(y:32).opacity(revealed ? 1:0)
                }
                .padding(.horizontal,14).padding(.vertical,34).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .modifier(Dissolve(chosen:picked==pilot,animatableData:picked==nil ? 0:1))
        .accessibilityIdentifier(pilot ? "voice-pilot":"voice-skydive")
    }
    var body:some View {
        GeometryReader { geo in
            let size=min(90,geo.size.width*0.235,geo.size.height*0.23)
            let frame=geo.frame(in:.global)
            let origin=source.isEmpty ? CGPoint(x:geo.size.width*0.86,y:geo.size.height*0.23)
                : CGPoint(x:source.midX-frame.minX,y:source.midY-frame.minY)
            let center=CGPoint(x:geo.size.width/2,y:geo.size.height*0.63)
            let spread=min(85,geo.size.width*0.215)
            ZStack {
                Color.clear.contentShape(Rectangle())
                    .ignoresSafeArea().onTapGesture {if picked==nil {cancel()}}.accessibilityHidden(true)
                Rectangle().fill(.ultraThinMaterial).overlay(Color.black.opacity(0.61))
                    .frame(width:spread*6.4,height:size*3.65)
                    .mask(EllipticalGradient(gradient:Self.shade,center:.center,startRadiusFraction:0,endRadiusFraction:0.5))
                    .opacity(expanded && picked==nil ? 0.44:0)
                    .scaleEffect(expanded ? 1:0.21)
                    .position(expanded ? center:origin)
                    .allowsHitTesting(false)
                ForEach([false,true],id:\.self) { pilot in
                    let rect=Self.badgeFrame(pilot:pilot,center:center,spread:spread,size:size)
                    let target=CGPoint(x:rect.midX,y:rect.midY)
                    choice(pilot,badge:rect.offsetBy(dx:frame.minX,dy:frame.minY))
                        .scaleEffect(expanded ? 1:0.21)
                        .position(expanded ? target:origin)
                }
            }.accessibilityAddTraits(.isModal).accessibilityAction(.escape){if picked==nil {cancel()}}
        }.onAppear {
            withAnimation(reduce ? .easeOut(duration:0.12):.timingCurve(0.18,0.61,0.28,1.035,duration:0.64)){revealed=true}
        }
    }
}

enum CoreAppearance: String, CaseIterable {
    static let key = "station.coreAppearance"
    static let nightKey = "station.coreDarkStart"
    static let dayKey = "station.coreLightStart"
    static let nightDefault = 22 * 60
    static let dayDefault = 7 * 60
    case system, light, dark, scheduled
    var name: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        case .scheduled: "定时"
        }
    }
}

struct CoreSchedule: Equatable {
    let night, day: Int
    func isDark(at date:Date, calendar:Calendar = .current) -> Bool {
        let minute = calendar.component(.hour,from:date)*60 + calendar.component(.minute,from:date)
        return night < day ? (night <= minute && minute < day) : (minute >= night || minute < day)
    }
    func nextChange(after date:Date, calendar:Calendar = .current) -> Date? {
        // A repeated or skipped hour can cross a boundary even without a matching wall time.
        var dates = [calendar.timeZone.nextDaylightSavingTimeTransition(after:date)].compactMap { $0 }
        for start in [night,day] {
            let time = DateComponents(hour:start/60,minute:start%60,second:0)
            for policy in [Calendar.RepeatedTimePolicy.first,.last] {
                if let next = calendar.nextDate(after:date,matching:time,matchingPolicy:.nextTime,repeatedTimePolicy:policy) {
                    dates.append(next)
                }
            }
        }
        return dates.min()
    }
}

struct RemoteDesktopView: View {
    @AppStorage(CoreAppearance.key) private var appearance = CoreAppearance.system
    @AppStorage(CoreAppearance.nightKey) private var night = CoreAppearance.nightDefault
    @AppStorage(CoreAppearance.dayKey) private var day = CoreAppearance.dayDefault
    @State private var clockRevision = 0
    private var schedule:CoreSchedule { CoreSchedule(night:night,day:day) }
    private var coreScheme:ColorScheme? {
        switch appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        case .scheduled: return schedule.isDark(at:.now) ? .dark : .light
        }
    }
    private var timerID:String {
        guard scene == .active, appearance == .scheduled, model.chatFocus == nil else { return "" }
        return "\(night)-\(day)-\(clockRevision)"
    }
    @AppStorage("station.messageMode") private var prefersChat=false
    @State private var modeHintSeen=false
    @State private var markFrames = [Bool:CGRect]()
    @State private var passageOrigin = CGRect.zero
    @State private var passage: Date?
    private func flipMode() {
        modeHintSeen=true
        if !reduce, let frame = markFrames[model.chatFocus != nil], !frame.isEmpty {
            passageOrigin = frame
            passage = Date()
        }
        prefersChat = model.chatFocus == nil
        if prefersChat { model.enterChat() } else { model.chatFocus=nil }
    }

    @State private var searchFromWidget = false
    private func openShortcut(_ shortcut: StationShortcut) {
        guard model.account != nil, !model.sending, !voice.recording, !voice.preparing,
              !holding, !attachmentSheet, !confirmSky, !membershipPrompt, !settingsSheet,
              !pairingSheet, !watchSheet, !historySheet else { return }
        if shortcut == .scanner {
            windowSheet = false
            pairDestination = .scanner
            return
        }
        if shortcut == .membership {
            guard !windowSheet else { return }
            startInMembership = true
            settingsSheet = true
            return
        }
        if shortcut == .devices || model.pairing == nil {
            windowSheet = false
            pairDestination = .devices
            return
        }
        switch shortcut {
        case .search:
            windowSheet = false
            searchFromWidget = true
            if model.chatFocus == nil { model.enterChat() }
        case .canvas:
            if model.chatFocus == nil { model.enterChat() }
        case .windows:
            model.chatFocus = nil
            if !windowSheet { openWindowPicker() }
        case .history:
            windowSheet = false
            historySheet = true
        case .devices, .membership, .scanner: break
        }
    }

    @Environment(\.locale) private var locale
    @StateObject private var model = PhoneModel()
    #if DEBUG && targetEnvironment(simulator)
    init() {}
    init(layoutFixture:PhoneModel, fullScreen:Bool=false, keys:Bool=false,more:Bool=false,confirm:Bool=false,reminderStore:UserDefaults = .standard) {
        self.reminderStore=reminderStore
        _fullscreen=State(initialValue:fullScreen)
        _fullscreenKeys=State(initialValue:keys)
        _fullscreenMore=State(initialValue:more)
        _confirmSky=State(initialValue:confirm)
        _watchLoaded=State(initialValue:layoutFixture.target?.watchHandle)
        _model=StateObject(wrappedValue:layoutFixture)
        layoutTest=true
    }
    private var layoutTest=false
    #else
    private let layoutTest=false
    #endif
    @StateObject private var speaker=DesktopSpeaker()
    @StateObject private var sky=SkyTalk()
    @State private var confirmSky=false
    @State private var consentMode:VoiceChoices.Selection?
    private func consentKey(_ pilot:Bool)->String {
        (pilot ? "voice.consented.v2.":"voice.consented.handsfree.v1.")+(model.pairing?.device?.uuidString ?? "")+(pilot ? ".pilot":".sky")
    }
    @State private var voiceAccess:Task<Bool,Never>?
    private func cancelVoicePicker(){
        voiceAccess?.cancel();voiceAccess=nil
        confirmSky=false
    }
    private func finishBadge(_ selection:VoiceChoices.Selection) {
        controlTick()
        guard let access=voiceAccess else {return}
        // The exit runs inside the existing picker interval, never before another wait.
        let deadline=ContinuousClock.now.advanced(by:.milliseconds(VoiceChoices.exitMilliseconds))
        let revision=model.attachmentRevision
        starWaveTask?.cancel()
        starWaveTask=Task { @MainActor in
            if !reduce {
                do {try await Task.sleep(until:deadline,clock:.continuous)} catch {return}
            }
            let allowed=await access.value
            guard !Task.isCancelled,confirmSky else {return}
            voiceAccess=nil
            guard allowed,scene == .active,model.attachmentRevision==revision,model.target?.isDisplay==true else {
                confirmSky=false
                return
            }
            selectVoice(selection)
        }
    }
    private func selectVoice(_ selection:VoiceChoices.Selection) {
        confirmSky=false
        if selection.pilot && windowsSky && model.snapshot?.remotePilot != true {
            announce("这台电脑未报告 Pilot 支持，请更新 Windows 端并重新连接。",kind:.notice)
            return
        }
        if UserDefaults.standard.bool(forKey:consentKey(selection.pilot)) {enterSky(selection)}
        else {consentMode=selection}
    }
    @State private var starBounds=CGRect.zero
    @State private var moreStarBounds=CGRect.zero
    @State private var choiceSource=CGRect.zero
    private func controlTick(){
        if snapHaptics {UIImpactFeedbackGenerator(style:.light).impactOccurred(intensity:0.65)}
    }
    @State private var starWaveTask:Task<Void,Never>?
    private func enterSky(_ selection:VoiceChoices.Selection,afterConsent:Bool=false) {
        starWaveTask?.cancel()
        let revision=model.attachmentRevision
        let device=model.pairing?.device
        starWaveTask=Task { @MainActor in
            // Allow the outgoing picker or first-use consent alert to finish dismissing.
            if !reduce && (afterConsent || selection.badge == nil) {
                do {try await Task.sleep(for:.milliseconds(300))} catch {return}
            }
            guard !Task.isCancelled,scene == .active,model.target?.isDisplay==true,
                  model.attachmentRevision==revision,model.pairing?.device==device else {return}
            let source=selection.waveSource(entry:starBounds)
            let cover=reduce || (fullscreen && selection.badge == nil) ? nil : windowWave.coverForStar(source)
            touchpad=false
            sky.windowsHost=windowsSky
            sky.liveModel=model
            sky.usageAccount=model.account
            sky.prepare(device,pilot:selection.pilot)
            guard let cover else {return}
            defer {cover.removeFromSuperview()}
            // Let SwiftUI lay out the destination behind the outgoing desktop.
            do {try await Task.sleep(for:.milliseconds(45))} catch {return}
            guard sky.enabled,!reduce,scene == .active,model.attachmentRevision==revision,
                  let win=windowWave.window,cover.window===win,cover.frame==win.bounds else {return}
            windowWave.play(preserveLiveVideo:true,source:source,starImage:cover.image)
        }
    }
    private func toggleSpeaker(){
        controlTick()
        speaker.toggle(model.pairing?.device) { message in announce(locale.interfaceText(message),kind:.notice) }
    }
    private var windowsSky:Bool {
        model.snapshot?.hostPlatform=="windows" && model.snapshot?.remoteMicrophone==true
    }
    private var voicePreviewRevision:Int? {
        guard !layoutTest,scene == .active,model.online,model.picture != nil,
              model.target?.isDisplay==true,model.snapshot?.hostPlatform=="macos" else {return nil}
        return model.attachmentRevision
    }
    private func primeVoiceChoice(){
        guard voicePreviewRevision != nil,!sky.enabled,model.recentVoiceChoice==nil else {return}
        Task { _=await model.voiceChoiceAvailable() }
    }
    private func toggleSky(){ requestVoiceMode() }
    private func requestVoiceMode(fromWatch requested: Bool? = nil){
        guard voiceAccess == nil, !checkingBenefit else {return}
        controlTick()
        choiceSource=fullscreen ? moreStarBounds:starBounds
        if sky.enabled {starWaveTask?.cancel();windowWave.clearStar();sky.exitMode();return}
        guard let account=model.account else {return}
        let revision=model.attachmentRevision
        let access=Task { @MainActor in
            var granted=false
            defer {if !granted && !Task.isCancelled {cancelVoicePicker()}}
            do {
                let response=try await account.post("commerce/status",timeout:6)
                let status=try JSONDecoder().decode(MembershipStatus.self,from:response)
                guard !Task.isCancelled,model.account?.token==account.token,
                      model.attachmentRevision==revision,scene == .active else {return false}
                if !status.requiresPro(.skydive) {granted=true;return true}
                confirmSky=false;promptStatus=status;membershipPrompt=true
            } catch {
                if !Task.isCancelled,model.attachmentRevision==revision {
                    confirmSky=false;announce(error.localizedDescription,kind:.notice)
                }
            }
            return false
        }
        voiceAccess=access
        if let requested {
            starWaveTask?.cancel()
            starWaveTask=Task { @MainActor in
                guard await access.value,!access.isCancelled,!Task.isCancelled else { return }
                defer { voiceAccess=nil }
                guard revision==model.attachmentRevision,scene == .active,model.account?.token==account.token,
                      !sky.enabled,!settingsSheet,!voice.recording,!voice.preparing,!holding,!phoneIME else {return}
                if requested && windowsSky && model.snapshot?.remotePilot != true {
                    announce("请更新 Windows 端以使用 Pilot。",kind:.notice)
                    return
                }
                if !requested && !windowsSky {
                    let available = await model.voiceChoiceAvailable()
                    guard !Task.isCancelled,revision==model.attachmentRevision,scene == .active else {return}
                    guard available else {announce("请先在电脑打开支持 SkyDive 的 ChatGPT 窗口。",kind:.notice);return}
                }
                // Always ask locally, even when this phone has previously granted consent.
                consentMode = .init(pilot:requested)
            }
            return
        }
        if windowsSky || model.recentVoiceChoice == true {confirmSky=true;return}
        starWaveTask?.cancel()
        starWaveTask=Task { @MainActor in
            let dual=await model.voiceChoiceAvailable()
            guard !Task.isCancelled,!access.isCancelled else {return}
            guard scene == .active,model.target?.isDisplay==true,revision==model.attachmentRevision,
                  model.account?.token==account.token,!sky.enabled else {cancelVoicePicker();return}
            if dual {confirmSky=true;return}
            guard await access.value,!Task.isCancelled,!access.isCancelled else {return}
            voiceAccess=nil
            guard revision==model.attachmentRevision,scene == .active,model.account?.token==account.token else {return}
            selectVoice(.init(pilot:true))
        }
    }
    private func pickFiles(){openBenefit(.files) { attachments.open(model); attachmentSheet = true }}
    private var speakerButton:some View {
        Button(action:toggleSpeaker) {
            Group {
                if speaker.enabled && !speaker.ready {ProgressView().controlSize(.small)}
                else {Image(systemName:speaker.enabled ? "speaker.wave.2.fill":"speaker.slash")
                    .font(.system(size:18,weight:.medium)).foregroundStyle(speaker.enabled ? Color.indigo:Color.primary)}
            }.frame(width:40,height:40).contentShape(Rectangle())
        }.buttonStyle(SettingsLikePress())
         .accessibilityLabel(locale.interfaceText(speaker.enabled ? "关闭电脑声音":"收听电脑声音"))
         .accessibilityIdentifier("desktop-audio")
         .disabled(voice.preparing || voice.recording || holding || sky.active || sky.connecting)
    }
    @ViewBuilder private var skyButton:some View {
        if model.target?.isDisplay==true && (model.snapshot?.hostPlatform=="macos" || windowsSky) {
            Button(action:toggleSky) {
                Group {
                    if (sky.enabled && !sky.pilot) { Image(systemName:"sparkles").font(.system(size:18,weight:.medium)) }
                    else { Image("PilotOutline").resizable().scaledToFit().frame(width:21,height:21) }
                }
                    .onGeometryChange(for:CGRect.self){$0.frame(in:.global)} action:{starBounds=$0}
                    .foregroundStyle(sky.enabled ? Color.indigo:Color.primary).frame(width:40,height:40)
            }.buttonStyle(SettingsLikePress(onPress:primeVoiceChoice)).disabled(voice.recording || voice.preparing || holding || phoneIME)
             .accessibilityLabel(sky.actionTitle)

        }
    }
    @ViewBuilder private func talkPad(_ orb:Bool)->some View {
        let live = sky.enabled && model.target?.isDisplay==true
        let entrance = AnyTransition.asymmetric(insertion:.opacity.combined(with:.scale(scale:0.97)),removal:.identity)
        ZStack {
            if live {
                SkyPad(mic:sky,model:model,orb:orb)
                    .transition(reduce ? .identity:entrance)
            } else {
                RadioControl(model:model,voice:voice,enter:$enter,holding:$holding,cancelled:$cancellingVoice,sendingPulse:$sendingPulse,orb:orb) { showEditor(fromBubble:false) }
                    .transition(reduce ? .identity:entrance)
            }
        }.animation(reduce ? nil:.easeOut(duration:0.2),value:live)
    }
    @StateObject private var attachments = PhoneAttachments()
    @State private var attachmentSheet = false
    @State private var membershipPrompt = false
    @State private var promptStatus: MembershipStatus?
    @State private var checkingBenefit = false

    private func openBenefit(_ feature: MembershipStatus.Feature, open: @escaping () -> Void) {
        guard !checkingBenefit, let account = model.account else { return }
        let revision=model.attachmentRevision
        checkingBenefit = true
        Task { @MainActor in
            defer { checkingBenefit = false }
            do {
                let response = try await account.post("commerce/status", timeout: 6)
                let status = try JSONDecoder().decode(MembershipStatus.self, from: response)
                guard model.account?.token == account.token, model.attachmentRevision == revision else { return }
                if feature == .reminders { reminderLimits=status.TaskDaily ?? [:];reminderLeft=status.TaskRemaining ?? [:] }
                if feature == .files { attachments.remaining=status.FileUploadRemaining ?? -1 }
                if status.requiresPro(feature) {
                    promptStatus=status
                    membershipPrompt = true
                } else { open() }
            } catch { announce(error.localizedDescription, kind: .notice) }
        }
    }
    @StateObject private var voice = Voice()
    @State private var pairDestination: PairDestination?
    @State private var boundDeviceForPicker: String?
    private var pairingSheet: Bool { pairDestination != nil }
    @State private var historySheet = false
    @State private var settingsSheet = false
    @State private var startInMembership = false
    @AppStorage("PulseLink.WindowFraction") private var windowFraction = 0.0
    @State private var padHeight: CGFloat = 300
    @State private var manualFraction: Double?
    private var allowHardware:Bool {
        !windowSheet && !settingsSheet && !historySheet && !pairingSheet && !phoneIME && !editor &&
        !watchSheet && !attachmentSheet && !fullscreenMore && !confirmSky && !membershipPrompt && !confirmFullscreen && !model.sending && (!fullscreen || fullscreenInput)
    }
    private var tablet:Bool { UIDevice.current.userInterfaceIdiom == .pad }
    @State private var toolsExpanded = true
    @State private var toolRevision = 0
    @State private var companion:WindowTarget?
    @State private var portraitPadHidden = false
    @State private var landscapePad = false
    @State private var outerDisplay = false
    @State private var partiallyOpen = false
    @State private var fullyOpen = false
    @AppStorage("preferManualInput") private var preferManualInput = false
    @State private var confirmFullscreen = false
    @AppStorage("fullscreen.direct") private var directTouch=false
    @AppStorage("preview.loupe") private var useLoupe=false
    @AppStorage("fullscreenLandscape") private var fullscreenLandscape = true
    @State private var fullscreen = false
    @State private var fullscreenKeys = false
    @State private var touchpad = false
    @State private var phoneIME=false
    @ObservedObject private var relayIdle = RelayIdle.shared
    @State private var pathEpoch = 0
    @State private var waitingForForeground = false
    @AppStorage(ConnectionPreference.key) private var connectionPreference = ConnectionPreference.auto
    @AppStorage(RemoteQuality.key) private var videoQuality = RemoteQuality.auto
    @State private var duoPinch=DesktopCanvas.PreviewPinch()
    @State private var snapped=false
    @State private var imeReturnHeight:CGFloat?
    @State private var imeDeckHeight:CGFloat?
    @State private var duoRestingSize=DuoHeights()
    @StateObject private var viewport=InputViewport()
    @State private var imeExpanded=false
    @State private var headerHeight:CGFloat=0
    @AppStorage("stationHaptics") private var snapHaptics=true
    @State private var dragStart: Double?
    @State private var enter = true
    @State private var holding = false
    @State private var cancellingVoice = false
    @State private var sendingPulse = false
    private struct DraftFrame:Equatable {
        let delivery:Int
        let text:String
        let visible:Bool
    }
    @State private var sentBubble:(text:String,start:Date)?
    @State private var editor = false
    @State private var feedback: String?
    private enum FeedbackKind { case history, delivery, notice, obstruction, pilot }
    @State private var feedbackKind: FeedbackKind = .history
    @State private var feedbackID = UUID()
    @AppStorage("sendMotion") private var sendMotion = true
    @State private var fromBalloon = false
    @Namespace private var draftAnimation
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) var scene
    private var canControl: Bool { model.online && model.snapshot?.inputEnabled == true && !model.sending }
    @ObservedObject private var pushRegistration = WatchNotifications.registration
    @ObservedObject private var watchRoute=WatchRoute.shared
    private var reminderStore=UserDefaults.standard
    @State private var watchSheet=false
    @State private var showingReminderTip=false
    @State private var reminderLimits=[String:Int]()
    @State private var reminderLeft=[String:Int]()
    @State private var watchPrefs = Set<String>()
    @State private var watchLoaded: String?
    @State private var watchBusy=false
    @State private var watchStatus=""
    @ObservedObject private var watchDirectory=WatchIsland.directory
    @AppStorage("watchIsland") private var watchIsland = true
    private var islandIdentity:String {
        [model.historyAccount ?? "",model.computers.map(\.id).sorted().joined(),String(watchIsland),locale.identifier,String(scene == .active)].joined(separator:"|")
    }
    private var watchDevice:String{model.pairing?.device?.uuidString.lowercased() ?? ""}
    private var watchTask:String?{if let h=model.target?.watchHandle{return h};guard let title=model.target?.title, let range=title.range(of:"Sharkode [a-f0-9]{32}",options:.regularExpression) else{return nil};return String(title[range].suffix(32))}
    private func watchRequest(_ op:String,_ extras:[String:Any]=[:])async throws->Data{
        guard let a=model.account,let t=watchTask,!watchDevice.isEmpty else{throw LinkError(locale.interfaceText("请重新选择任务窗口"))}
        return try await a.post("watch/"+watchDevice+"/"+t+"/"+op,data:JSONSerialization.data(withJSONObject:extras))
    }
    private func refreshWatch() async {
        let device=watchDevice, account=model.historyAccount
        let id=watchTask
        guard let id else {watchLoaded=nil;watchPrefs=[];return}
        let wasActive=watchDirectory.items.contains{$0.device==device && $0.task==id}
        do {
            let token = pushRegistration.token
            let fields = token.isEmpty ? [:] : ["token":token,"environment":WatchNotifications.environment]
            let data=try await watchRequest("status",fields)
            let flags=try JSONDecoder().decode([String:Bool].self,from:data)
            guard !Task.isCancelled, device==watchDevice,account==model.historyAccount,id==watchTask,!watchBusy else{return}
            let active=flags["active"]==true
            guard watchDirectory.removing.isEmpty,
                  wasActive==watchDirectory.items.contains(where:{$0.device==device && $0.task==id}) else{return}
            watchPrefs=active ? Set(["approval","input","failure","completed"].filter{flags[$0]==true}):[]
            watchLoaded=id;watchStatus=""
            if let account {
                WatchIsland.record(account, device, id, model.target, active)
            }
        }catch{if !Task.isCancelled && id==watchTask{watchStatus=error.localizedDescription}}
    }
    private func watchToggle(_ key:String,_ title:String)->some View{
        let quota=reminderLimits[key] ?? -1
        let suffix=quota<0 ? "" : quota==0 ? " · Pro 专享" : " · 今日剩余 "+String(reminderLeft[key] ?? quota)+"/"+String(quota)
        return Toggle(locale.interfaceText(title)+suffix,isOn:Binding(get:{watchPrefs.contains(key)},set:{on in
            guard !watchBusy,let id=watchTask,watchLoaded==id else{return}
            guard let account=model.historyAccount else{return}
            let device=watchDevice, target=model.target
            let previous=watchPrefs
            if on{watchPrefs.insert(key)}else{watchPrefs.remove(key)}
            let prefs=watchPrefs
            watchBusy=true;watchStatus=""
            Task{
                defer{watchBusy=false}
                do{
                    if prefs.isEmpty{_=try await watchRequest("cancel")}
                    else{
                        let token=try await WatchNotifications.token()
                        guard device==watchDevice,account==model.historyAccount,id==watchTask else{throw CancellationError()}
                        _=try await watchRequest("arm",["token":token,"window":model.target?.id ?? "","source":String((model.target?.app ?? "").prefix(40)),"environment":WatchNotifications.environment,"completed":prefs.contains("completed"),"muteApproval":!prefs.contains("approval"),"muteInput":!prefs.contains("input"),"muteFailure":!prefs.contains("failure")])
                    }
                    guard account==model.historyAccount else{return}
                    WatchIsland.record(account, device, id, target, !prefs.isEmpty)
                }catch{if id==watchTask{watchPrefs=previous;watchStatus=error.localizedDescription}}
            }
        })).disabled(watchBusy || watchLoaded != watchTask || (quota==0 && !watchPrefs.contains(key)))
    }
    @State private var windowSheet = false
    @Environment(\.verticalSizeClass) private var vertical
    @AppStorage("sharkAnimationEnabled") private var sharkAnimationEnabled = true
    private var swims: Bool { scene != .background }
    @State private var lastWindowWaveRevision:Int?
    @AppStorage("screenWaveEnabled") private var switchWaveEnabled = false
    @State private var hasViewedWindow = false
    @State private var glassTurn = 0
    @State private var windowWave = SweepAnchor()
    @State private var homeSettled = true
    @State private var homeInteractive = true
    private var pinned: Bool { model.target?.isDisplay == false }
    @State private var accessRevision=0
    @State private var checkingAccess=false
    @State private var accessError=""
    var body: some View {
        Group {
            if model.account != nil, let notice=model.suspension {
                ScrollView {
                    VStack(spacing:20) {
                        Image(systemName:"lock.circle.fill").font(.system(size:56))
                        Text("账号已停用").font(.title.bold())
                        Text(notice.reason ?? "此账号目前无法使用 Sharkode。如有疑问，请联系支持。")
                        if let until=notice.until, until>0 {
                            Text("预计恢复时间 " + Date(timeIntervalSince1970:Double(until)).formatted()).foregroundStyle(.secondary)
                        }
                        Button(checkingAccess ? "正在检查…" : "重新检查") {accessRevision += 1}
                            .buttonStyle(.borderedProminent).disabled(checkingAccess)
                        Link("联系支持",destination:URL(string:"https://gateway.example.invalid/support/")!)
                        Button("退出登录"){model.signOut()}
                        Text(accessError).font(.footnote).foregroundStyle(.secondary)
                    }.multilineTextAlignment(.center).frame(maxWidth:420).padding(32).padding(.top,72).frame(maxWidth:.infinity)
                }.preferredColorScheme(coreScheme)
                .onAppear {cancelVoicePicker();sky.detach();speaker.stop();voice.stop();fullscreen=false;windowSheet=false;companion=nil}
            } else { desktopContent }
        }.task(id: "\(scene == .active)-\(model.account?.token ?? "")-\(accessRevision)") {
            guard scene == .active, !layoutTest, let account=model.account else {return}
            while !Task.isCancelled {
                checkingAccess=true
                accessError=""
                do {
                    try await model.refreshAccess(account)
                    if model.suspension != nil { accessError="账号仍处于停用状态" }
                } catch {
                    guard !Task.isCancelled else {return}
                    accessError=error.localizedDescription
                }
                checkingAccess=false
                do {try await Task.sleep(nanoseconds:60_000_000_000)} catch {return}
            }
        }
    }
    private var desktopContent: some View {
        ZStack {
            Station.paper.ignoresSafeArea()
            if model.account == nil && !layoutTest {
                homeSharks
                AccountEntry { user in
                    hasViewedWindow = false
                    lastWindowWaveRevision = nil
                    homeSettled = reduce
                    homeInteractive = reduce
                    windowWave.prepare()
                    model.signedIn(user)
                    beginWindowWave()
                }
            } else {
                GeometryReader { bounds in
                    let seated = partiallyOpen
                    let pad = tablet && bounds.size.width >= 560
                    let wide = pad || fullyOpen || seated
                    let landscape = (pad || fullyOpen) && bounds.size.width > bounds.size.height
                    let portrait = fullyOpen && !landscape
                    let nativeBar = !pad && !fullscreen && (outerDisplay || landscape)
                    NavigationStack {
                        WorkspaceLayer { AnyView(workspace(padExtension:fullscreen && directTouch ? bounds.safeAreaInsets.leading : 0,safeBottom:bounds.safeAreaInsets.bottom, seated:seated && !fullscreen, wide:wide || fullscreen, landscape:landscape || fullscreen)) }
                            // Extend the pad through the leading inset, keeping its legend and video clear.
                            .ignoresSafeArea(.container,edges:fullscreen ? (directTouch ? [.vertical,.leading] : .all) : [])
                            .safeAreaInset(edge:.top,spacing:0) {
                                if pad && !fullscreen && !landscape && !phoneIME { tabletBar(width:bounds.size.width,collapsible:false).disabled(windowSheet) }
                            }
                            .overlay(alignment:.top) {
                                if pad && !fullscreen && landscape && !phoneIME && !windowSheet { tabletBar(width:bounds.size.width,collapsible:model.picture != nil) }
                            }
                            .statusBarHidden(fullscreen)
                            .persistentSystemOverlays(fullscreen ? .hidden : .automatic)
                            .background {
                                if fullscreen && directTouch {
                                    Color.black.ignoresSafeArea()
                                } else {
                                    Station.paper.ignoresSafeArea()
                                    homeSharks
                                }
                            }
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar(nativeBar ? .visible : .hidden, for:.navigationBar)
                            .toolbar { if nativeBar { duoToolbar(landscape:landscape) } }
                    }
                        .overlay {
                            if !fullscreen && (portrait || seated) {
                                if #available(iOS 27.1, *) {
                                    GeometryReader { bar in
                                        let slot = portraitToolbarSlot(bar, topInset:bounds.safeAreaInsets.top)
                                        HStack(spacing:0) {
                                            coreModeMark(compact:true)
                                            ScrollView(.horizontal) {
                                                Group(subviews: duoTopActions) { actions in
                                                    let cellWidth = max(44, (slot.width - 44) / CGFloat(max(1, actions.count)))
                                                    HStack(spacing:0) {
                                                        ForEach(actions) { action in
                                                            action.frame(width:cellWidth)
                                                        }
                                                    }
                                                }.font(.system(size:22,weight:.medium))
                                            }.scrollIndicators(.hidden)
                                        }.buttonStyle(.plain)
                                            .frame(width:slot.width,height:44)
                                            .position(x:slot.midX,y:slot.midY)
                                    }.ignoresSafeArea(.container,edges:.top)
                                }
                            }
                        }
                        .overlay {
                            if fullscreen && !phoneIME {
                                fullscreenControls(safe:bounds.safeAreaInsets)
                                    .ignoresSafeArea(.container)
                            }
                        }
                }.modifier(RemoteHingeObserver(closed:$outerDisplay, partial:$partiallyOpen, full:$fullyOpen))
                    .allowsHitTesting(homeInteractive).accessibilityHidden(!homeInteractive)
                    .task {
                        guard !homeSettled else { return }
                        do { try await Task.sleep(for:.milliseconds(24)) } catch { return }
                        withAnimation(.spring(duration:0.55,bounce:0.08), completionCriteria:.removed) {
                            homeSettled = true
                        } completion: { homeInteractive = true }
                    }
            }
        }
        .allowsHitTesting(!confirmSky).accessibilityHidden(confirmSky)
        .overlay {
            if confirmSky {
                VoiceChoices(source:choiceSource,select:finishBadge,cancel:cancelVoicePicker)
                    .transition(.asymmetric(insertion:.identity,removal:.opacity))
            }
        }.animation(reduce ? nil:.easeOut(duration:0.16),value:confirmSky)
        .alert(consentMode?.pilot == true ? "使用 Sharkode Pilot":"使用 Skydive",isPresented:Binding(get:{consentMode != nil},set:{if !$0 {consentMode=nil}}),presenting:consentMode){selection in
            Button("同意并继续"){
                UserDefaults.standard.set(true,forKey:consentKey(selection.pilot))
                enterSky(selection,afterConsent:true)
            }
            Button("取消",role:.cancel){}
        } message:{selection in
            Text(selection.pilot ? "普通模式按住说话，松手执行。实时模式会另行确认免提。电脑将向模型提供指令和电脑画面，可能产生费用。":"进入 SkyDive 后持续把麦克风声音传到电脑，使用该输入设备的应用也能听到。短暂断线恢复后自动继续，轻点底部光球或切到后台结束。")
        }
        .alert("开启 Pilot 免提？",isPresented:$sky.confirmHandsFree){
            Button("开启并记住"){sky.acceptHandsFree()}
            Button("取消",role:.cancel){sky.exitMode()}
        } message:{
            Text("电脑已选择实时交互模式。以后进入此模式将持续把语音和电脑画面（可包含整块主屏幕、其他应用和通知）传给电脑上配置的实时服务，可能产生费用。周围说话也可能触发操作。短暂断线会暂停采音，连接恢复后自动继续。轻点光球、锁屏或切到后台即可退出。")
        }
        .alert(sky.pilot ? "配置 Sharkode Pilot":"配置 Skydive",isPresented:Binding(get:{sky.setup != nil},set:{if !$0 {sky.setup=nil}})){
            if !sky.pilot {
                Button("在电脑上开始配置"){sky.requestSkySetup(model.pairing?.device)}
            }
            Button("重新检测"){sky.setup=nil;sky.prepare(model.pairing?.device,pilot:sky.pilot)}
            Button("稍后",role:.cancel){sky.setup=nil}
        } message:{ Text(sky.setup ?? "") }
        .modifier(SharkSweep(turn:glassTurn, required:true, preserveLiveVideo:model.target != nil, sharedAnchor:windowWave))
        .onChange(of:model.picture != nil && !model.switchingPreview ? model.target?.id : nil) { _, target in
            if target != nil && !pickerPresented { presentWindowWaveOnce() }
        }
        .onChange(of:scene) { old, state in if old == .background { modeHintSeen=false } }
        .task(id:islandIdentity) {
            guard scene == .active || model.account == nil else {return}
            await WatchIsland.sync(model, enabled:watchIsland, language:locale.identifier)
        }
        .background(FullScreenRotation(enabled:fullscreen && fullscreenLandscape))
        .modifier(ModeTipLayer(target:.canvas,seen:$modeHintSeen))
        .allowsHitTesting(model.chatFocus == nil).accessibilityHidden(model.chatFocus != nil)
        .overlay {
            if let focus=model.chatFocus {
                AgentConversation(model:model,duoOpen:fullyOpen,focus:focus.isEmpty ? nil : focus, entering:passage != nil,searchFromWidget:$searchFromWidget,fallback:{flipMode();openWindowPicker()},close:flipMode).environment(\.chatTipSeen,$modeHintSeen).id(watchDevice+focus)
            }
        }
        .onPreferenceChange(ModeMarkFrames.self) { markFrames = $0 }
        .environment(\.movingMark,passage != nil)
        .overlay {
            if let start=passage {
                LogoPassage(start:start,canvas:model.chatFocus != nil,origin:passageOrigin,destination:markFrames[model.chatFocus != nil]).ignoresSafeArea().contentShape(Rectangle()).accessibilityHidden(true)
                    .task(id:start){do{try await Task.sleep(for:.milliseconds(1610));passage=nil}catch{}}
            }
        }
        .onChange(of:watchDevice,initial:true){_,device in
            if !device.isEmpty && prefersChat && model.chatFocus == nil {model.enterChat()}
        }
        .onChange(of:model.chatFocus){_,value in
            if value != nil {windowSheet=false;companion=nil;sky.detach();speaker.stop();voice.stop();fullscreen=false} else if scene == .active {model.resumePrivacy()}
        }
        .modifier(PhoneAnnouncementBanner(quiet: fullscreen || holding || voice.recording || voice.preparing || touchpad || editor || historySheet || settingsSheet || windowSheet || pairingSheet || model.sending))
        .onReceive(NotificationCenter.default.publisher(for:ASAuthorizationAppleIDProvider.credentialRevokedNotification)){ _ in
            if model.account?.loginMethod=="apple"{model.signOut()}
        }.task(id:model.historyAccount) {
            if let account=model.account { await StoreDelivery.observe(account:account) }
        }.task(id: scene == .active ? model.historyAccount : nil) {
            guard scene == .active, model.account != nil else { return }
            while !Task.isCancelled {
                await model.syncRevocations()
                if let a=model.account, model.picture != nil, model.target != nil, !model.switchingPreview, model.networkNote.isEmpty, !watchDevice.isEmpty, scene == .active {
                    await FriendPage.pulse(a,device:watchDevice)
                }
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
            }
        }.onOpenURL { url in
            if let shortcut = StationShortcut(url: url) { openShortcut(shortcut); return }
            if (try? Pairing(link: url.absoluteString)) != nil { pairDestination = .link(url.absoluteString) }
        }.preferredColorScheme(model.chatFocus == nil ? coreScheme : .dark)
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.significantTimeChangeNotification)) { _ in
            clockRevision &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for:.NSSystemTimeZoneDidChange)) { _ in
            clockRevision &+= 1
        }
        .task(id:timerID) {
            guard !timerID.isEmpty, let next = schedule.nextChange(after:.now) else { return }
            do { try await Task.sleep(for:.seconds(max(0.05,next.timeIntervalSinceNow))) } catch { return }
            clockRevision &+= 1
        }
    }
    @ViewBuilder private var homeSharks: some View {
        if (model.target == nil || model.picture == nil) && sharkAnimationEnabled {
            GeometryReader { bounds in
                let guest = model.account == nil
                let height = bounds.size.height * (vertical == .compact ? 0.50 : 0.60)
                // Keep the school in one live view. Its soft mask must not cut
                // the grid off where the home actions used to be.
                let connecting = model.target != nil && model.picture == nil
                PreviewGrid()
                    .ignoresSafeArea(.container)
                    .mask {
                        LinearGradient(stops: [
                            .init(color:.clear,location:0),
                            .init(color:.black,location:0.22),
                            .init(color:.black,location:0.60),
                            .init(color:.clear,location:1)
                        ],startPoint:.top,endPoint:.bottom)
                        .ignoresSafeArea(.container)
                    }
                    .opacity(connecting ? 1 : 0.78)
                    .animation(reduce ? nil : .easeInOut(duration:0.32),value:connecting)
                SharkWater(active: swims, swimIn: true, nativeGrid:true)
                    .frame(width: bounds.size.width, height: height)
                    .mask {
                        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color:.black,location:0.06),
                                               .init(color:.black,location:0.82), .init(color:.clear,location:1)],
                                       startPoint:.top,endPoint:.bottom)
                    }
                    .mask {
                        let edge = min(0.1, 32 / max(1, bounds.size.width))
                        LinearGradient(stops: [.init(color:.clear,location:0), .init(color:.black,location:edge),
                                               .init(color:.black,location:1-edge), .init(color:.clear,location:1)],
                                       startPoint:.leading,endPoint:.trailing)
                    }
                    .offset(y: connecting ? (bounds.size.height-height)/2 : bounds.size.height * (guest ? 0.16 : 0.11))
                    .animation(reduce ? nil : .easeInOut(duration:0.42), value:connecting)
                    .animation(reduce ? nil : .spring(duration:0.62,bounce:0.04), value:guest)
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
    private var scanButton: some View { scannerAction(size:21) }
    private func scannerAction(size:CGFloat) -> some View {
        Button { pairDestination = .scanner } label: {
            Image(systemName:"qrcode.viewfinder").font(.system(size:size,weight:.medium)).frame(width:44,height:44)
        }.buttonStyle(.plain).accessibilityLabel(locale.interfaceText("扫描二维码"))
    }
    private var inputModeAnimation: Animation? { reduce ? nil : .spring(duration:0.42,bounce:0.04) }
    private func coreModeMark(compact:Bool) -> some View {
        ModeMark(chat:false, compact:compact, action:flipMode)
            .disabled(model.sending || model.pairing == nil || holding || voice.recording || passage != nil)
            .modifier(ModeTip(eligible:model.pairing != nil && model.chatFocus == nil && !prefersChat && !settingsSheet && !windowSheet && !pairingSheet))
    }
    private var headerActions: some View {
        HStack(spacing:0) { headerButtons }
    }
    @ViewBuilder private var headerButtons: some View {
            if model.snapshot?.supportsPointerPad == true && model.picture != nil {
                Button { withAnimation(inputModeAnimation){ manualFraction=nil; touchpad.toggle() } } label:{
                    NotebookInputIcon(active:touchpad).frame(width:44,height:44)
                }.accessibilityLabel("手动控制").disabled(holding || voice.recording)
            }
            auxiliaryButtons
    }
    @ViewBuilder private func tabletActions(collapsible:Bool) -> some View {
        HStack(spacing:2) {
            if collapsible {
                duoSelectors
                auxiliaryActions(portraitStrip:true)
                duoAttachments
            } else { duoTopActions }
        }.fixedSize(horizontal:true,vertical:false)
    }
    private func tabletBar(width:CGFloat,collapsible:Bool) -> some View {
        HStack(spacing:2) {
            coreModeMark(compact:collapsible || width < 760)
            if !collapsible || toolsExpanded {
                ViewThatFits(in:.horizontal) {
                    tabletActions(collapsible:collapsible)
                    ScrollView(.horizontal) {
                        tabletActions(collapsible:collapsible)
                    }.scrollIndicators(.hidden).frame(height:44)
                }
            }
            if collapsible {
                Button {
                    withAnimation(inputModeAnimation) { toolsExpanded.toggle() }
                } label:{
                    Image(systemName:toolsExpanded ? "chevron.up":"ellipsis")
                        .frame(width:44,height:44).contentShape(Rectangle())
                }.accessibilityLabel(toolsExpanded ? "收起工具栏":"展开工具栏")
            }
        }
        .font(.system(size:21,weight:.medium)).buttonStyle(.plain)
        .padding(.horizontal,6).padding(.vertical,2)
        .background(.regularMaterial,in:Capsule())
        .shadow(color:.black.opacity(0.12),radius:10,y:3)
        .padding(.vertical,6)
        .simultaneousGesture(TapGesture().onEnded {toolRevision += 1})
        .task(id:"\(collapsible)-\(toolsExpanded)-\(toolRevision)-\(model.target?.id ?? "")-\(windowSheet)-\(showingReminderTip)") {
            guard collapsible,toolsExpanded,!windowSheet,!showingReminderTip,!UIAccessibility.isVoiceOverRunning else{return}
            do {try await Task.sleep(for:.seconds(5))} catch {return}
            withAnimation(inputModeAnimation) { toolsExpanded=false }
        }
    }
    private var auxiliaryButtons: some View { auxiliaryActions(portraitStrip:false) }
    @ViewBuilder private func auxiliaryActions(portraitStrip:Bool) -> some View {
            Button { historySheet = true } label: {
                Image(systemName:"clock.arrow.circlepath").font(.system(size:portraitStrip ? 22 : 20,weight:portraitStrip ? .medium : .regular)).frame(width:44,height:44)
            }.buttonStyle(.plain).accessibilityLabel(locale.interfaceText("指令记录")).accessibilityIdentifier("history").disabled(model.sending)
            scannerAction(size:portraitStrip ? 22 : 21)
            Button { settingsSheet = true } label: {
                Image(systemName:"gearshape").font(.system(size:portraitStrip ? 22 : 20,weight:portraitStrip ? .medium : .regular)).frame(width:44,height:44)
            }.buttonStyle(.plain).accessibilityLabel(locale.interfaceText("设置")).accessibilityIdentifier("settings")
    }
    private func openIME(video:CGFloat,deck:CGFloat) {
        guard !phoneIME, video>0, deck>0 else {return}
        imeReturnHeight=video
        imeDeckHeight=deck
        phoneIME=true
    }
    private var duoPhoneInput: some View {
        Button {
            openIME(video:duoRestingSize.video,deck:duoRestingSize.deck)
        } label:{
            Image(systemName:tablet ? "ipad":"iphone").frame(width:44,height:44).contentShape(Rectangle())
        }.accessibilityLabel(tablet ? "iPad 输入法":"手机输入法")
         .disabled(phoneIME || holding || voice.recording || model.switchingPreview)
    }
    @ViewBuilder private var duoTopActions: some View {
        duoSelectors
        if model.picture != nil && model.snapshot?.supportsPointerPad == true {
            Button { withAnimation(inputModeAnimation) { portraitPadHidden.toggle() } } label:{
                Image(systemName:portraitPadHidden ? "keyboard" : "keyboard.fill").frame(width:44,height:44)
            }.accessibilityLabel("手动控制")
        }
        if model.picture != nil && model.snapshot?.supportsPointerPad == true && !portraitPadHidden { duoPhoneInput }
        auxiliaryActions(portraitStrip:true)
        duoAttachments
    }
    @ViewBuilder private var duoSelectors: some View {
        if model.pairing != nil {
            Button { openWindowPicker() } label:{Image(systemName:"macwindow").frame(width:44,height:44)}.accessibilityLabel("选择窗口")
        }
        Button { pairDestination = .devices } label:{Image(systemName:"laptopcomputer").frame(width:44,height:44)}.accessibilityLabel("设备配对")
    }
    @ViewBuilder private var duoAttachments: some View {
        if model.picture != nil && watchTask != nil { reminderButton }
        if model.picture != nil && model.target != nil { attachmentButton; fullscreenButton; if !tablet {speakerButton}; skyButton }
    }
    @available(iOS 27.1, *)
    private func portraitToolbarSlot(_ geo: GeometryProxy, topInset: CGFloat) -> CGRect {
        // Leave room for the clock and connectivity indicators even when the
        // system reports only the camera as an occlusion.
        let margin = min(100, geo.size.width * 0.22)
        // The Duo status indicators sit above the bottom edge of the safe area.
        let band = CGRect(x:margin,y:max(0,topInset-56),width:max(1,geo.size.width-2*margin),height:44)
        var start = band.minX
        var largest = CGRect.zero
        for region in geo.reservedRegions(kind:.occlusion).map(\.frame).sorted(by:{ $0.minX < $1.minX }) where region.intersects(band) {
            let width = max(0,region.minX-start-4)
            if width > largest.width { largest=CGRect(x:start,y:band.minY,width:width,height:44) }
            start=max(start,region.maxX+4)
        }
        let remaining = max(0,band.maxX-start)
        if remaining > largest.width { return CGRect(x:start,y:band.minY,width:remaining,height:44) }
        return largest
    }

    @ToolbarContentBuilder
    private func duoToolbar(landscape: Bool) -> some ToolbarContent {
        ToolbarItem(placement:.topBarLeading) { coreModeMark(compact:true) }
        if model.pairing != nil {
            ToolbarItem(placement:.topBarTrailing) {
                Button { openWindowPicker() } label:{ Label("选择窗口",systemImage:"macwindow") }
            }
        }
        ToolbarItem(placement:.topBarTrailing) {
            Button { pairDestination = .devices } label:{ Label("设备配对",systemImage:"laptopcomputer") }
        }
        if !landscape && model.snapshot?.supportsPointerPad == true && model.picture != nil {
            ToolbarItem(placement:.topBarTrailing) {
                Button { withAnimation(inputModeAnimation) { manualFraction=nil;touchpad.toggle() } } label:{ Label("手动控制",systemImage:"keyboard") }
                    .disabled(holding || voice.recording)
            }
        }
        ToolbarItem(placement:.topBarTrailing) {
            Button { historySheet=true } label:{ Label("指令记录",systemImage:"clock.arrow.circlepath") }.disabled(model.sending)
        }
        ToolbarItem(placement:.topBarTrailing) {
            Button { pairDestination = .scanner } label:{ Label("扫描二维码",systemImage:"qrcode.viewfinder") }
        }
        ToolbarItem(placement:.topBarTrailing) {
            Button { settingsSheet=true } label:{ Label("设置",systemImage:"gearshape") }
        }
        if model.picture != nil && watchTask != nil {
            ToolbarItem(placement:.bottomBar) { reminderButton }
        }
        if model.picture != nil && model.target != nil {
            ToolbarItem(placement:.bottomBar) { attachmentButton }
            ToolbarItem(placement:.bottomBar) { fullscreenButton }
            if landscape { ToolbarItem(placement:.bottomBar) { speakerButton } }
            if model.target?.isDisplay == true { ToolbarItem(placement:.bottomBar) { skyButton } }
        }
    }
    @ViewBuilder private var reminderButton: some View {
        if let task=watchTask {
            let available = watchLoaded==task && model.online && !model.switchingPreview && !pickerPresented &&
                scene == .active && allowHardware && !checkingBenefit && !holding && !voice.recording && !voice.preparing
            ReminderBell(defaults:reminderStore,account:model.historyAccount ?? "",active:watchDirectory.owner==model.historyAccount && watchDirectory.items.contains{$0.task==task && $0.device==watchDevice},
                         available:available && watchDirectory.removing.isEmpty,
                         showingTip:$showingReminderTip) {
                guard task==watchTask else {return}
                openBenefit(.reminders) {watchStatus="";watchSheet=true}
            }.id("\(watchDevice)/\(task)")
        }
    }
    private var attachmentButton: some View {
        Button(action:pickFiles) {
            if attachments.uploading {
                Image(systemName:"arrow.up.circle").font(.system(size:19,weight:.medium))
                    .frame(width:44,height:40).contentShape(Rectangle())
            } else {
                DesktopActionIcon(kind:.addFile)
            }
        }.buttonStyle(SettingsLikePress()).accessibilityLabel(locale.interfaceText("添加附件"))
    }
    private var canEnterFullscreen:Bool {
        model.target != nil && model.picture != nil && model.online &&
        !model.switchingPreview && !holding && !voice.recording && !voice.preparing && !phoneIME
    }

    @ViewBuilder private var fullscreenButton:some View {
        if model.target != nil {
            Button {
                openBenefit(.fullscreen) {
                    guard canEnterFullscreen else { return }
                    if fullscreenLandscape { enterFullscreen() }
                    else { confirmFullscreen=true }
                }
            } label: {
                DesktopActionIcon(kind:.expand)
            }.buttonStyle(SettingsLikePress()).disabled(!canEnterFullscreen)
             .accessibilityLabel(locale.interfaceText("全屏查看")).accessibilityIdentifier("display-fullscreen")
        }
    }

    private func enterFullscreen() {
        guard canEnterFullscreen else { return }
        withAnimation(inputModeAnimation) { fullscreenKeys=false; fullscreen=true }
    }

    private func exitFullscreen() {
        // UIKit animates the orientation change. Do not simultaneously
        // animate a clipped keyboard in the outgoing landscape bounds.
        var tx = Transaction(animation:nil)
        tx.disablesAnimations = true
        withTransaction(tx) {
            fullscreenKeys=false; fullscreenMore=false; fullscreen=false
            if !phoneIME {imeReturnHeight=nil; imeDeckHeight=nil}
        }
    }

    private var fullscreenInput:Bool {
        model.picture != nil && model.online && !model.switchingPreview &&
        model.snapshot?.supportsPointerPad == true && model.snapshot?.inputEnabled == true
    }
    @AppStorage("fullscreen.dock.x") private var dockX = 1.0
    @AppStorage("fullscreen.dock.y") private var dockY = 1.0
    @AppStorage("fullscreen.dock.fullWidth") private var movedDock=false
    @State private var dockEdge: DockEdge?
    @GestureState private var dockTranslation = CGSize.zero

    private var reviewVisible:Bool {
        !sky.enabled && (holding || voice.recording || voice.preparing || !model.draft.isEmpty)
    }

    @State private var inspectNext=false
    @State private var fullscreenMore=false
    @ScaledMetric(relativeTo:.body) private var moreRowHeight:CGFloat=46

    private func showMore(_ show:Bool) {
        withAnimation(reduce ? nil : .easeOut(duration:0.14)) { fullscreenMore=show }
    }

    private func moreAction(_ title:String,icon:String,action:@escaping ()->Void)->some View {
        Button {
            showMore(false)
            action()
        } label:{
            HStack(spacing:12) {
                Group { if icon=="PilotMark" {Image("PilotMark").resizable().scaledToFit().frame(height:22)} else {Image(systemName:icon).font(.system(size:18,weight:.medium))} }.frame(width:24)
                    .onGeometryChange(for:CGRect.self){$0.frame(in:.global)} action:{ rect in
                        if icon=="PilotMark" || icon=="sparkles" {moreStarBounds=rect}
                    }
                Text(locale.interfaceText(title)).font(.body).lineLimit(2).minimumScaleFactor(0.8)
                Spacer(minLength:0)
            }.padding(.horizontal,14).frame(height:moreRowHeight).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func morePanel(size:CGSize,dock:CGRect)->some View {
        let showVoiceMode = model.target?.isDisplay == true && (model.snapshot?.hostPlatform == "macos" || windowsSky)
        let height=moreRowHeight*((showVoiceMode ? 5:4)+(useLoupe ? 1:0))+12
        let box=FloatingToolsLayout.panel(in:size,avoiding:dock,size:CGSize(width:260,height:height))
        let shape=RoundedRectangle(cornerRadius:22,style:.continuous)
        return ScrollView {
            VStack(spacing:0) {
                Picker(locale.interfaceText("画质偏好"),selection:$videoQuality) {
                    ForEach(RemoteQuality.allCases,id:\.self) { q in
                        Text(locale.interfaceText(q.title)).tag(q)
                    }
                }.pickerStyle(.segmented).padding(.horizontal,10).frame(height:moreRowHeight)
                .sensoryFeedback(.selection,trigger:videoQuality) { _,_ in snapHaptics }
                .accessibilityIdentifier("fullscreen-quality")
                moreAction(directTouch ? "切换为触摸板":"切换为直接触控",icon:directTouch ? "hand.draw":"hand.tap") {
                    inspectNext=false
                    directTouch.toggle()
                }.disabled(!fullscreenInput)
                if useLoupe {
                    moreAction(inspectNext ? "退出局部放大":"局部放大",icon:"plus.magnifyingglass") {
                        inspectNext.toggle()
                    }
                }
                moreAction("文件传输",icon:"paperclip",action:pickFiles)
                if showVoiceMode {
                    moreAction(sky.actionTitle,icon:(sky.enabled && !sky.pilot) ? "sparkles":"PilotMark",action:toggleSky)
                        .disabled(!fullscreenInput || checkingBenefit)
                        .accessibilityIdentifier("fullscreen-skydive")
                }
                moreAction(speaker.enabled ? "关闭电脑声音":"收听电脑声音",
                           icon:speaker.enabled ? "speaker.wave.2.fill":"speaker.slash",action:toggleSpeaker)
                    .accessibilityIdentifier("fullscreen-speaker")
            }.padding(.vertical,6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width:box.width,height:box.height)
        .clipShape(shape)
        .background {
            if solid {shape.fill(Station.paper)} else {shape.fill(.regularMaterial)}
        }
        .overlay {shape.strokeBorder(.white.opacity(0.32),lineWidth:0.7).allowsHitTesting(false)}
        .shadow(color:.black.opacity(0.18),radius:8,y:3)
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("fullscreen-actions")
        .accessibilityAction(.escape) {showMore(false)}
        .position(x:box.midX,y:box.midY)
    }

    static func virtualKeyboardTitle(_ locale:Locale) -> String {
        let title=locale.interfaceText("虚拟键盘短标题")
        return title == "虚拟键盘短标题" ? locale.interfaceText("虚拟键盘") : title
    }

    private func inputTool(virtual:Bool) -> some View {
        VStack(spacing:3) {
            Image(systemName:virtual ? "keyboard" : (tablet ? "ipad" : "iphone"))
                .font(.system(size:17,weight:.medium)).frame(height:21)
            Text(virtual ? Self.virtualKeyboardTitle(locale) : locale.interfaceText("输入法"))
                .font(.system(size:10,weight:.medium)).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(width:44,height:48).contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius:12).fill(Color.primary.opacity(virtual && fullscreenKeys ? 0.1:0)))
    }

    private func fullscreenControls(safe:EdgeInsets)->some View {
        GeometryReader { screen in
            let usable=CGSize(width:max(1,screen.size.width-safe.leading-safe.trailing),height:max(1,screen.size.height-safe.top-safe.bottom))
            let rail=directTouch ? DirectControlLayout.rail(usable):0
            let geo=CGRect(x:safe.leading+rail,y:safe.top,width:max(1,usable.width-2*rail),height:usable.height)
            // Only the accessory panels reserve the side rails. Drag in window coordinates.
            let travel=CGSize(width:screen.size.width,height:usable.height)
            let start=FloatingToolsLayout.startX(dockX,fullWidth:movedDock,area:geo,width:travel.width,controls:fullscreenInput)
            let rest=FloatingToolsLayout(bounds:travel,controls:fullscreenInput,x:start,y:dockY,translation:.zero)
            let startY=rest.restingY(sideInset:max(safe.leading,safe.trailing),bounds:travel)
            let layout=FloatingToolsLayout(bounds:travel,controls:fullscreenInput,x:start,y:startY,translation:dockTranslation)
            let bar=layout.dock.offsetBy(dx:0,dy:geo.minY)
            let dock=bar.offsetBy(dx:-geo.minX,dy:-geo.minY)
            let tab=dockEdge?.center(bar,screen.size,
                sideCutout:max(safe.leading,safe.trailing)>32,topCutout:safe.top>36)
            ZStack(alignment:.topLeading) {
            ZStack(alignment:.topLeading) {
                if fullscreenInput && fullscreenKeys {
                    DuoResizablePad(size:$floatingSize,avoiding:dock) {
                        GeometryReader { bounds in
                            ManualGlassPad(model:model,keyHeight:max(10,(bounds.size.height-32)/4.8))
                        }
                    }.transition(.opacity)
                } else if fullscreenInput && reviewVisible {
                    let box=FloatingToolsLayout.panel(in:geo.size,avoiding:dock,
                        size:CGSize(width:340,height:holding || voice.recording ? 94:146))
                    voiceReview.frame(width:box.width,height:box.height)
                        .position(x:box.midX,y:box.midY)
                        .transition(.opacity)
                }
            }
            .frame(width:geo.width,height:geo.height,alignment:.topLeading)
            .offset(x:geo.minX,y:geo.minY)
                HStack(spacing:2) {
                    VStack(spacing:3) {
                        ForEach(0..<3,id: \.self) { _ in
                            HStack(spacing:3) {
                                Circle().frame(width:4,height:4)
                                Circle().frame(width:4,height:4)
                            }
                        }
                    }.foregroundStyle(.primary.opacity(0.6))
                        .accessibilityElement(children:.ignore)
                        .frame(width:36,height:48).contentShape(Rectangle())
                        .accessibilityLabel(locale.interfaceText("移动工具栏"))
                        .accessibilityIdentifier("fullscreen-grip")
                        .gesture(DragGesture(minimumDistance:2,coordinateSpace:.global)
                            .updating($dockTranslation){value,drag,_ in drag=value.translation}
                            .onEnded{ value in
                                let end=FloatingToolsLayout(bounds:travel,controls:fullscreenInput,
                                    x:start,y:startY,translation:value.translation)
                                movedDock=true
                                dockX=end.fraction.x
                                dockY=end.restingY(sideInset:max(safe.leading,safe.trailing),bounds:travel)
                                if !holding && !voice.recording && !voice.preparing && !sky.active && !sky.connecting && !fullscreenKeys && !phoneIME && !reviewVisible {
                                    dockEdge=DockEdge.resolve(end.dock,travel,value.translation)
                                }
                            })
                    if fullscreenInput {
                        talkPad(true).frame(width:48,height:48)
                            .accessibilityIdentifier("fullscreen-voice")
                        Group {
                            Button {
                                if snapHaptics && !phoneIME { UISelectionFeedbackGenerator().selectionChanged() }
                                fullscreenKeys=false
                                openIME(video:geo.size.height,deck:geo.size.height)
                            } label: {
                                inputTool(virtual:false)
                            }.accessibilityLabel(locale.interfaceText(tablet ? "iPad 输入法":"手机输入法"))
                            .accessibilityIdentifier("fullscreen-ime")
                            Button {
                                if snapHaptics { UISelectionFeedbackGenerator().selectionChanged() }
                                phoneIME=false
                                withAnimation(inputModeAnimation) { fullscreenKeys.toggle() }
                            } label: {
                                inputTool(virtual:true)
                            }.accessibilityLabel(locale.interfaceText("虚拟键盘"))
                            .accessibilityIdentifier("fullscreen-keyboard")
                        }.disabled(holding || voice.recording || voice.preparing)
                    }
                    Button { exitFullscreen() } label: {
                        DesktopActionIcon(kind:.collapse).frame(width:46,height:48).contentShape(Rectangle())
                    }.accessibilityLabel(locale.interfaceText("退出全屏")).accessibilityIdentifier("exit-fullscreen")
                    Button {showMore(!fullscreenMore)} label:{
                        Image(systemName:"ellipsis").font(.system(size:18,weight:.bold))
                            .frame(width:40,height:48).contentShape(Rectangle())
                            .overlay(alignment:.topTrailing){
                                if speaker.enabled {Circle().fill(speaker.ready ? Color.indigo:Color.orange).frame(width:7,height:7).padding(6)}
                            }
                    }.accessibilityLabel(locale.interfaceText("更多操作"))
                     .accessibilityIdentifier("fullscreen-more")
                     .disabled(holding || voice.recording || voice.preparing || sky.active || sky.connecting)
                }
                .buttonStyle(.plain).padding(5)
                .frame(width:bar.width,height:bar.height)
                .background {
                    if solid { Capsule().fill(Station.paper) }
                    else if #available(iOS 26.0,*) { Color.clear.glassEffect(.regular,in:Capsule()) }
                    else { Capsule().fill(.regularMaterial) }
                }
                .overlay { Capsule().strokeBorder(.white.opacity(0.32),lineWidth:0.7).allowsHitTesting(false) }
                .shadow(color:.black.opacity(0.18),radius:8,y:3)
                .scaleEffect(x:tab == nil || reduce ? 1:0.13,y:tab == nil || reduce ? 1:0.42)
                .position(reduce ? CGPoint(x:bar.midX,y:bar.midY) : tab ?? CGPoint(x:bar.midX,y:bar.midY))
                .opacity(dockEdge == nil ? 1:0)
                .allowsHitTesting(dockEdge == nil)
                .accessibilityHidden(fullscreenMore || dockEdge != nil)
                if fullscreenMore {
                    Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                        .onTapGesture {showMore(false)}
                        .accessibilityHidden(true)
                    morePanel(size:geo.size,dock:dock)
                        .frame(width:geo.width,height:geo.height,alignment:.topLeading)
                        .offset(x:geo.minX,y:geo.minY).transition(.opacity)
                }
            if let edge=dockEdge,let tab {
                Button {
                    if snapHaptics { UISelectionFeedbackGenerator().selectionChanged() }
                    dockEdge=nil
                } label: {
                    Image(systemName:edge.icon).font(.system(size:13,weight:.bold))
                        .frame(width:edge.side ? 22:52,height:edge.side ? 52:22)
                        .background {
                            Capsule().fill(.regularMaterial)
                                .overlay(Capsule().strokeBorder(.white.opacity(0.36),lineWidth:0.7))
                                .frame(width:edge.side ? 44:52,height:edge.side ? 52:44)
                                .offset(x:edge.outward.width*11,y:edge.outward.height*11)
                                .shadow(color:.black.opacity(0.22),radius:4)
                        }
                        .frame(width:48,height:48,alignment:edge.alignment)
                        .contentShape(Rectangle())
                }.buttonStyle(DockPressStyle(edge:edge,reduce:reduce))
                    .accessibilityLabel(locale.interfaceText("展开工具栏"))
                    .accessibilityIdentifier("fullscreen-expand")
                    .position(tab)
                    .transition(reduce ? .opacity:.offset(x:edge.outward.width*26,y:edge.outward.height*26).combined(with:.opacity))
            }
            }
            .frame(width:screen.size.width,height:screen.size.height,alignment:.topLeading)
            .animation(reduce ? .easeOut(duration:0.12):.spring(response:dockEdge == nil ? 0.39:0.33,dampingFraction:0.79),value:dockEdge)
            .onDisappear {fullscreenMore=false;dockEdge=nil}
            .onChange(of:scene) { _,state in if state != .active {fullscreenMore=false} }
            .onChange(of:holding) { _,active in if active { fullscreenKeys=false;fullscreenMore=false } }
            .onChange(of:fullscreenInput) { _,enabled in if !enabled { fullscreenKeys=false } }
        }
        .accessibilityAction(.escape) { if fullscreenMore {showMore(false)} else {exitFullscreen()} }
    }

    private var voiceReview:some View {
        let busy=holding || voice.preparing || voice.recording
        let text=model.draft
        return VStack(spacing:4) {
            if busy {
                HStack(spacing:6) {
                    Image(systemName:"waveform").foregroundStyle(.red)
                    Text(locale.interfaceText(voice.finalizing ? "正在转写…":"正在听…"))
                    Spacer()
                    if holding { Text(locale.interfaceText("上滑取消")) }
                }.font(.caption).foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text).font(.body).frame(maxWidth:.infinity,alignment:.leading)
                    Color.clear.frame(height:1).id("voice-tail")
                }
                .scrollBounceBehavior(.basedOnSize)
                .onAppear {proxy.scrollTo("voice-tail",anchor:.bottom)}
                .onChange(of:text) { _,_ in proxy.scrollTo("voice-tail",anchor:.bottom) }
            }
            if !busy {
                HStack(spacing:8) {
                    Button(locale.interfaceText("不发送")) {
                        do { try model.archiveClearedDraft() }
                        catch { model.error=error.localizedDescription }
                    }.accessibilityIdentifier("fullscreen-discard")
                    Spacer()
                    Button { showEditor(fromBubble:false) } label: {
                        Image(systemName:"square.and.pencil").frame(width:38,height:40)
                    }.accessibilityLabel(locale.interfaceText("用键盘编辑"))
                    Button {
                        let displayed=model.snapshot, target=model.target?.id
                        Task {
                            guard model.target?.id==target, model.draft==text, !holding, !voice.preparing, !voice.recording else {return}
                            await model.act(.type(text,enter),displayed:displayed)
                        }
                    } label: {
                        HStack(spacing:6) {
                            if model.sending { ProgressView().controlSize(.small).tint(.white) }
                            else { Image(systemName:"arrow.up") }
                            Text(locale.interfaceText("发送"))
                        }.font(.callout.bold()).foregroundStyle(.white)
                         .padding(.horizontal,15).frame(height:40).background(.black,in:Capsule())
                    }.disabled(text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || text.utf8.count>12000 || !model.online || model.snapshot?.inputEnabled != true)
                     .accessibilityIdentifier("fullscreen-send")
                }.buttonStyle(.plain).disabled(model.sending)
            }
        }.padding(12)
         .background(.regularMaterial,in:RoundedRectangle(cornerRadius:21))
         .overlay { RoundedRectangle(cornerRadius:21).strokeBorder(.white.opacity(0.35),lineWidth:0.7).allowsHitTesting(false) }
         .shadow(color:.black.opacity(0.2),radius:9,y:3)
         .accessibilityIdentifier("fullscreen-transcript")
    }

    @State private var floatingSize=UIDevice.current.userInterfaceIdiom == .pad ? CGSize(width:520,height:280) : CGSize(width:400,height:245)
    private var floatingKeyboard:some View {
        DuoResizablePad(size:$floatingSize) {
            GeometryReader { bounds in
                ManualGlassPad(model:model,keyHeight:max(14,(bounds.size.height-32)/4.8))
            }
        }.transition(.scale(scale:0.08,anchor:.bottomTrailing).combined(with:.opacity))
    }

    @State private var obstructedWindow: WindowTarget?
    @State private var obstructionDevice: String?
    private static let occlusionNotices: Set<String> = [
        "请在主屏幕查看并操作弹窗。", "目标位置被其他窗口遮挡，请关闭遮挡后再点选。",
        "目标位置被系统界面遮挡，请在窗口内容区域操作。", "目标位置被程序坞或系统界面遮挡。",
        "目标位置被遮挡，请重新确认窗口。", "Windows 未允许置前此窗口，请从整屏视图点选它。",
        "系统尚未将目标窗口置前，请在整屏视图确认。", "系统无法区分这个窗口，请从整屏视图点选它再试。"
    ]
    private func announce(_ message:String, kind: FeedbackKind = .history) {
        feedbackID = UUID()
        feedbackKind = kind
        withAnimation(reduce || !sendMotion ? nil : .spring(response:0.33,dampingFraction:0.72)) { feedback = message }
    }
    private var fishNotice:String {
        guard let feedback, sendMotion, !reduce else {return ""}
        if feedbackKind == .pilot {return ""}
        if feedbackKind == .delivery {return locale.interfaceText("指令已送达")}
        if feedbackKind == .history {return locale.interfaceText("草稿已清除")}
        if feedback.contains("点选") || feedback.contains("焦点") || feedback.contains("点一下") || feedback.contains("点一次") {
            return locale.interfaceText("点选消息框")
        }
        if feedback.contains("草稿") {return locale.interfaceText("草稿已保留")}
        // Only localized interface strings enter the decorative canvas, never user drafts.
        if let translation=Bundle.main.path(forResource:locale.identifier,ofType:"lproj").flatMap(Bundle.init(path:))?.localizedString(forKey:feedback,value:"__missing__",table:nil),
           translation != "__missing__", translation.count<=32 {return translation}
        return locale.interfaceText("请查看提示")
    }
    private func showEditor(fromBubble: Bool) {
        guard !holding, !voice.recording, !model.sending else { return }
        if voice.finalizing { voice.stop() }
        fromBalloon = fromBubble
        editor = true
    }

    @ViewBuilder private func draftBubble(width: CGFloat) -> some View {
        let canClear = !holding && !voice.preparing && !voice.recording && !model.draft.isEmpty
        let bubble = TranscriptBalloon(text:model.draft,
                                       available:width, maximumHeight:vertical == .compact ? 70 : 155,
                                       solid:solid, emitting:holding || voice.recording, canClear:canClear, edit:{ showEditor(fromBubble:true) }) {
            do { try model.archiveClearedDraft(); announce("草稿已清除，可在指令记录找回") }
            catch { model.error=error.localizedDescription }
        }
        if #available(iOS 18.0,*) { bubble.disabled(model.sending).matchedTransitionSource(id:"draft",in:draftAnimation) }
        else { bubble.disabled(model.sending) }
    }
    @ViewBuilder private func workspaceContents(padExtension:CGFloat,safeBottom: CGFloat, seated: Bool, wide: Bool, landscape: Bool) -> some View {
        let displayed = model.snapshot
        let portraitDesk = wide && !landscape && model.snapshot?.supportsPointerPad == true && !portraitPadHidden
        let touchpad = wide ? portraitDesk : (self.touchpad && displayed?.supportsPointerPad == true)
        VStack(spacing: 0) {
            if !wide && !outerDisplay {
            VStack(alignment: .leading, spacing: vertical == .compact ? 0 : 12) {
                    if !wide && !outerDisplay && (tablet || vertical != .compact) {
                        HStack {
                            coreModeMark(compact:tablet && vertical == .compact)
                            Spacer(); headerActions }
                    }
                    HStack(spacing: 8) {
                        if model.pairing != nil {
                            Button { openWindowPicker() } label: {
                                HStack(spacing: 7) {
                                    if model.privacyActive {
                                        Image(systemName: "eye.slash.fill").accessibilityLabel("隐私屏已开启")
                                    } else {
                                        WindowIcon(target: model.target, size: 22)
                                    }
                                    Text(model.target == PhoneModel.desktop ? locale.interfaceText("整块主屏幕") : model.target?.app ?? locale.interfaceText("选择窗口")).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Image(systemName: "chevron.up.chevron.down").font(.system(size:9,weight:.medium)).foregroundStyle(.secondary)
                                }.padding(.horizontal,10).frame(height:34)
                                .overlay { Capsule().strokeBorder(Station.ink.opacity(0.18),lineWidth:0.75) }
                                .frame(minHeight:44).contentShape(Rectangle())
                            }.accessibilityLabel(locale.interfaceText("选择窗口"))
                        }
                        Spacer()
                        if !wide && !outerDisplay && !tablet && vertical == .compact { headerActions }
                        Button { pairDestination = .devices } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "laptopcomputer")
                                Text(model.computers.first?.displayName ?? locale.interfaceText("我的电脑")).lineLimit(1)
                                if model.computers.count > 1 { Text("\(model.computers.count)").font(.caption2.monospacedDigit()).padding(4).background(Station.ink.opacity(0.07), in: Circle()) }
                                Image(systemName: "chevron.down").font(.caption2)
                            }.font(.subheadline.weight(.medium)).padding(.horizontal, 10).frame(height:34)
                                .background(Station.ink.opacity(0.045), in: Capsule()).frame(minHeight:44).contentShape(Rectangle())
                        }.accessibilityLabel(locale.interfaceText("设备配对")).accessibilityIdentifier("devices")
                    }.buttonStyle(.plain).padding(.bottom, vertical == .compact ? 2 : 4)
                }.padding(.horizontal, 20).padding(.vertical, vertical == .compact ? 0 : 6)
                    .fixedSize(horizontal:false,vertical:true)
                    .onGeometryChange(for:CGFloat.self) { $0.size.height } action: { headerHeight=$0 }
                    .offset(y:homeSettled ? 0 : -140)
                    .opacity(1-viewport.progress)
                    .frame(height:headerHeight>0 ? headerHeight*(1-viewport.progress) : nil,alignment:.bottom)
                    .clipped().allowsHitTesting(!phoneIME).transaction { if imeReturnHeight != nil { $0.animation=nil } }
            }
            if let image = model.picture {
                WorkspaceLayer { AnyView(GeometryReader { geo in
                    let maximum = max(1, geo.size.height - 40)
                    let minimum = min(maximum, min(geo.size.width * image.size.height / max(1, image.size.width), maximum * 0.52))
                    let travel = maximum - minimum
                    let normalHeight = minimum + travel * windowFraction
                    let ceiling = max(1,geo.size.height - (vertical == .compact ? 178 : 287))
                    let natural = min(ceiling,geo.size.width * image.size.height / max(1,image.size.width))
                    let floor = min(natural,minimum,ceiling * 0.55)
                    let defaultFraction = (natural-floor)/max(0.001,ceiling-floor)
                    let fraction = touchpad ? (manualFraction ?? defaultFraction) : windowFraction
                    let conventionalHeight = touchpad ? floor + (ceiling-floor)*fraction : normalHeight
                    let sceneBounds = geo.frame(in:.named("remote-workspace"))
                    let hingeHeight = (sceneBounds.maxY + safeBottom) / 2 - sceneBounds.minY
                    // Hold the current frame until the keyboard starts moving. The same
                    // canvas then fills the space between the safe top and the input bar.
                    let legacyHeight = outerDisplay && touchpad && manualFraction == nil ? min(natural,geo.size.height * 0.48) : landscape ? geo.size.height : (seated || (wide && displayed?.supportsPointerPad == true)) ? max(1,min(maximum,hingeHeight)) : (wide && !touchpad ? maximum : conventionalHeight)
                    let restingHeight = tablet && wide && !landscape ? conventionalHeight : legacyHeight
                    let base = imeReturnHeight ?? restingHeight
                    let full = viewport.expandedHeight>0 ? viewport.expandedHeight : geo.size.height + headerHeight*(1-viewport.progress)
                    let previewHeight = viewport.progress==1 && imeExpanded ? max(1,geo.size.height) : base+(full-base)*viewport.progress
                    // Rotation can overlap the keyboard dismissal and preview animation.
                    // Keep the same video view, but size it solely from the live viewport.
                    let height = fullscreen ? geo.size.height : previewHeight
                    let padOverlay = landscape && !phoneIME && displayed?.supportsPointerPad == true
                    let direct = directTouch && padOverlay
                    let rail:CGFloat = direct ? DirectControlLayout.rail(CGSize(width:geo.size.width-padExtension,height:height)) : 0
                    let extra:CGFloat = rail>0 ? padExtension : 0
                    let inspect = fullscreen && useLoupe && inspectNext
                    VStack(spacing: 0) {
                        HStack(spacing:0) {
                        DesktopCanvas(image: image, videoFeed:model.videoFeed, windowTitle: displayed?.frame?.target, precise: displayed?.supportsFluidScroll == true,previewPinch:padOverlay ? duoPinch : nil,loupeEnabled:useLoupe && (!padOverlay || inspect),inspectNext:inspect,inspected:{ inspectNext=false },fitInside:fullscreen || seated || wide || (touchpad && manualFraction == nil),fitEntireScreen:model.target?.isDisplay == true,keyboardFit:fullscreen ? .init() : .init(start:base,end:full,progress:viewport.progress),switchDesktop:{ direction in
                            guard canControl,!landscape else {return}
                            let gesture=desktopSwipe(direction,windows:displayed?.hostPlatform=="windows")
                            Task {await model.act(gesture,displayed:displayed)}
                        }) { x, y in
                            guard canControl else {
                                let reason = model.sending ? "正在等待电脑确认上一项操作。" : (!model.online || model.snapshot?.frame == nil ? "正在等待新的屏幕画面。" : "当前只能观看。请在电脑上允许 Sharkode 控制输入。")
                                announce(reason,kind:.notice);return
                            }
                            Task { await model.act(.click(x, y), displayed: displayed) }
                        } scroll: { x, y, delta in
                            guard canControl else { return false }
                            return await model.scroll(x: x, y: y, delta: delta, displayed: displayed)
                        }.id(model.target?.id)
                            .padding(.horizontal,rail).padding(.leading,extra)
                            .background(rail>0 ? Color.black : Color.clear)
                            .frame(width:fullscreen ? geo.size.width : nil,height:max(1,height),alignment:.topLeading)
                            .onChange(of:fullscreen){_,_ in inspectNext=false}
                            .onChange(of:model.target?.id){_,_ in inspectNext=false}
                            .onChange(of:scene){_,s in if s != .active {inspectNext=false}}
                            .overlay {
                                if padOverlay && !inspect {
                                    ManualGlassPad(model:model,acceptsHardwareInput:allowHardware,showKeys:false,previewPinch:duoPinch,direct:direct,rail:rail,padExtension:extra).id(model.target?.id).id(direct)
                                } else if inspect {
                                    Text("按住画面查看细节").font(.caption.bold()).padding(9).background(.regularMaterial,in:Capsule()).frame(maxHeight:.infinity,alignment:.top).allowsHitTesting(false)
                                }
                            }
                            .allowsHitTesting(!model.switchingPreview && (!fullscreen || fullscreenInput))
                            .clipShape(RoundedRectangle(cornerRadius:fullscreen ? 0 : 10))
                            .frame(maxWidth:.infinity)
                        if tablet, landscape, !fullscreen, geo.size.width >= 850, let item=companion,
                           let primary=model.target,!primary.isDisplay,primary.id != item.id,let pair=model.pairing {
                            CompanionPreview(item:item,pair:pair,active:scene == .active && model.online && !model.switchingPreview && !phoneIME && !model.sending && !windowSheet && !settingsSheet,
                                close:{companion=nil},activate:{
                                    Task {
                                        do {try await model.choose(item);if model.target?.id == item.id {companion=primary}}
                                        catch {announce(error.localizedDescription,kind:.notice)}
                                    }
                                }).id(item.id).frame(width:geo.size.width*0.40,height:max(1,height))
                        }
                        }
                        if (!wide || (tablet && !landscape)) && !phoneIME {
                        HStack(spacing:0) {
                            HStack(spacing:0) {
                            if !wide && !outerDisplay, watchTask != nil {reminderButton}
                            if touchpad && !wide {
                                Button {
                                    openIME(video:height,deck:geo.size.height+(outerDisplay ? 0:headerHeight))
                                } label:{
                                    Image(systemName:"keyboard").frame(width:44,height:40)
                                        .contentShape(Rectangle()).accessibilityLabel("手机输入法")
                                }.buttonStyle(SettingsLikePress())
                            } else if model.target == PhoneModel.desktop, let prior=obstructedWindow,
                               obstructionDevice == model.computers.first?.id {
                                Button {
                                    model.select(prior); obstructedWindow=nil
                                } label: {
                                    Label(locale.interfaceText("返回原窗口"), systemImage:"arrow.uturn.backward")
                                        .font(.caption.weight(.medium)).padding(.horizontal,9).padding(.vertical,4)
                                        .background(.primary.opacity(0.055),in:Capsule()).frame(minHeight:40)
                                }.buttonStyle(.plain).disabled(model.sending)

                            }
                            if !wide && !outerDisplay && model.target != nil { attachmentButton; fullscreenButton }
                            }.frame(maxWidth:.infinity,alignment:.leading)
                            Capsule().fill(Station.ink.opacity(0.45)).frame(width: 44, height: 4)
                                .frame(width:52,height:40).contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { v in
                                if dragStart == nil { dragStart = fraction }
                                let low=touchpad ? floor : minimum
                                let span=touchpad ? ceiling-floor : travel
                                let raw=low+(dragStart ?? fraction)*span+v.translation.height
                                let target=geo.size.width*image.size.height/max(1,image.size.width)
                                let lock=target>=low && target<=low+span+0.001 && abs(raw-target)<(snapped ? 16:9)
                                if lock && !snapped && snapHaptics { UISelectionFeedbackGenerator().selectionChanged() }
                                snapped=lock
                                let next = min(1,max(0,((lock ? target : raw)-low)/max(0.001,span)))
                                if touchpad {manualFraction=next} else {windowFraction=next}
                            }.onEnded { _ in dragStart = nil; snapped=false })
                            .accessibilityElement().accessibilityLabel(locale.interfaceText("调整窗口高度")).accessibilityIdentifier("window-height")
                            .accessibilityValue("\(Int(fraction * 100))%")
                            .accessibilityAdjustableAction { direction in
                                let next = min(1, max(0, fraction + (direction == .increment ? 0.1 : -0.1)))
                                if touchpad {manualFraction=next} else {windowFraction=next}
                            }
                            HStack(spacing:0) {
                                speakerButton
                                if !wide && !outerDisplay {skyButton}
                            }.frame(maxWidth:.infinity,alignment:.trailing)
                        }
                        }
                        if !fullscreen {
                            let waterHeight = phoneIME ? 0 : max(0, geo.size.height - height - (wide && !(tablet && !landscape) ? 0 : 40))
                            // Reveal a slice of the water near the end of travel. Scaling the
                            // entire school into a few points loses the thin fins on the ASCII grid.
                            let canvasHeight = max(waterHeight, min(144, geo.size.width * 0.42))
                            Group {
                                if sharkAnimationEnabled { SharkWater(active: swims && waterHeight > 2, fishOnly: true, notice:waterHeight >= 120 ? fishNotice : "") }
                                else { Color.clear }
                            }
                                .frame(height: canvasHeight)
                                .frame(height: waterHeight, alignment: .center)
                                .clipped()
                                .opacity(min(1, waterHeight / 40))
                                .preference(key:DuoInputBounds.self,value:wide && !phoneIME && viewport.progress==0 ? DuoHeights(video:restingHeight,deck:geo.size.height) : DuoHeights())
                                .preference(key:PadHeight.self,value:phoneIME ? 0 : waterHeight)
                        }
                    }
                    .frame(width:fullscreen ? geo.size.width : nil,height:fullscreen ? geo.size.height : nil,alignment:.topLeading)
                    .background(alignment: .bottom) {
                        PreviewGrid().frame(height: max(0, geo.size.height - height)).mask { Rectangle().padding(.horizontal,8).blur(radius:8) }
                    }
                    .clipped()
                }) }.padding(.horizontal, wide ? 0 : 12).transition(.opacity)
                    .transaction { if fullscreen || imeReturnHeight != nil { $0.animation=nil } }
            } else if model.target != nil {
                Color.clear.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    if model.pairing != nil && model.target == nil {
                        HomeFocusTitle()
                    } else {
                        Text(locale.interfaceText("连接你的电脑"))
                            .font(.largeTitle.weight(.semibold)).tracking(-1.2)
                        if !model.networkNote.isEmpty || model.pairing == nil {
                            Text(locale.interfaceText(model.networkNote.isEmpty ? "选择账号中的电脑，或扫码添加新电脑。" : model.networkNote))
                                .font(.body).foregroundStyle(.secondary)
                        }
                    }
                    Button(locale.interfaceText(model.pairing == nil ? "选择电脑" : "选择窗口")) {
                        if model.pairing == nil { pairDestination = .devices } else { openWindowPicker() }
                    }.buttonStyle(StationKey(primary: true))
                }.padding(.horizontal, 28).padding(.bottom, vertical == .compact ? 10 : 34)
                    .frame(maxWidth:tablet ? 520:.infinity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: tablet ? .bottom:.bottomLeading)
                    .offset(y:homeSettled ? 0 : 85)
                    .mask(alignment:.bottom) { Rectangle().scaleEffect(x:1, y:homeSettled ? 1 : 0, anchor:.bottom) }

            }
            if phoneIME {
                PhoneInputBar(model:model,offersVirtualKeyboard:fullscreen && fullscreenInput) { virtual in
                    viewport.move(to:0,seconds:reduce ? 0:0.32)
                    withAnimation(reduce ? nil : .easeInOut(duration:0.27)){imeExpanded=false;phoneIME=false
                        fullscreenKeys=virtual && fullscreen && fullscreenInput
                    }
                    Task { @MainActor in
                        try? await Task.sleep(for:.milliseconds(450))
                        if !phoneIME {imeReturnHeight=nil;imeDeckHeight=nil}
                    }
                }.task {
                    // A hardware keyboard may never publish a covered frame.
                    do {try await Task.sleep(for:.milliseconds(350))} catch {return}
                    if phoneIME && !imeExpanded {
                        imeExpanded=true;viewport.move(to:1,seconds:reduce ? 0:0.32)
                    }
                }.id(model.target?.id).opacity(imeExpanded ? 1:0).transition(.opacity)
            } else if model.target != nil && model.picture != nil {
                Color.clear.frame(height:wide || touchpad || seated ? 0 : (vertical == .compact ? 60 : 88))
            }
        }
        .overlay(alignment:.bottomTrailing) {
            if landscape && !fullscreen && model.picture != nil && !phoneIME {
                VStack(alignment:.trailing,spacing:8) {
                    if reviewVisible && !landscapePad {
                        voiceReview.frame(maxWidth:340).frame(height:holding || voice.recording ? 94:146)
                    }
                    if landscapePad {
                        floatingKeyboard
                    }
                    HStack {
                        if model.snapshot?.supportsPointerPad == true {
                            if landscapePad { duoPhoneInput.background(.regularMaterial,in:Circle()) }
                            Button { withAnimation(inputModeAnimation) { landscapePad.toggle() } } label: {
                                Image(systemName:landscapePad ? "keyboard.chevron.compact.down" : "keyboard")
                                    .frame(width:48,height:48).background(.regularMaterial,in:Circle())
                            }.accessibilityLabel("虚拟键盘")
                        }
                        talkPad(true)
                    }
                }.padding(12).onChange(of:holding){_,active in if active {landscapePad=false} }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:UIResponder.keyboardWillShowNotification)) { note in
            guard phoneIME,!imeExpanded else {return}
            let duration=note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
            let end=note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            var target:CGFloat=0
            if let win=windowWave.window, let end {
                let keyboardTop=win.convert(end,from:win.screen.coordinateSpace).minY
                target=max(0,min(keyboardTop,win.bounds.maxY-win.safeAreaInsets.bottom)-win.safeAreaInsets.top-PhoneInputBar.height)
            }
            withAnimation(reduce ? nil : .easeOut(duration:0.16)) {imeExpanded=true}
            viewport.move(to:1,height:target,seconds:reduce ? 0:max(0.32,duration))
        }
        .onReceive(NotificationCenter.default.publisher(for:UIResponder.keyboardDidHideNotification)) { _ in
            if !phoneIME && viewport.progress==0 {imeReturnHeight=nil;imeDeckHeight=nil}
        }
        .onPreferenceChange(DuoInputBounds.self) { if $0.video>0 {duoRestingSize=$0} }
        .onPreferenceChange(PadHeight.self) { if $0 > 0 && imeReturnHeight == nil { padHeight=$0 } }
        // Keep the outgoing pad anchored to its original workspace. Only the
        // input bar follows the system keyboard's changing safe area.
        .overlayPreferenceValue(PadHeight.self) { measuredHeight in
            // Consume the video measurement in the same layout pass. Only IME
            // transitions need the prior height when the water area is zero.
            let padHeight = measuredHeight > 0 && imeReturnHeight == nil ? measuredHeight : self.padHeight
            ZStack(alignment:.bottom) {
            Color.clear.allowsHitTesting(false)
            if model.target != nil && model.picture != nil && !landscape && viewport.progress<0.45 {
                let compact = vertical == .compact
                ZStack(alignment:.bottom) {
                    if touchpad {
                        TouchpadBackdrop(expandedHeight:padHeight,compact:compact,solid:solid)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                    let foot:CGFloat = compact ? 5 : 12
                    ZStack(alignment:.bottom) {
                    if seated && !touchpad && model.snapshot?.supportsPointerPad == true {
                        ManualGlassPad(model:model, showKeys:false)
                            .padding(.horizontal,15).padding(.bottom,compact ? 62 : 90)
                    }
                    if touchpad {
                        ManualGlassPad(model:model,acceptsHardwareInput:allowHardware,availableDeckHeight:max(1,padHeight-foot-3))
                            .frame(height:max(1,padHeight-foot-3)).padding(.horizontal,15)
                            .transition(.opacity)
                        if sky.handsFree {
                            talkPad(true).frame(width:48,height:48)
                                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topTrailing)
                                .padding(.trailing,20)
                        }
                    }
                    if !touchpad {
                        talkPad(false)
                            .frame(height:compact ? 50:64,alignment:.center)
                            .transition(.opacity)
                    }
                    }
                    .frame(height:max(1,((touchpad || seated) ? padHeight : (compact ? 60 : 88))-foot),alignment:.bottom)
                    .clipped().padding(.bottom,foot)
                }
                .frame(height:(touchpad || seated) ? padHeight : (compact ? 60 : 88),alignment:.bottom)
                .clipped()
                .allowsHitTesting(!phoneIME)
                .opacity(max(0,1-viewport.progress/0.45))
                .transition(.identity)
                .modifier(RecordingHalo(active:!touchpad && ((sky.active && !sky.handsFree) || holding || voice.recording),level:CGFloat(sky.active ? sky.power : (voice.levels.last ?? 0)),safeBottom:safeBottom))
            }
            }.frame(height:imeDeckHeight,alignment:.bottom).frame(maxHeight:.infinity,alignment:.top)
        }
        .onChange(of:model.target?.id,initial:true){ _,target in
            showingReminderTip=false
            starWaveTask?.cancel();windowWave.clearStar()
            if !layoutTest {cancelVoicePicker()}
            speaker.stop();sky.detach()
            if !layoutTest { confirmFullscreen=false; fullscreen=false; fullscreenKeys=false }
            viewport.move(to:0,seconds:0);phoneIME=false;imeExpanded=false;imeReturnHeight=nil;imeDeckHeight=nil
            self.touchpad=target != nil && preferManualInput
            landscapePad=false
            portraitPadHidden = !(preferManualInput || (tablet && UserDefaults.standard.object(forKey:"preferManualInput")==nil))
            toolsExpanded=true
            if target == nil || model.target?.isDisplay == true || target == companion?.id {companion=nil}
            manualFraction=nil
            membershipPrompt=false
            if target == nil { hasViewedWindow=false; lastWindowWaveRevision=nil }
        }
        .onChange(of:preferManualInput) { _,manual in
            self.touchpad=model.target != nil && manual; portraitPadHidden = !manual; manualFraction=nil
        }
        .overlayPreferenceValue(RadioBounds.self) { anchor in
            if let anchor {
                GeometryReader { bounds in
                    let toolbar = bounds[anchor]
                    // The pill already shows listening. Only real text needs a balloon.
                    let visible = !touchpad && !cancellingVoice && !model.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                    let bottom = max(0,toolbar.minY - (vertical == .compact ? 15 : 38))
                    ZStack(alignment:.bottom) {
                        if visible && bottom >= 58 {
                            draftBubble(width:toolbar.width).transition(.identity)
                        } else if let sentBubble, bottom >= 58, !touchpad, !holding, model.draft.isEmpty {
                            TranscriptBalloon(text:sentBubble.text,available:toolbar.width,
                                              maximumHeight:vertical == .compact ? 70:155,
                                              solid:solid,departure:sentBubble.start,
                                              canClear:true,edit:{},clear:{})
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth:.infinity)
                    .frame(height:bottom,alignment:.bottom)
                    .onChange(of:DraftFrame(delivery:model.delivery,text:model.draft,visible:visible)) { old,new in
                        if old.delivery != new.delivery && old.visible && new.text.isEmpty && sendMotion && !reduce {
                            sentBubble=(old.text,Date())
                        } else if !new.text.isEmpty { sentBubble=nil }
                    }
                    .onChange(of:model.target?.id) { _,_ in sentBubble=nil }
                    .task(id:sentBubble?.start) {
                        guard sentBubble != nil else { return }
                        do { try await Task.sleep(for:.milliseconds(520)) } catch { return }
                        sentBubble=nil
                    }
                }
            }
        }
    }
    @ViewBuilder private func workspace(padExtension:CGFloat,safeBottom: CGFloat, seated: Bool, wide: Bool, landscape: Bool) -> some View {
        let surface = benefitDialogs(watchDecorated(WorkspaceLayer { AnyView(workspaceContents(padExtension:padExtension,safeBottom:safeBottom, seated:seated, wide:wide, landscape:landscape)) }))
        .overlay {
            if let target = model.target {
                ConnectionProgressCard(progress:model.progress, policy:model.account?.privateRoute ?? "off",
                    loading:scene == .active && !waitingForForeground && (!model.online || model.switchingPreview || model.picture == nil),
                    display:target.isDisplay,note:model.networkNote)
                    .id(ObjectIdentifier(model.progress)).allowsHitTesting(false)
            }
        }
        .overlay(alignment:.top) {
            if let feedback, feedbackKind == .pilot {
                HStack(alignment:.center,spacing:10) {
                    Image(systemName:"sparkles").frame(width:22,height:28).accessibilityHidden(true)
                    Text(verbatim:feedback).lineLimit(8).fixedSize(horizontal:false,vertical:true)
                        .hidden().overlay(alignment:.leading) {
                            ScrollView {
                                Text(verbatim:feedback).fixedSize(horizontal:false,vertical:true)
                                    .frame(maxWidth:.infinity,alignment:.leading)
                            }.scrollBounceBehavior(.basedOnSize)
                        }.layoutPriority(1)
                    Button { self.feedback=nil } label: {
                        Image(systemName:"xmark.circle.fill").frame(width:28,height:28)
                    }.buttonStyle(.plain).accessibilityLabel("关闭")
                }.font(.subheadline).foregroundStyle(.white)
                    .padding(.horizontal,14).padding(.vertical,9).background(Color(white:0.105),in:RoundedRectangle(cornerRadius:16,style:.continuous))
                    .frame(maxWidth:520).padding(.horizontal,16).padding(.top,48)
                    .transition(.move(edge:.top).combined(with:.opacity))
            } else if let feedback {
                Button {
                    if feedbackKind == .obstruction {
                        guard pinned, !model.sending, model.target == obstructedWindow,
                              obstructionDevice == model.computers.first?.id else { self.feedback=nil; return }
                        self.feedback=nil
                        model.select(PhoneModel.desktop)
                    } else if feedbackKind == .notice { withAnimation(reduce ? nil : .easeOut(duration:0.18)){ self.feedback=nil } }
                    else { historySheet=true }
                } label: {
                    HStack(spacing:10) {
                        if feedbackKind == .delivery {
                            Image("PulseMark").renderingMode(.template).resizable().scaledToFit().frame(width:23,height:23)
                                .accessibilityHidden(true)
                            VStack(alignment:.leading,spacing:2) {
                                Text(locale.interfaceText("指令已送达")).font(.subheadline.weight(.semibold))
                                Text(feedback).font(.caption).foregroundStyle(.white.opacity(0.76)).lineLimit(1)
                            }
                            Image(systemName:"checkmark").font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        } else if feedbackKind == .obstruction {
                            Image(systemName:"macwindow.on.rectangle")
                            VStack(alignment:.leading,spacing:3) {
                                let denied = feedback == "Windows 未允许置前此窗口，请从整屏视图点选它。" || feedback == "系统尚未将目标窗口置前，请在整屏视图确认。"
                                Text(locale.interfaceText(denied ? "窗口未切到前台" : feedback == "无法确认点选位置" ? feedback : "窗口被遮挡")).font(.subheadline.weight(.semibold))
                                Text(locale.interfaceText(denied ? "查看主屏幕，点选目标窗口" : feedback == "无法确认点选位置" ? "查看主屏幕" : "查看主屏幕，点选弹窗")).font(.caption)
                            }
                            Image(systemName:"chevron.right").font(.caption)
                        } else {
                            Image(systemName:feedbackKind == .notice ? "info.circle" : "clock.arrow.circlepath")
                                .accessibilityHidden(true)
                            Text(locale.interfaceText(feedback)).font(.subheadline).multilineTextAlignment(.leading)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                    }.foregroundStyle(.white).padding(.horizontal,14).padding(.vertical,9)
                        .background(Color(white:0.105),in:RoundedRectangle(cornerRadius:16,style:.continuous))
                        .overlay { RoundedRectangle(cornerRadius:16,style:.continuous).strokeBorder(.white.opacity(0.16),lineWidth:0.75) }
                        .shadow(color:.black.opacity(0.09),radius:8,y:3)
                }.buttonStyle(.plain).id(feedbackID).padding(.horizontal,16).padding(.top,48)
                 .transition(.move(edge:.top).combined(with:.scale(scale:0.84)).combined(with:.opacity))
            }
        }
        .onChange(of:scene) { _,state in if state == .background {speaker.stop();cancelVoicePicker();if sky.enabled {sky.exitMode()}} }
        .onChange(of:fullscreen) { _,active in if !active {speaker.stop()} }
        .task(id:voicePreviewRevision) {
            guard let revision=voicePreviewRevision else {return}
            do {try await Task.sleep(for:.milliseconds(250))} catch {return}
            guard revision==voicePreviewRevision else {return}
            _=await model.voiceChoiceAvailable()
        }
        .onChange(of:model.online && model.picture != nil) { _,ok in if !ok {speaker.stop()} }
        .onChange(of:holding || voice.preparing || voice.recording || sky.active || sky.connecting) { _,busy in
            if busy && speaker.enabled {speaker.stop()}
        }
        .onDisappear {speaker.stop();cancelVoicePicker();if sky.enabled {sky.exitMode()}}
        .onChange(of:sky.handsFree){_,on in if on {speaker.stop()}}
        .onChange(of:model.online && !model.switchingPreview && model.snapshot?.inputEnabled==true){_,valid in
            if !valid && sky.handsFree {sky.recoverLive()}
        }
        .onChange(of:model.target?.id) { _,_ in
            cancelVoicePicker();consentMode=nil;fullscreenMore=false
            if feedbackKind == .obstruction { feedback=nil }
            if sky.handsFree {sky.exitMode()}
            if model.target != PhoneModel.desktop { obstructedWindow=nil;if sky.enabled {sky.exitMode()} }
        }
        .onChange(of:model.computers.first?.id) { _,_ in
            showingReminderTip=false
            cancelVoicePicker();consentMode=nil;fullscreenMore=false
            starWaveTask?.cancel();windowWave.clearStar()
            speaker.stop();sky.detach()
            confirmFullscreen=false; fullscreen=false; fullscreenKeys=false
            obstructedWindow=nil; obstructionDevice=nil
            if feedbackKind == .obstruction { feedback=nil }
        }
        .onChange(of:model.delivery) { _,_ in announce(model.currentName, kind:.delivery) }
        .onReceive(model.$error) { value in
            if pinned && Self.occlusionNotices.contains(value) {
                obstructedWindow=model.target; obstructionDevice=model.computers.first?.id
                announce(value == "目标位置被其他窗口遮挡，请关闭遮挡后再点选。" || value == "目标位置被遮挡，请重新确认窗口。" ? "无法确认点选位置" : value,kind:.obstruction)
            } else if model.target != nil && !value.isEmpty { announce(value,kind:.notice) }
        }
        .onChange(of:sky.pilotReply) { _, value in
            if !value.isEmpty { announce(value,kind:.pilot) }
            else if feedbackKind == .pilot { feedback=nil }
        }
        .onChange(of:voice.note) { _, value in if !value.isEmpty { announce(value,kind:.notice) } }
        .onChange(of:model.activityNote) { _, value in if !value.isEmpty { announce(value,kind:.notice) } }
        .onChange(of:model.target != nil && model.snapshot?.inputEnabled == false) { _,readOnly in
            if readOnly { announce("当前只能观看。请在电脑上允许 Sharkode 控制输入。",kind:.notice) }
        }
        .task(id:feedbackID) {
            guard feedback != nil, feedbackKind != .obstruction else {return}
            if feedbackKind == .pilot && (feedback?.count ?? 0) > 45 { return }
            try? await Task.sleep(for:.seconds(feedbackKind == .pilot ? 8 : feedbackKind == .notice ? 6 : 2.6)); guard !Task.isCancelled else {return}
            withAnimation(reduce ? nil : .easeOut(duration:0.2)) { feedback=nil }
        }
        surface.overlay(alignment:.top) {
            let left = max(voice.remaining,sky.remaining)
            if left > 0 {
                Text("录音即将结束 · 还剩 \(left) 秒")
                    .font(.headline.monospacedDigit()).foregroundStyle(.white)
                    .padding(.horizontal,18).padding(.vertical,11)
                    .background(Color(.sRGB,red:1,green:0,blue:0),in:Capsule())
                    .padding(.top,16).allowsHitTesting(false)
            }
        }.sheet(isPresented:$editor) {
            if #available(iOS 18.0,*), fromBalloon && !reduce {
                DraftEditor(text:$model.draft,enter:$enter)
                    .navigationTransition(.zoom(sourceID:"draft",in:draftAnimation))
            } else { DraftEditor(text:$model.draft,enter:$enter) }
        }
        .animation(reduce ? nil : .easeInOut(duration:0.23),value:model.picture != nil)
        .onChange(of: model.target?.id) { _, _ in dragStart = nil; snapped=false; imeReturnHeight=nil }

        .task(id: model.delivery) {
            guard model.delivery > 0, UserDefaults.standard.object(forKey:"deliveryActivity") as? Bool ?? true,
                  let window = model.target?.app else { return }
            await DeliveryActivity.show(language:locale.identifier, computer:model.currentName, window:window) { model.activityNote = $0 }
        }
        .tint(.primary)
        .onChange(of: windowSheet || pairingSheet || settingsSheet || historySheet) { _, opened in if opened { if !sky.handsFree {sky.stop()};voice.stop() } }
        .alert(locale.interfaceText("进入全屏？"),isPresented:$confirmFullscreen) {
            Button(locale.interfaceText("取消"),role:.cancel) {}
            Button(locale.interfaceText("进入全屏")) {
                enterFullscreen()
            }
        } message: {
            if model.snapshot?.supportsPointerPad == true && model.snapshot?.inputEnabled == true {
                Text(locale.interfaceText("单指滑动移动鼠标，轻点左键。双指轻点右键，上下滑动滚动页面。拖动点阵移动工具栏。按住麦克风说话，松开后确认文字，再点发送或不发送。"))
            } else {
                Text(locale.interfaceText("当前电脑暂不支持触摸板控制，可从悬浮工具栏退出全屏。"))
            }
        }
        .sheet(isPresented:$attachmentSheet) { AttachmentPanel(files:attachments, model:model).stationHalfSheet() }
        .sheet(isPresented: $historySheet) { HistorySheet(model:model).stationHalfSheet() }
        .sheet(isPresented: $settingsSheet, onDismiss: { startInMembership = false }) {
            PhoneSettings(model:model, startInMembership:startInMembership).stationTallSheet().preferredColorScheme(coreScheme)
        }
        .onChange(of:model.pairing?.device) { _,_ in companion=nil }
        .overlay(alignment:.leading) {
            if tablet && wide && windowSheet {
                GeometryReader { bounds in
                    ZStack(alignment:.leading) {
                        Color.black.opacity(0.15).ignoresSafeArea().onTapGesture {windowSheet=false}
                        WindowPicker(model:model,floating:true,close:{windowSheet=false},
                            pin:landscape && bounds.size.width >= 850 && model.target?.isDisplay == false && CompanionPreview.available(model.pairing) ? {item in companion=item;windowSheet=false} : nil)
                            .frame(width:min(378,bounds.size.width-30))
                            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:26))
                            .toolbarBackground(.hidden,for:.navigationBar)
                            .clipShape(RoundedRectangle(cornerRadius:26)).padding(10)
                            .transition(.move(edge:.leading))
                    }
                }
            }
        }
        .animation(tablet && !reduce ? .smooth(duration:0.25) : nil,value:windowSheet)
        .popover(isPresented:Binding(get:{windowSheet && !(tablet && wide)},set:{if !(tablet && wide){windowSheet=$0}}), attachmentAnchor:.point(.leading), arrowEdge:.leading) {
            WindowPicker(model:model, floating:wide)
                .frame(minWidth:wide ? 320 : nil,minHeight:wide ? 360 : nil)
                .presentationCompactAdaptation(wide ? .popover : .sheet)
        }
        .background(WorkspaceActivityObserver().allowsHitTesting(false))
        .overlay {
            if relayIdle.paused {
                Button { relayIdle.touch() } label: {
                    Label("中转画面已暂停，轻点恢复",systemImage:"play.circle.fill")
                        .font(.headline).padding().background(.regularMaterial,in:Capsule())
                        .frame(maxWidth:.infinity,maxHeight:.infinity).background(.thinMaterial)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .coordinateSpace(name:"remote-workspace")
        .onChange(of:windowSheet) { _, shown in if !shown { pickerDismissed() } }
        .sheet(item:$pairDestination,onDismiss:{
            guard let id=boundDeviceForPicker else{return}
            boundDeviceForPicker=nil
            guard model.account != nil, model.computers.first?.id==id, pairDestination==nil else{return}
            openWindowPicker()
        }) { destination in
            PairView(model:model,destination:destination) { deviceID in
                boundDeviceForPicker=deviceID
                pairDestination=nil
            }.id(destination)
        }
        #if DEBUG
        .task { await measureWindowSwitch() }
        #endif
        .onChange(of: scene) { _, value in
            #if canImport(SharkPeer)
            if value != .background { WindowVideoRoute.systemOverlay(value == .inactive, pairing:model.pairing) }
            #endif
            if value == .background {
                waitingForForeground=true
                model.suspend()
                voice.stop()
            } else if value == .active {
                model.resumePrivacy()
                if waitingForForeground { model.prepareResumedPreview() }
                waitingForForeground=false
            }
        }
        #if canImport(SharkPeer)
        .onChange(of: model.historyAccount, initial:true) { _, account in
            TailnetSession.shared.use(account)
        }
        .onChange(of: scene) { _, phase in
            if phase == .active { TailnetSession.shared.resume() }
        }
        .onReceive(NotificationCenter.default.publisher(for:TailnetSession.changed)) { _ in
            if model.target != nil { model.relayRestriction=nil; pathEpoch &+= 1 }
        }
        .onChange(of: connectionPreference) { _, _ in
            WindowPreviewOffer.discard()
            WindowVideoRoute.discard()
            if model.target != nil { model.relayRestriction=nil; pathEpoch &+= 1 }
        }
        .onChange(of:videoQuality) { _,_ in
            if model.target != nil { model.relayRestriction=nil; pathEpoch &+= 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for:RoutedPreview.routeChanged)) { _ in
            if model.target != nil { model.relayRestriction=nil; pathEpoch &+= 1 }
        }
        #endif
        .task(id: "\(pathEpoch)-\(scene == .background || waitingForForeground)-\(model.target?.id ?? "")-\(model.computers.first?.id ?? "")") {
            if !layoutTest && !waitingForForeground {if scene != .background {relayIdle.touch()};await refreshWorkspace()}
        }
    }
    #if DEBUG
    private func measureWindowSwitch() async {
            guard ProcessInfo.processInfo.arguments.contains("--measure-window-switch") else { return }
            do {
                try await Task.sleep(for:.seconds(3))
                let windows = try await model.windows().filter { $0.outsideCurrentSpace != true && $0.id != model.target?.id }
                for window in windows.prefix(2) {
                    let start = ProcessInfo.processInfo.systemUptime
                    try await model.choose(window)
                    let selected = ProcessInfo.processInfo.systemUptime
                    while !model.online && ProcessInfo.processInfo.systemUptime - start < 15 {
                        try await Task.sleep(for:.milliseconds(10))
                    }
                    let total = ProcessInfo.processInfo.systemUptime - start
                    let reveal = selected - start
                    print("window-switch reveal-ms", Int(reveal*1000), "total-ms", Int(total*1000), "online",model.online)
                    try await Task.sleep(for:.seconds(1))
                }
                print("window-switch done", windows.prefix(2).count)
            } catch { print("window-switch failed", error.localizedDescription) }
    }
    #endif
    @State private var pickerSourceID:String?
    @State private var pickerPresented=false
    private func beginWindowWave() {
        windowWave.holdPrepared()
        glassTurn += 1
    }
    private func presentWindowWaveOnce() {
        guard lastWindowWaveRevision != model.attachmentRevision else {return}
        lastWindowWaveRevision = model.attachmentRevision
        let show = !hasViewedWindow || switchWaveEnabled
        hasViewedWindow = true
        if show { beginWindowWave() } else { windowWave.discardPrepared() }
    }
    private func pickerDismissed() {
            pickerPresented=false
            if pickerSourceID == model.target?.id { windowWave.discardPrepared() }
            else if model.target != nil && model.picture != nil && !model.switchingPreview { presentWindowWaveOnce() }
            else if model.target == nil { windowWave.discardPrepared() }
        }
    private func prepareViewingWave() {
        guard lastWindowWaveRevision != model.attachmentRevision, !hasViewedWindow || switchWaveEnabled else {return}
        windowWave.prepare()
    }
    private func openWindowPicker() {
        pickerPresented=true
        pickerSourceID=model.target?.id
        windowSheet=true
    }
    private var watchContext:String {"\(watchDevice)|\(model.target?.id ?? "")|\(settingsSheet)"}
    private func benefitDialogs(_ content: some View) -> some View {
        content
        .alert("电脑已连接，但无法采集画面",isPresented:$model.captureUnavailable) {
            Button("重新尝试"){model.captureUnavailable=false;pathEpoch &+= 1}
            Button("重新选择窗口"){model.captureUnavailable=false;model.select(nil)}
        } message: {
            Text("请检查电脑录屏权限，并确认目标窗口仍然可见。")
        }
        .sheet(item:$model.relayRestriction) { reason in
            RelayRecoverySheet(reason:reason,account:model.account) {
                model.relayRestriction=nil
                pathEpoch &+= 1
            } home: {
                model.select(nil)
            }
        }
        .sheet(isPresented: $membershipPrompt) {
            if let account=model.account {
                ProBenefitsSheet(skydiveRestricted:promptStatus?.SkydiveProOnly == true,fullscreenRestricted:promptStatus?.FullscreenProOnly == true,groupAvailable:promptStatus?.GroupAvailable == true,supportAvailable:promptStatus?.SupportAvailable != false,account:account)
            }
        }
    }
    private func watchDecorated(_ content: some View)->some View {content
        .onAppear { WristBridge.shared.phone = model }
        .onChange(of:model.historyAccount) { _,_ in WristBridge.shared.reset() }
        .onChange(of:watchDevice) { _,_ in WristBridge.shared.reset() }
        .onReceive(NotificationCenter.default.publisher(for:.wristVoice)) { note in
            guard let request = note.object as? WristVoiceRequest, !request.received,
                  voiceAccess == nil, !checkingBenefit, scene == .active, model.online, !settingsSheet,
                  model.target?.isDisplay == true, model.snapshot?.hostPlatform=="macos" || windowsSky,
                  !sky.enabled,!voice.recording,!voice.preparing,!holding,!phoneIME,!confirmSky,consentMode == nil else {return}
            request.received = true
            requestVoiceMode(fromWatch:request.pilot)
        }
        .task(id:"\(watchContext)|\(watchTask ?? "")|\(scene == .active)|\(pushRegistration.token)|\(model.historyAccount ?? "")|\(watchDirectory.removing.isEmpty)"){
            if !layoutTest && scene == .active && !settingsSheet && watchDirectory.removing.isEmpty {await refreshWatch()}
        }
        .task(id:watchContext){watchRoute.visibleDevice=watchDevice;watchRoute.visibleWindow=settingsSheet ? "" : model.target?.id ?? ""}
        .task(id:watchRoute.pending){guard let route=watchRoute.pending,model.account != nil else{return};watchRoute.pending=nil
            do{guard let pc=model.computers.first(where:{$0.pair.device?.uuidString.lowercased()==route.device})else{throw LinkError(locale.interfaceText("请重新选择任务窗口"))}
                if watchDevice != route.device{try model.switchTo(pc)}
                if route.window=="chat/"+route.task {model.enterChat(route.task);return}
                model.chatFocus=nil
                let wins=try await model.windows();guard let win=wins.first(where:{$0.id==route.window && ($0.watchHandle == route.task || $0.title.contains(route.task))})else{throw LinkError(locale.interfaceText("任务窗口已关闭或已更名"))};try await model.choose(win)
            }catch{announce(error.localizedDescription,kind:.notice)}}
        .sheet(isPresented:$watchSheet){NavigationStack{Form{
           watchToggle("completed",model.target?.watchHandle == nil ? "任务完成":"本轮回复完成")
           watchToggle("approval","需要审批或确认")
           watchToggle("input","需要补充信息")
           watchToggle("failure","任务失败")
           if !watchStatus.isEmpty{Text(watchStatus)}
        }.navigationTitle(locale.interfaceText("需要我时提醒")).task{await refreshWatch()}}.presentationDetents([.medium,.large])}
    }
    private func refreshWorkspace() async {
            guard model.chatFocus==nil, scene != .background, model.relayRestriction == nil, !model.captureUnavailable else { return }
            #if DEBUG && canImport(SharkPeer)
            if ProcessInfo.processInfo.arguments.contains("--measure-first-frame") {
                guard let pairing=model.pairing else {print("first-frame: unpaired");return}
                do {
                    let isolated = ProcessInfo.processInfo.arguments.contains("--motion-fixture")
                    let windows=try await model.windows().filter { $0.outsideCurrentSpace != true && (!isolated || $0.title=="Sharkode isolated benchmark") }
                    if isolated && windows.isEmpty { print("motion fixture missing");return }
                    let soak = ProcessInfo.processInfo.arguments.contains("--observe-video-minute")
                    for (i,w) in Array(windows.prefix(soak ? 1 : 2)).enumerated() {
                        let start=ProcessInfo.processInfo.systemUptime
                        var previous:Double?, gaps=[Double]()
                        var received=false
                        for try await state in CloudTransport.frames(pairing,window:w.id,reading:{(false,false,true)}) {
                            guard !Task.isCancelled else{return}
                            if state.frame != nil {
                                let tick=ProcessInfo.processInfo.systemUptime
                                if let previous {gaps.append((tick-previous)*1000)}
                                previous=tick
                                if !received { print("first-frame window",i+1,"ms",Int((ProcessInfo.processInfo.systemUptime-start)*1000));received=true }
                                if ProcessInfo.processInfo.systemUptime-start > (soak ? 65 : 10) {
                                    if isolated, !gaps.isEmpty {
                                        print("motion batches",gaps.count,"p95 ms",Int(gaps.sorted()[Int(Double(gaps.count)*0.95)]),"over100",gaps.filter{$0>100}.count,"max ms",Int(gaps.max() ?? 0))
                                    }
                                    print("first-frame observation completed",i+1); break
                                }
                            }
                        }
                    }
                } catch {print("first-frame:",error.localizedDescription)}
                print("first-frame done");return
            }
            if ProcessInfo.processInfo.arguments.contains("--verify-cellular") || ProcessInfo.processInfo.arguments.contains("--verify-direct") {
                guard let pairing=model.pairing else { print("Sharkode probe: no paired computer");return }
                UIApplication.shared.isIdleTimerDisabled=true; defer {UIApplication.shared.isIdleTimerDisabled=false}
                print("Sharkode probe: direct media only")
                do {
                    let targets=try await model.windows().filter { $0.outsideCurrentSpace != true }
                    let w=targets.first(where:{$0.title=="Sharkode Preview QA"}) ?? targets.first
                    var videoSeen=false
                    try await DirectPreview.stream(pairing,window:w?.id) { s in
                        if !videoSeen,let h=s.frame?.avcPayload {videoSeen=true;print("Sharkode direct H264 frame bytes",h.count)}
                    }
                } catch { print("Sharkode probe ended:",error.localizedDescription) }
                return
            }
            #endif
            if model.target == nil {
                await model.restoreTarget(); return
            }
            var failures=0
            while !Task.isCancelled {
                let before=model.lastFrameAt
                await model.refresh(beforeReveal: prepareViewingWave)
                if model.relayRestriction != nil || model.captureUnavailable { return }
                if model.online || model.lastFrameAt != before{failures=0}else{failures=min(4,failures+1)}
                let delay=failures==0 ? 160:min(5000,500*(1<<(failures-1)))
                try? await Task.sleep(for:.milliseconds(delay))
            }
    }


}

// Decode small thumbnails away from the UI thread. Many windows share an app icon.
private actor WindowIconCache {
    static let shared = WindowIconCache()
    private let images = NSCache<NSData, UIImage>()
    init() { images.countLimit = 120; images.totalCostLimit = 6 * 1024 * 1024 }
    func icon(for data: Data) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        let key = data as NSData
        if let image = images.object(forKey: key) { return image }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 96,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let image = UIImage(cgImage: thumbnail)
        images.setObject(image, forKey: key, cost: thumbnail.bytesPerRow * thumbnail.height + data.count)
        return image
    }
}
private struct WindowIcon: View {
    let target: WindowTarget?
    let size: CGFloat
    @State private var icon: UIImage?
    var body: some View {
        Group {
            if let icon {
                Image(uiImage: icon).resizable().scaledToFit()
            } else {
                Image(systemName: target?.isDisplay == true ? "display" : "rectangle.on.rectangle").font(.system(size: size * 0.68))
                    .frame(width: size, height: size).background(Station.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
            .task(id: target?.icon) {
                icon = nil
                guard let bytes = target?.icon else { return }
                let image = await WindowIconCache.shared.icon(for: bytes)
                if !Task.isCancelled { icon = image }
            }
    }
}
struct WindowRowLabel: View {
    let name: String
    let subtitle: String

    init(app: String, title: String?, computer: String? = nil) {
        let application=app.trimmingCharacters(in:.whitespacesAndNewlines)
        let window=(title ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
        let primary=application.isEmpty ? window : application
        name=primary
        subtitle=[window == primary ? "" : window, computer ?? ""]
            .filter { !$0.isEmpty }.joined(separator:" · ")
    }

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text(verbatim:name).font(.body.weight(.medium)).foregroundStyle(Color.primary).lineLimit(2)
            if !subtitle.isEmpty {
                Text(verbatim:subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
            }
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children:.combine)
    }
}

private struct WindowPicker: View {
    @Environment(\.locale) private var locale
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var refresh = 0
    var floating=false
    var close:(()->Void)?=nil
    var pin:((WindowTarget)->Void)?=nil
    private func finish(){if let close {close()} else {dismiss()}}
    @State private var windows: [WindowTarget] = []
    @State private var query = ""
    @State private var opening: String?
    @State private var loading = true
    @State private var note = ""
    var body: some View {
        NavigationStack {
            List {
                if let close {
                    Section {
                        HStack {
                            Text("工作区").font(.title2.bold())
                            Spacer()
                            Button(action:close){Image(systemName:"xmark").frame(width:44,height:44)}.accessibilityLabel("收起工作区")
                        }
                        ForEach(model.computers) { computer in
                            Button {
                                do {try model.switchTo(computer);finish()} catch {note=error.localizedDescription}
                            } label:{
                                HStack {Label(computer.displayName,systemImage:"laptopcomputer");Spacer()
                                    if model.computers.first?.id==computer.id {Image(systemName:"checkmark")}}
                            }.disabled(model.computers.first?.id==computer.id || opening != nil)
                        }
                    }
                }
                Section { Button { model.select(PhoneModel.desktop); finish() } label: {
                    Label(locale.interfaceText("查看主屏幕"), systemImage: "display")
                }
                    if model.privacyAllowed != nil, model.target != nil || model.privacyActive {
                        Button {
                            Task {
                                do { try await model.togglePrivacy(); note = "" }
                                catch { note = error.localizedDescription }
                            }
                        } label: {
                            HStack {
                                Label(model.privacyActive ? "关闭隐私屏" : "开启隐私屏", systemImage: model.privacyActive ? "eye" : "eye.slash")
                                    .layoutPriority(1)
                                Spacer(minLength: 6)
                                Text("退出键 \(model.privacyExitKey)").font(.footnote).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.trailing)
                            }
                        }.disabled(model.changingPrivacy || loading)
                    }
                    ForEach(windows.filter { $0.isDisplay }) { screen in
                        Button { model.select(screen); finish() } label: {
                            Label(screen.app + " · " + screen.title, systemImage: "display.2")
                        }.disabled(model.sending || opening != nil)
                    }
                    Button { model.select(nil);finish() } label: {
                        Label(locale.interfaceText("返回主页"),systemImage:"house.fill")
                    }.disabled(model.sending || opening != nil)
                    Button { refresh += 1 } label: {
                        Label(locale.interfaceText("刷新窗口列表"), systemImage: "arrow.clockwise")
                    }.disabled(loading || opening != nil)
                }
                Section {
                    if loading { StationLoading(label:"正在读取电脑窗口", inline:true) }
                    if !note.isEmpty { Text(locale.interfaceText(note)).foregroundStyle(.secondary) }
                    let results = windows.filter { !$0.isDisplay && (query.isEmpty || ($0.app + " " + $0.title).localizedCaseInsensitiveContains(query)) }
                    let groups = close == nil ? [results] : [results.filter{$0.watchHandle != nil},results.filter{$0.watchHandle == nil}]
                    if !loading && note.isEmpty && !query.isEmpty && results.isEmpty { Text(locale.interfaceText("没有找到匹配的窗口")).foregroundStyle(.secondary) }
                    ForEach(groups.indices,id:\.self) { group in
                    if groups.count>1 && !groups[group].isEmpty {
                        Label(group==0 ? "AI 任务窗口":"应用窗口",systemImage:group==0 ? "sparkles":"macwindow")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    ForEach(groups[group]) { item in
                        HStack {
                        Button {
                            opening = item.id
                            Task {
                                defer { opening = nil }
                                do { try await model.choose(item); finish() }
                                catch { note = error.localizedDescription }
                            }
                        } label: {
                            HStack(spacing: 14) {
                                WindowIcon(target: item, size: 30)
                                VStack(alignment: .leading, spacing: 4) {
                                    WindowRowLabel(app:item.app,title:item.title)
                                    if item.outsideCurrentSpace == true { Text(locale.interfaceText("点选后在 Mac 上切换到此窗口")).font(.caption2).foregroundStyle(.secondary) }
                                }
                                Spacer()
                                if opening == item.id { StationSignal() } else if item.id == model.target?.id { Image(systemName: "checkmark") }
                            }
                        }.buttonStyle(.borderless).disabled(opening != nil)
                        if let pin,item.id != model.target?.id,item.outsideCurrentSpace != true {
                            Button { pin(item) } label:{ Image(systemName:"rectangle.split.2x1").frame(width:44,height:44) }
                                .buttonStyle(.borderless).disabled(opening != nil).accessibilityLabel("并排预览")
                        }
                        }
                    }
                }
            }
            }
            .scrollContentBackground(close == nil ? .automatic : .hidden)
            .background(close == nil ? Color.clear:Color.primary.opacity(0.035))
            .toolbar(.hidden, for:.navigationBar)
            .searchable(text:$query,prompt:Text(locale.interfaceText("应用或窗口标题")))
            .task(id: refresh) { await load() }
        }.tint(.primary)
         .stationHalfSheet()
         .presentationContentInteraction(floating ? .scrolls : .resizes)
         .interactiveDismissDisabled(opening != nil)
         .accessibilityAction(.escape) { if opening == nil { finish() } }
    }
    private func load() async {
        do {
            loading = true
            let result = try await model.windows()
            guard !Task.isCancelled else { return }
            windows = result
            note = windows.isEmpty ? "请先在电脑上打开目标窗口，再刷新列表。" : ""
        } catch { note = "无法读取窗口列表，请检查电脑连接后重试。" }
        loading = false
    }
}


private struct ConnectionProgressCard: View {
    @ObservedObject var progress: ConnectionProgress
    let policy: String
    let loading: Bool
    let display: Bool
    let note: String
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var shown = false
    @State private var since = ContinuousClock.now

    private var title: String {
        if !loading {return "画面已连接"}
        if progress.paths[.relay]?.phase == 4 {return "中转已连接，等待电脑画面"}
        if progress.waitingForFrame {return "正在等待首帧"}
        return display ? "正在连接屏幕" : "正在连接窗口"
    }

    var body: some View {
        ZStack {
            if shown {
                VStack(alignment:.leading,spacing:12) {
                    HStack(spacing:10) {
                        if loading { StationSignal() }
                        else { Image(systemName:"checkmark.circle.fill").foregroundStyle(.mint) }
                        Text(locale.interfaceText(title)).font(.headline)
                        Spacer(minLength:0)
                    }
                    Rectangle().fill(.white.opacity(0.14)).frame(height:1)
                    ForEach(progress.displayedPaths,id:\.self) { path in
                        line(path,progress.paths[path] ?? .init(phase:0,ms:0))
                    }
                    if progress.paths[.relay]?.ms ?? 0 > 0 {
                        Text(locale.interfaceText("中转延迟仅计手机至服务器")).font(.caption2).foregroundStyle(.secondary)
                    }
                    if loading && !progress.statusNote(note).isEmpty {
                        Text(locale.interfaceText(progress.statusNote(note))).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                .font(.subheadline).foregroundStyle(.white).environment(\.colorScheme,.dark)
                .padding(18).frame(maxWidth:354)
                .background(.ultraThickMaterial,in:RoundedRectangle(cornerRadius:24,style:.continuous))
                .environment(\.colorScheme,.dark)
                .overlay {RoundedRectangle(cornerRadius:24,style:.continuous).strokeBorder(.white.opacity(0.15))}
                .shadow(color:.black.opacity(0.16),radius:16,y:6)
                .padding(.horizontal,20).transition(.opacity)
            }
        }
        .animation(reduce ? nil : .easeOut(duration:0.16),value:shown)
        .task(id:loading) {
            if loading {
                do {try await Task.sleep(for:.milliseconds(progress.restoringPeer ? 750 : 180))} catch {return}
                since = .now
                shown = true
            } else if shown {
                if since.duration(to:.now) > .milliseconds(350) {
                    do {try await Task.sleep(for:.milliseconds(620))} catch {return}
                }
                shown = false
            }
        }
    }

    @ViewBuilder private func lineTitle(_ path: ConnectionProgress.Path, manual: Bool) -> some View {
        let title = Text(locale.interfaceText(path.title)).minimumScaleFactor(0.8)
        if manual {
            let badge = Text(locale.interfaceText("手动地址"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.mint)
                .padding(.horizontal,6).padding(.vertical,2)
                .background(.mint.opacity(0.15),in:Capsule())
            ViewThatFits(in:.horizontal) {
                HStack(spacing:6) {
                    title
                    badge
                }.fixedSize(horizontal:true,vertical:false)
                VStack(alignment:.leading,spacing:3) {
                    title
                    badge
                }
            }
        } else {
            title
        }
    }

    private func line(_ path: ConnectionProgress.Path, _ item: ConnectionProgress.Sample) -> some View {
        let idle = item.phase == 0
        let failed = item.phase == 1, checking = item.phase == 2
        let standby = progress.idleLabel(path,policy:policy)
        let label = idle ? standby : item.phase == 5 ? "不可用" : failed ? "未连通" : checking ? "探测中" : item.phase == 4 ? "已连接" : "可用"
        let color:Color = idle || item.phase == 5 ? .white.opacity(0.58) : failed ? .orange : checking ? .white.opacity(0.72) : .mint
        return HStack(spacing:7) {
            Image(systemName:path == .node ? "server.rack" : path == .relay ? "cloud" : path == .lan ? "network" : "point.3.connected.trianglepath.dotted")
                .frame(width:20).foregroundStyle(.secondary)
            lineTitle(path,manual:item.phase == 4 && item.manual == true)
            Spacer(minLength:2)
            if item.ms > 0 { Text("\(item.ms) ms").monospacedDigit().font(.caption) }
            if idle || item.phase == 5 {Image(systemName:item.phase == 5 ? "lock" : "minus").font(.caption).foregroundStyle(color)}
            else if checking {ProgressView().controlSize(.mini).tint(.white)}
            else {Image(systemName:failed ? "xmark.circle" : "checkmark.circle.fill").foregroundStyle(color)}
            Text(locale.interfaceText(label)).font(.caption.weight(.medium)).foregroundStyle(color)
        }.accessibilityElement(children:.combine)
    }
}

struct StationSignal: View {
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        TimelineView(.animation(minimumInterval:1.0/24,paused:reduce)) { clock in
            let t = reduce ? 0 : clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:1.4) / 1.4
            HStack(spacing:2.5) {
                ForEach(0..<5) { i in
                    let crest = (1 + cos((t - Double(i)*0.14)*2*Double.pi))*0.5
                    Capsule().fill(.primary.opacity(0.36+0.60*crest)).frame(width:2.5,height:4+9*crest)
                }
            }.frame(width:24,height:16)
        }.accessibilityHidden(true)
    }
}

struct StationLoading: View {
    @Environment(\.locale) private var locale
    let label: String
    var inline = false
    var body: some View {
        HStack(spacing:10) {
            StationSignal()
            Text(locale.interfaceText(label)).font(.subheadline.weight(.medium))
        }.padding(.horizontal,inline ? 0 : 14).padding(.vertical,inline ? 4 : 9)
         .background { if !inline { Capsule().fill(.regularMaterial) } }
         .accessibilityElement(children:.combine)
    }
}

private struct FocusBrackets: Shape {
    func path(in b:CGRect)->Path {
        var path=Path()
        for x in [b.minX,b.maxX] { for y in [b.minY,b.maxY] {
            path.move(to:.init(x:x+(x==b.minX ? 5 : -5),y:y))
            path.addLine(to:.init(x:x,y:y));path.addLine(to:.init(x:x,y:y+(y==b.minY ? 5 : -5)))
        } };return path
    }
}
struct HomeFocusTitle: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var scene
    @ScaledMetric(relativeTo:.largeTitle) private var size:CGFloat=43
    @Namespace private var motion
    @State private var focus=0
    private let words=["AI","keep","working,","you","keep","moving."]
    var body:some View {
        VStack(alignment:.leading,spacing:1) {
            ForEach(0..<3) { row in
                HStack(alignment:.firstTextBaseline,spacing:7) { ForEach([0..<2, 2..<3, 3..<6][row],id:\.self) { i in
                    Text(verbatim:words[i]).font(.custom(i==2 ? "Georgia-Italic":"Georgia",fixedSize:min(48,size)))
                        .tracking(-1.8).foregroundStyle(i==2 ? (scheme == .dark ? Color(red:0.77,green:0.83,blue:0.75) : Color(red:0.31,green:0.35,blue:0.31)) : Color.primary)
                        .opacity(reduced || i==focus ? 1:0.7).blur(radius:reduced || i==focus ? 0:1.8)
                        .overlay { if !reduced && focus==i { FocusBrackets().stroke(Color(red:0.47,green:0.53,blue:0.42),lineWidth:1)
                            .padding(.horizontal,-3).matchedGeometryEffect(id:"focus",in:motion) } }
                } }
            }
        }.accessibilityElement(children:.ignore).accessibilityLabel(Text(verbatim: words.joined(separator: " ")))
        .task(id:"\(reduced)-\(scene)") {
            guard !reduced,scene != .background else{return}
            do { while !Task.isCancelled {try await Task.sleep(for:.seconds(2));withAnimation(.easeInOut(duration:0.46)){focus=(focus+1)%6}} } catch {}
        }
    }
}
struct StationSheetSurface: View {
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast

    // Keep the type and dividers at full contrast. Only lighten the surfaces below them.
    static var row: some View { StationSheetField() }
    private struct StationSheetField: View {
        @Environment(\.accessibilityReduceTransparency) private var solid
        @Environment(\.colorSchemeContrast) private var contrast
        var body: some View {
            Color(uiColor: .secondarySystemGroupedBackground)
                .opacity(solid ? 1 : (contrast == .increased ? 0.84 : 0.64))
        }
    }
    var body: some View {
        if solid { Color(uiColor: .systemGroupedBackground) }
        else if contrast == .increased { Rectangle().fill(.regularMaterial) }
        else if #available(iOS 26.0, *) {
            // The system sheet already supplies glass. Leave this content layer clear.
            Station.paper.opacity(0.035)
        } else {
            Rectangle().fill(.ultraThinMaterial).opacity(0.48)
        }
    }
}
extension View {
    func stationGlassList()->some View {
        scrollContentBackground(.hidden)
            .toolbarBackground(.hidden,for:.navigationBar)
    }
    func stationTallSheet()->some View {
        presentationDetents([.fraction(0.93)]).presentationDragIndicator(.visible)
    }
    func stationHalfSheet()->some View {
        presentationDetents([.medium,.fraction(0.93)]).presentationDragIndicator(.visible)
    }
}

private struct SettingsLikePress:ButtonStyle {
    var onPress:(()->Void)?=nil
    func makeBody(configuration:Configuration)->some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.95:1).opacity(configuration.isPressed ? 0.65:1)
            .onChange(of:configuration.isPressed){_,pressed in if pressed {onPress?()} }
    }
}
// One optical grid for the folder and both fullscreen states.
struct ReminderBell: View {
    @Environment(\.locale) private var locale
    let defaults:UserDefaults
    let account:String
    let active:Bool
    let available:Bool
    @Binding var showingTip:Bool
    let open:()->Void
    @State private var configureAfterDismiss=false

    static func seenKey(_ account:String)->String {
        "Sharkode.reminderTip.v1."+SentHistory.digest(account)
    }

    private var key:String {Self.seenKey(account)}
    private func markSeen(){defaults.set(true,forKey:key)}

    var body:some View {
        Button {
            markSeen()
            open()
        } label:{
            Image(systemName:active ? "bell.fill":"bell")
                .font(.system(size:21,weight:.regular))
                .frame(width:44,height:40).contentShape(Rectangle())
        }
        .accessibilityLabel(locale.interfaceText("需要我时提醒"))
        .accessibilityIdentifier("task-reminder")
        .accessibilityAddTraits(active ? .isSelected:[])
        .task(id:[available,active]) {
            if active && !defaults.bool(forKey:key) {markSeen()}
            guard available,!active else {showingTip=false;return}
            guard !defaults.bool(forKey:key) else {return}
            // Wait for the picker and the first-frame transition to finish.
            do {try await Task.sleep(for:.milliseconds(600))} catch {return}
            guard !Task.isCancelled,!defaults.bool(forKey:key) else {return}
            showingTip=true
        }
        .popover(isPresented:$showingTip,attachmentAnchor:.rect(.bounds)) {
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text(locale.interfaceText("任务提醒")).font(.headline)
                    Spacer()
                    Button {showingTip=false} label:{
                        Image(systemName:"xmark.circle.fill").font(.title3)
                            .foregroundStyle(.secondary).frame(width:32,height:32)
                    }.buttonStyle(.plain).accessibilityLabel(locale.interfaceText("关闭"))
                }
                Text(locale.interfaceText("点铃铛，就能选择在任务完成、需要审批或补充信息时收到提醒。"))
                    .font(.subheadline).foregroundStyle(.primary).fixedSize(horizontal:false,vertical:true)
                Button(locale.interfaceText("设置提醒")){
                    configureAfterDismiss=true
                    showingTip=false
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            }
            .padding(18).frame(idealWidth:274,maxWidth:296)
            // Let the system draw a single material across the popover and its arrow.
            .presentationCompactAdaptation(.popover)
            .onAppear {markSeen()}
            .onDisappear {
                if configureAfterDismiss {
                    configureAfterDismiss=false
                    if available {open()}
                }
            }
        }
    }
}

private struct DesktopActionIcon: View {
    enum Kind { case addFile, expand, collapse }
    let kind:Kind

    var body:some View {
        Path { path in
            if kind == .addFile {
                path.move(to:CGPoint(x:4,y:4))
                path.addLine(to:CGPoint(x:8,y:4))
                path.addCurve(to:CGPoint(x:12,y:6.5),control1:CGPoint(x:10,y:4),control2:CGPoint(x:10,y:6.5))
                path.addLine(to:CGPoint(x:20,y:6.5))
                path.addQuadCurve(to:CGPoint(x:22,y:8.5),control:CGPoint(x:22,y:6.5))
                path.addLine(to:CGPoint(x:22,y:18))
                path.addQuadCurve(to:CGPoint(x:20,y:20),control:CGPoint(x:22,y:20))
                path.addLine(to:CGPoint(x:4,y:20))
                path.addQuadCurve(to:CGPoint(x:2,y:18),control:CGPoint(x:2,y:20))
                path.addLine(to:CGPoint(x:2,y:6))
                path.addQuadCurve(to:CGPoint(x:4,y:4),control:CGPoint(x:2,y:4))
                path.closeSubpath()
                path.move(to:CGPoint(x:9,y:13)); path.addLine(to:CGPoint(x:15,y:13))
                path.move(to:CGPoint(x:12,y:10)); path.addLine(to:CGPoint(x:12,y:16))
            } else {
                let edge:CGFloat = kind == .expand ? 3 : 9
                let tip:CGFloat = 12-edge
                for x in [CGFloat(1),-1] {
                    for y in [CGFloat(1),-1] {
                        func point(_ a:CGFloat,_ b:CGFloat)->CGPoint {
                            CGPoint(x:12+x*(a-12),y:12+y*(b-12))
                        }
                        path.move(to:point(tip,edge))
                        path.addArc(tangent1End:point(edge,edge),tangent2End:point(edge,tip),radius:2.5)
                        path.addLine(to:point(edge,tip))
                    }
                }
            }
        }
        .stroke(style:StrokeStyle(lineWidth:kind == .addFile ? 1.55:1.9,lineCap:.round,lineJoin:.round))
        .frame(width:24,height:24)
        .frame(width:44,height:40).contentShape(Rectangle())
    }
}

private struct NotebookInputIcon: View {
    let active:Bool
    var body:some View {
        Image(systemName:"keyboard").font(.system(size:20,weight:.regular))
            .overlay(alignment:.bottomTrailing){
                Image(systemName:"cursorarrow").font(.system(size:10,weight:.medium))
                    .padding(1).background(Station.paper,in:Circle()).offset(x:3,y:4)
            }.opacity(active ? 0.7:1)
    }
}

// Keyboard notifications can arrive inside a disabled UIKit animation transaction.
// Drive header and video layout from the same clock, including interrupted transitions.
@MainActor private final class InputViewport: NSObject, ObservableObject {
    @Published private(set) var progress:CGFloat=0
    private var link:CADisplayLink?
    private var start=0.0, duration=0.0
    private var source:CGFloat=0, destination:CGFloat=0
    private(set) var expandedHeight:CGFloat=0
    func move(to target:CGFloat,height:CGFloat=0,seconds:Double){
        link?.invalidate();link=nil
        if target==1 {expandedHeight=height}
        source=progress;destination=target
        duration=seconds*Double(abs(target-source))
        guard duration>0 else {progress=target;return}
        start=0
        let timer=CADisplayLink(target:self,selector:#selector(step(_:)))
        let hz=Float(UIScreen.main.maximumFramesPerSecond)
        timer.preferredFrameRateRange=CAFrameRateRange(minimum:min(60,hz),maximum:hz,preferred:hz)
        link=timer;timer.add(to:.main,forMode:.common)
    }
    @objc private func step(_ timer:CADisplayLink){
        if start==0 {start=timer.timestamp}
        let t=CGFloat(min(1,max(0,(timer.targetTimestamp-start)/duration)))
        if t>=1 {timer.invalidate();link=nil;progress=destination;return}
        progress=source+(destination-source)*t*t*(3-2*t)
    }
}

private struct DuoHeights: Equatable {
    var video:CGFloat=0
    var deck:CGFloat=0
}
private struct DuoInputBounds: PreferenceKey {
    static let defaultValue=DuoHeights()
    static func reduce(value:inout DuoHeights,nextValue:()->DuoHeights){
        let heights=nextValue()
        if heights.video>0 {value=heights}
    }
}

private struct PadHeight: PreferenceKey {
    static let defaultValue:CGFloat=0
    static func reduce(value:inout CGFloat,nextValue:()->CGFloat){ value=max(value,nextValue()) }
}

// VoicePill owns its material. Only the expanded touchpad needs a backdrop.
private struct TouchpadBackdrop:View {
    let expandedHeight:CGFloat
    let compact,solid:Bool
    var body:some View {
        let foot:CGFloat = compact ? 5 : 12
        let shape=RoundedRectangle(cornerRadius:24,style:.continuous)
        ZStack {
            if solid {shape.fill(Color(uiColor:.secondarySystemBackground))}
            else if #available(iOS 26.0,*) {Color.clear.glassEffect(.clear,in:shape)}
            else {shape.fill(.ultraThinMaterial)}
            shape.strokeBorder(.white.opacity(0.22),lineWidth:1)
        }
        .frame(height:max(1,expandedHeight-foot-3))
        .padding(.horizontal,15).padding(.bottom,foot)
    }
}

private struct PhoneBulletin: Codable, Identifiable {
    let revision: UInt64
    let title, body: String
    var frequency: String? = nil
    var markdown: String? = nil
    var id: UInt64 { revision }
}

private struct PhoneAnnouncementBanner: ViewModifier {
    let quiet: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("Sharkode.announcement.dismissed") private var dismissed = ""
    @State private var current: PhoneBulletin?
    @State private var detail: PhoneBulletin?
    @AppStorage("Sharkode.announcement.seen") private var seen = ""
    @State private var sessionSeen: UInt64?
    @State private var visible: UInt64?
    private func shouldShow(_ n: PhoneBulletin) -> Bool {
        if visible == n.id { return true }
        if n.frequency == "launch" { return sessionSeen != n.id }
        return dismissed != String(n.id) && seen != String(n.id)
    }
    private func markSeen(_ n: PhoneBulletin) {
        sessionSeen = n.id
        if n.frequency != "launch" { seen = String(n.id) }
    }
    private func dismiss(_ n:PhoneBulletin) {
        markSeen(n)
        if n.frequency != "launch" { dismissed = String(n.id) }
        visible=nil
        detail=nil
    }
    func body(content: Content) -> some View {
        content.overlay(alignment:.top) {
            if let n=current, shouldShow(n), !quiet, phase == .active {
                HStack(spacing:8){
                    Button {
                        detail=n
                    } label:{
                        HStack(spacing:12){
                            Image("PulseMark").renderingMode(.template).resizable().scaledToFit().frame(width:30,height:30)
                            VStack(alignment:.leading,spacing:3){
                                Text(verbatim:n.title).font(.headline).lineLimit(1)
                                Text(verbatim:n.body).font(.subheadline).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                            }
                            Spacer(minLength:2)
                        }.contentShape(Rectangle())
                    }
                    Button { dismiss(n) } label:{ Image(systemName:"xmark").font(.system(size:13,weight:.semibold)).frame(width:44,height:44) }.accessibilityLabel(Text("关闭"))
                }.buttonStyle(.plain).foregroundStyle(.white).padding(.leading,16).padding(.trailing,3).padding(.vertical,5)
                 .background(Color(white:0.09),in:RoundedRectangle(cornerRadius:21,style:.continuous))
                 .onAppear { visible=n.id; markSeen(n) }.id(n.id)
                 .padding(.horizontal,16).padding(.top,4).transition(.move(edge:.top).combined(with:.opacity))
            }
        }.animation(reduceMotion ? nil : .easeOut(duration:0.22),value:current?.id)
        .onChange(of: phase) { _, next in if next == .background { visible = nil } }
        .onReceive(WatchRoute.shared.$bulletin) { bulletin in
            guard let bulletin else { return }
            let opened = current.flatMap { $0.id == bulletin.id ? $0 : nil } ?? bulletin
            markSeen(opened)
            visible=nil
            detail = opened
            WatchRoute.shared.bulletin = nil
        }
        .sheet(item:$detail){ n in
            VStack(spacing:18){
                Image("SharkodeWordmark").renderingMode(.template).resizable().scaledToFit().frame(height:30).accessibilityLabel("Sharkode")
                ScrollView {
                    VStack(spacing:16) {
                        Text(verbatim:n.title).font(.title2.bold()).multilineTextAlignment(.center)
                        Group {
                            if let markdown=n.markdown, let formatted=try? AttributedString(markdown:markdown,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace)) {
                                Text(formatted)
                            } else { Text(verbatim:n.body) }
                        }.font(.body).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(maxWidth:.infinity)
                }
                Button { dismiss(n) } label:{Text("关闭").frame(maxWidth:.infinity).padding(.vertical,12)}.buttonStyle(.borderedProminent).tint(Color(white:0.1))
            }.padding(24).padding(.top,12).presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
        }
        .task(id:phase){
            guard phase == .active else{return}
            while !Task.isCancelled {
                if let url=URL(string:"https://"+SharkodeService.activeHost+"/v1/announcements/ios"){
                    var req=URLRequest(url:url);req.timeoutInterval=8;req.cachePolicy = .reloadIgnoringLocalCacheData
                    if let (data,res)=try? await URLSession.shared.data(for:req),!Task.isCancelled {
                        switch (res as? HTTPURLResponse)?.statusCode {
                        case 204:current=nil
                        case 200:if let next=try? JSONDecoder().decode(PhoneBulletin.self,from:data){if detail?.id == next.id { detail=next };current=next}
                        default:break
                        }
                    }
                }
                do{try await Task.sleep(for:.seconds(90))}catch{return}
            }
        }
    }
}

struct WatchLink:Equatable{let device,window,task:String}
@MainActor final class WatchRoute:ObservableObject{static let shared=WatchRoute();@Published var pending:WatchLink?; @Published fileprivate var bulletin:PhoneBulletin?;var visibleDevice="",visibleWindow=""}
@MainActor final class WatchNotifications:NSObject,UIApplicationDelegate,UNUserNotificationCenterDelegate{
    final class Registration: ObservableObject { @Published var token = "" }
    static let registration = Registration()
    private static var failure=false
    func application(_ application:UIApplication,didFinishLaunchingWithOptions options:[UIApplication.LaunchOptionsKey:Any]?=nil)->Bool{UNUserNotificationCenter.current().delegate=self;WristBridge.shared.start();return true}
    static var environment:String{
        // Development-signed Release builds also use the sandbox.
        if let url=Bundle.main.url(forResource:"embedded",withExtension:"mobileprovision"),
           let raw=try? Data(contentsOf:url),let begin=raw.range(of:Data("<?xml".utf8)),
           let end=raw.range(of:Data("</plist>".utf8),in:begin.lowerBound..<raw.endIndex),
           let profile=(try? PropertyListSerialization.propertyList(from:raw.subdata(in:begin.lowerBound..<end.upperBound),options:[],format:nil)) as? [String:Any],
           let ent=profile["Entitlements"] as? [String:Any], let env=ent["aps-environment"] as? String{return env}
        return "production"
    }
    static func token()async throws->String{
        guard try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) else{throw LinkError(Locale.current.interfaceText("请先在系统设置中允许通知"))}
        failure=false;UIApplication.shared.registerForRemoteNotifications()
        for _ in 0..<80{if !registration.token.isEmpty{return registration.token};if failure{break};try await Task.sleep(for:.milliseconds(125))}
        throw LinkError(Locale.current.interfaceText("暂时无法注册推送，请稍后重试"))
    }
    func application(_ application:UIApplication,didRegisterForRemoteNotificationsWithDeviceToken token:Data){Self.registration.token=token.map{String(format:"%02x",$0)}.joined()}
    func application(_ application:UIApplication,didFailToRegisterForRemoteNotificationsWithError error:Error){Self.failure=true;Self.registration.token=""}
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let payload = content.userInfo
        let link: WatchLink?
        if let device = payload["device"] as? String, let window = payload["window"] as? String, let task = payload["task"] as? String {
            link = WatchLink(device: device, window: window, task: task)
        } else { link = nil }
        let bulletin = (payload["systemNotice"] as? NSNumber).map {
            PhoneBulletin(revision: $0.uint64Value, title: content.title, body: content.body)
        }
        // UIKit resumes scene restoration from this callback. Finish on the main queue even for unknown payloads.
        DispatchQueue.main.async {
            defer { completionHandler() }
            if let bulletin { WatchRoute.shared.bulletin = bulletin }
            else if let link { WatchRoute.shared.pending = link }
        }
    }
    nonisolated func userNotificationCenter(_ center:UNUserNotificationCenter,willPresent notification:UNNotification)async->UNNotificationPresentationOptions{
        let fields=notification.request.content.userInfo
        if let device=fields["device"] as? String,let task=fields["task"] as? String,
           let kind=fields["kind"] as? String, let id=fields["eventID"] as? String {
            await WatchIsland.received(device:device,task:task,kind:kind,id:id,source:fields["source"] as? String ?? "")
        }
        return [.banner,.sound]
    }
}

@MainActor
private final class PhoneAttachments: ObservableObject {
    struct Destination {
        let pair:Pairing
        let instance:UUID
        let window:WindowTarget
        let revision:Int
    }
    enum Help {
        case connection, network, update
        init?(_ error: Error) {
            if error is HostDidNotAnswer { self = .connection }
            else if let network = error as? URLError, [.timedOut, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost].contains(network.code) { self = .network }
            else { return nil }
        }
        var steps: String {
            switch self {
            case .connection: return "在接收文件的电脑上打开 Sharkode，确认已绑定这台 iPhone，并打开「允许远程连接」。保持电脑唤醒。回到手机，等原窗口恢复实时画面后，再选一次文件。"
            case .network: return "检查手机和电脑都能联网，保持电脑端 Sharkode 运行。等手机重新看到实时画面后，再选一次文件。"
            case .update: return "在电脑端 Sharkode 的设置中检查更新，更新后重新打开电脑端，再从手机连接原窗口并选择文件。"
            }
        }
    }
    final class Progress: ObservableObject {
        @Published var acknowledged: Int64 = 0
    }
    struct Item:Identifiable {
        let progress = Progress()
        let id=UUID()
        let name:String
        let size:Int64
        let dest:Destination
        var status="等待传输"
        var help: Help?
        var saved=false
        var detachable=false
    }
    @Published var items:[Item]=[]
    @Published var remaining = -1
    @Published var note="" { didSet { noteHelp = nil } }
    @Published var noteHelp: Help?
    @Published var busy=false
    @Published private(set) var uploading = false
    @Published private(set) var activeID: UUID?
    private(set) var destination:Destination?
    private var job:Task<Void,Never>?

    func open(_ model:PhoneModel) {
        guard !busy else {return}
        destination=nil
        if let pair=model.pairing, let instance=model.snapshot?.instance, let window=model.target, model.online {
            destination=Destination(pair:pair,instance:instance,window:window,revision:model.attachmentRevision)
        }
        note=destination == nil ? "请先连接电脑窗口。" : ""
        if destination == nil { noteHelp = .connection }
    }

    private func call(_ item:Item,_ op:String,offset:Int64=0,bytes:Data?=nil) async throws -> String {
        let d=item.dest
        let packet=AttachmentPacket(id:item.id,instance:d.instance,window:d.window.id,windowTitle:d.window.title,name:item.name,size:item.size,offset:offset,operation:op,bytes:bytes)
        // Every retried operation is idempotent for this transfer ID and offset.
        for attempt in 0...1 {
            do {
                let reply=try await CloudTransport.exchange(.attachment(packet),pairing:d.pair)
                guard let result=reply.attachmentResult else {throw LinkError("请更新电脑端后重试。")}
                return result
            } catch let error as URLError where attempt==0 && [.timedOut,.networkConnectionLost].contains(error.code) {
                try Task.checkCancellation()
            }
        }
        throw LinkError("未收到电脑回执。")
    }

    func upload(_ urls:[URL], model:PhoneModel, temporary:Bool=false) {
        guard !busy, let dest=destination, !urls.isEmpty else {return}
        busy=true
        uploading=true
        job=Task {
            defer {
                if temporary {for url in urls {try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}}
                activeID=nil
                uploading=false
                busy=false;job=nil
            }
            do {
                let state=try await CloudTransport.exchange(.status,pairing:dest.pair)
                guard state.instance==dest.instance else {note="电脑连接已变化，请返回并重新选择窗口。";return}
                guard state.supportsAttachments==true else {note="当前电脑端不支持文件传输。";noteHelp = .update;return}
            } catch {note=error.localizedDescription;noteHelp=Help(error);return}
            for url in urls {
                if Task.isCancelled {break}
                if remaining == 0 { note="今日免费上传次数已用完，剩余文件未上传。北京时间零点重置。"; break }
                let access=url.startAccessingSecurityScopedResource()
                defer {if access {url.stopAccessingSecurityScopedResource()}}
                do {
                    let meta=try url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
                    guard meta.isRegularFile==true, let size=meta.fileSize else {throw LinkError("请选择普通文件。")}
                    let item=Item(name:url.lastPathComponent,size:Int64(size),dest:dest)
                    let index=items.count
                    activeID = item.id
                    items.append(item)
                    defer { activeID = nil }
                    do {
                        let file=try FileHandle(forReadingFrom:url)
                        defer {try? file.close()}
                        try Task.checkCancellation()
                        _=try await call(item,"begin")
                        items[index].status="正在上传"
                        var offset:Int64=0
                        while offset<item.size {
                            try Task.checkCancellation()
                            let chunk = try await Task.detached(priority: .utility) {
                                try file.read(upToCount: 262144)
                            }.value
                            try Task.checkCancellation()
                            guard let data=chunk,!data.isEmpty else {throw LinkError("文件读取中断。")}
                            _=try await call(item,"write",offset:offset,bytes:data)
                            offset+=Int64(data.count)
                            item.progress.acknowledged = offset
                        }
                        try Task.checkCancellation()
                        items[index].status="正在保存到电脑"
                        _=try await call(item,"finish")
                        if remaining > 0 {remaining -= 1}
                        items[index].saved=true
                        items[index].status="已传到电脑"
                        if dest.window.isDisplay { continue }
                        guard !Task.isCancelled,model.attachmentRevision==dest.revision,model.online,model.target?.id==dest.window.id else {
                            items[index].status="已传到电脑，可复制到剪贴板";continue
                        }
                        items[index].status="正在添加到窗口"
                        try await paste(item, at:index)
                    } catch {
                        items[index].status=items[index].saved ? "已传到电脑，请查看窗口" : Task.isCancelled ? "已取消" : error.localizedDescription
                        if !Task.isCancelled && !items[index].saved {items[index].help=Help(error)}
                        if !items[index].saved {Task { _ = try? await self.call(item,"cancel") }}
                    }
                } catch {note=url.lastPathComponent+" · "+error.localizedDescription}
            }
        }
    }
    private func paste(_ item:Item, at index:Int) async throws {
        let dest=item.dest
        var result=try await call(item,"paste")
        if result=="inspect" {
            try await Task.sleep(for:.milliseconds(450))
            result=try await call(item,"verify")
        }
        items[index].detachable = ["attached","inspect"].contains(result)
        items[index].status=result=="attached" ? "已添加到 \(dest.window.app)" : (result=="inspect" || result=="inspectOnly") ? "已尝试粘贴，请查看窗口" : "已传到电脑，可复制后粘贴到输入框"
    }
    func copyFile(_ item:Item) {
        Task {
            do {
                guard try await call(item,"copyFile")=="copied" else {throw LinkError("请更新电脑端后重试。")}
                note="文件已复制到电脑。可在微信等应用选中输入框，使用粘贴。"
            } catch {note=error.localizedDescription}
        }
    }

    func detach(_ item:Item) {
        guard !busy,let index=items.firstIndex(where:{$0.id==item.id}) else{return}
        busy=true
        job=Task {
            defer{busy=false;job=nil}
            do {
                if try await call(item,"detach")=="removed" {items.remove(at:index)}
                else {note="请在原窗口点附件上的移除按钮。"}
            } catch {note=error.localizedDescription}
        }
    }
    func cancel(){job?.cancel()}
    func show(_ item:Item, model:PhoneModel, opened:@escaping ()->Void) {
        guard !busy, model.pairing?.device == item.dest.pair.device,
              model.snapshot?.instance == item.dest.instance else {
            note="请先连接接收文件的电脑。";return
        }
        busy=true
        job=Task {
            defer {busy=false;job=nil}
            do {
                guard try await call(item,"show") == "shown" else {throw LinkError("电脑未能打开文件夹。")}
                guard model.pairing?.device == item.dest.pair.device, model.snapshot?.instance == item.dest.instance else {return}
                if model.target != PhoneModel.desktop { model.select(PhoneModel.desktop) }
                opened()
            } catch {note=error.localizedDescription}
        }
    }
}

private struct UploadProgressLine: View {
    @ObservedObject var progress: PhoneAttachments.Progress
    let size: Int64
    var body: some View {
        let fraction = size > 0 ? min(1, Double(progress.acknowledged) / Double(size)) : 1
        HStack(spacing: 12) {
            ProgressView(value: fraction).progressViewStyle(.linear)
            Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
                .font(.caption.monospacedDigit())
                .frame(minWidth: 42, alignment: .trailing)
        }.accessibilityElement(children: .combine)
    }
}

private struct AttachmentPanel:View {
    @ObservedObject var files:PhoneAttachments
    @ObservedObject var model:PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var documents=false
    @State private var photos=false
    private func guidance(_ help: PhoneAttachments.Help) -> some View {
        DisclosureGroup("如何处理？") { Text(help.steps).font(.callout).padding(.vertical, 5) }
    }
    var body:some View {
        NavigationStack {
            List {
                Section(files.destination?.window.app ?? "当前窗口") {
                    if files.remaining >= 0 {
                        Text("今日还可上传 \(files.remaining) 个文件 · 北京时间零点重置").font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {documents=true} label:{Label("从文件选取",systemImage:"folder")}
                    Button {photos=true} label:{Label("从照片选取",systemImage:"photo.on.rectangle")}
                }.listRowBackground(StationSheetSurface.row).disabled(files.busy || files.destination==nil || files.remaining==0)
                if files.remaining==0 {
                    NavigationLink("查看 Pro 会员") {
                        if let account=model.account { MembershipView(account:account) }
                    }.listRowBackground(StationSheetSurface.row)
                }
                Group {
                if !files.note.isEmpty {Text(files.note); if let help=files.noteHelp { guidance(help) }}
                if files.uploading && files.activeID == nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在准备传输").foregroundStyle(.secondary)
                    }
                }
                ForEach(files.items.reversed()) { item in
                    VStack(alignment:.leading,spacing:5){
                        Text(item.name).lineLimit(2).truncationMode(.middle)
                        if files.activeID == item.id {
                            UploadProgressLine(progress: item.progress, size: item.size)
                        }
                        Text(item.dest.window.app+" · "+item.status).font(.caption).foregroundStyle(.secondary)
                        if let help=item.help { guidance(help) }
                        if item.saved && files.activeID != item.id {
                            HStack(spacing:14) {
                                if item.detachable {
                                    Button("移除",role:.destructive){files.detach(item)}
                                }
                                Button("复制到剪贴板"){files.copyFile(item)}
                                Button("查看文件夹"){files.show(item,model:model){dismiss()}}
                            }.font(.caption).buttonStyle(.borderless).disabled(files.busy)
                        }
                    }
                }
                if files.uploading {Button("取消剩余传输",role:.cancel){files.cancel()}}
                }.listRowBackground(StationSheetSurface.row)
            }.stationGlassList().navigationTitle("添加附件").navigationBarTitleDisplayMode(.inline)
                .fileImporter(isPresented:$documents,allowedContentTypes:[.item],allowsMultipleSelection:true){res in
                    switch res {case .success(let urls):files.upload(urls,model:model)
                    case .failure(let error):files.note=error.localizedDescription}
                }
                .sheet(isPresented:$photos){AttachmentPhotos { urls,failures in
                    photos=false
                    if failures>0 {files.note="有 \(failures) 个项目无法从照片读取。"}
                    if !urls.isEmpty {files.upload(urls,model:model,temporary:true)}
                }}
        }
    }
}

private struct AttachmentPhotos:UIViewControllerRepresentable {
    let done:([URL],Int)->Void
    func makeCoordinator()->Coordinator{Coordinator(done)}
    func makeUIViewController(context:Context)->PHPickerViewController{
        var config=PHPickerConfiguration(photoLibrary:.shared())
        config.selectionLimit=0
        config.preferredAssetRepresentationMode = .current
        let picker=PHPickerViewController(configuration:config);picker.delegate=context.coordinator;return picker
    }
    func updateUIViewController(_ controller:PHPickerViewController,context:Context){}
    final class Coordinator:NSObject,PHPickerViewControllerDelegate {
        let done:([URL],Int)->Void
        init(_ done:@escaping ([URL],Int)->Void){self.done=done}
        func picker(_ picker:PHPickerViewController,didFinishPicking results:[PHPickerResult]){
            Task {
                var urls:[URL]=[]
                for result in results {
                    let provider=result.itemProvider
                    guard let type=provider.registeredTypeIdentifiers.first else {continue}
                    let local:URL?=await withCheckedContinuation { completion in
                        provider.loadFileRepresentation(forTypeIdentifier:type){url,_ in
                            guard let url else {completion.resume(returning:nil);return}
                            let fm=FileManager.default,dir=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                            do {try fm.createDirectory(at:dir,withIntermediateDirectories:false)
                                let dst=dir.appendingPathComponent(url.lastPathComponent)
                                try fm.copyItem(at:url,to:dst);completion.resume(returning:dst)
                            } catch {try? fm.removeItem(at:dir);completion.resume(returning:nil)}
                        }
                    }
                    if let local {urls.append(local)}
                }
                await MainActor.run{done(urls,results.count-urls.count)}
            }
        }
    }
}

// Rasterize once because a SwiftUI layer shader cannot sample UIKit video or glass views.
@MainActor
final class SweepAnchor: UIView {
    private var overlay: UIHostingController<NativeWave>?


    func clearWave() {
        overlay?.view.removeFromSuperview()
        overlay=nil
    }

    private static func videoRects(in view:UIView,relativeTo window:UIWindow)->[CGRect] {
        guard !view.isHidden,view.alpha>0 else{return []}
        if view is DesktopCanvas.CanvasView {return [view.convert(view.bounds,to:window)]}
        return view.subviews.flatMap {videoRects(in:$0,relativeTo:window)}
    }

    private var outgoing:UIImage?
    private var held:UIImageView?
    func holdPrepared() {
        guard let outgoing, let window, held == nil else {return}
        let cover=UIImageView(image:outgoing)
        cover.frame=window.bounds
        cover.isUserInteractionEnabled=false
        window.addSubview(cover)
        held=cover
    }
    func discardPrepared() {
        held?.removeFromSuperview()
        held=nil
        outgoing=nil
    }
    private static let pixels=CIContext()
    func prepare() {
        discardPrepared()
        guard !UIAccessibility.isReduceMotionEnabled,
              let window else {return}
        outgoing=capture(window,content:window.rootViewController?.view)
    }

    private func capture(_ window:UIWindow, content:UIView? = nil)->UIImage {
        let format=UIGraphicsImageRendererFormat()
        format.scale=min(window.screen.scale,1.5)
        return UIGraphicsImageRenderer(bounds:window.bounds,format:format).image { ctx in
            let source = content ?? window
            source.drawHierarchy(in:source.convert(source.bounds,to:window),afterScreenUpdates:false)
            @MainActor func drawVideo(_ view:UIView) {
                guard !view.isHidden,view.alpha>0 else{return}
                if let canvas=view as? DesktopCanvas.CanvasView {
                    var image=canvas.surface.image
                    if #available(iOS 17.4,*), !canvas.videoLayer.isHidden,
                       let buffer=canvas.videoLayer.sampleBufferRenderer.displayedPixelBuffer() {
                        let ci=CIImage(cvPixelBuffer:buffer)
                        if let cg=Self.pixels.createCGImage(ci,from:ci.extent){image=UIImage(cgImage:cg)}
                    }
                    ctx.cgContext.saveGState()
                    ctx.cgContext.clip(to:canvas.convert(canvas.bounds,to:window))
                    image?.draw(in:canvas.surface.convert(canvas.surface.bounds,to:window))
                    ctx.cgContext.restoreGState()
                    return
                }
                view.subviews.forEach { drawVideo($0) }
            }
            drawVideo(source)
        }
    }

    func clearStar() {
        if overlay?.rootView.source != nil {clearWave()}
    }

    // Separate from the picker’s prepared image so cancellation can never
    // consume or discard the frame belonging to a window transition.
    func coverForStar(_ source:CGRect)->UIImageView? {
        guard !UIAccessibility.isReduceMotionEnabled,let window,!source.isEmpty,
              window.bounds.contains(CGPoint(x:source.midX,y:source.midY)),
              let root=window.rootViewController?.view else {return nil}
        clearWave()
        let cover=UIImageView(image:capture(window,content:root))
        cover.frame=window.bounds
        cover.isUserInteractionEnabled=false
        cover.accessibilityElementsHidden=true
        window.addSubview(cover)
        return cover
    }

    func play(preserveLiveVideo:Bool,source:CGRect?=nil,starImage:UIImage?=nil) {
        clearWave()
        guard let window, !window.bounds.isEmpty else {return}
        let old=starImage ?? outgoing
        if starImage==nil {discardPrepared()}
        let image:UIImage
        let incoming:UIImage?
        if let old {
            image=old
            // Exclude the temporary cover when sampling the new controls.
            incoming=capture(window,content:starImage == nil ? nil : window.rootViewController?.view)
        } else {
            incoming=nil
            let format=UIGraphicsImageRendererFormat()
            format.scale=min(window.screen.scale,1.5)
            let holes=preserveLiveVideo ? Self.videoRects(in:window,relativeTo:window) : []
            image=UIGraphicsImageRenderer(bounds:window.bounds,format:format).image { context in
                window.drawHierarchy(in:window.bounds,afterScreenUpdates:false)
                for rect in holes {context.cgContext.clear(rect)}
            }
        }
        let id=UUID()
        let host=UIHostingController(rootView:NativeWave(texture:image, incoming:incoming,source:source) { [weak self] in
            guard self?.overlay?.view.accessibilityIdentifier==id.uuidString else{return}
            self?.clearWave()
        })
        host.safeAreaRegions=[]
        host.view.frame=window.bounds
        host.view.autoresizingMask=[.flexibleWidth,.flexibleHeight]
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled=false
        host.view.accessibilityElementsHidden=true
        host.view.accessibilityIdentifier=id.uuidString
        overlay=host
        window.addSubview(host.view)
        // The shader reveals the live destination behind the narrow refracting rim.
        // Never synchronously recapture the entire hierarchy while animating.
    }
}
private struct SweepCapture: UIViewRepresentable {
    let anchor:SweepAnchor
    func makeUIView(context:Context)->UIView {anchor}
    func updateUIView(_ view:UIView,context:Context){}
    static func dismantleUIView(_ view:UIView,coordinator:()){(view as? SweepAnchor)?.clearWave()}
}

struct SharkSweep: ViewModifier {
    let turn:Int
    var required=false
    var preserveLiveVideo=false
    @AppStorage("screenWaveEnabled") private var enabled=false
    @Environment(\.accessibilityReduceMotion) private var reduce
    var sharedAnchor:SweepAnchor? = nil
    @State private var localAnchor=SweepAnchor()
    private var anchor:SweepAnchor { sharedAnchor ?? localAnchor }
    func body(content:Content)->some View {
        content.background(SweepCapture(anchor:anchor).allowsHitTesting(false))
            .task(id:turn){
                anchor.clearWave()
                guard turn>0,(required || enabled),!reduce else{return}
                do {try await Task.sleep(for:.milliseconds(24))} catch{return}
                guard (required || enabled),!reduce else{return}
                anchor.play(preserveLiveVideo:preserveLiveVideo)
            }
            .onChange(of:reduce){_,on in if on {anchor.discardPrepared();anchor.clearWave()}}
            .onChange(of:enabled){_,on in if !on && !required {anchor.discardPrepared();anchor.clearWave()}}
            .onDisappear {anchor.discardPrepared();anchor.clearWave()}
    }
}

private struct NativeWave:View {
    let texture:UIImage
    let incoming:UIImage?
    let source:CGRect?
    let finished:()->Void
    @State private var revealed=false
    private var style:DistortionWaveStyle {
        var s=DistortionWaveStyle.vertical
        // Keep the full-screen lens, pull and palette. Only change the geometry.
        if source != nil {s.type = .center}
        s.liveOverlay=incoming == nil
        s.revealLiveDestination=incoming != nil
        s.cornerRadius=0
        s.anticipation=0.28;s.travel=2.3;s.rimFade=1.65;s.linger=0.55
        s.easing=DistortionWaveEasing(0.36,0.72,0.52,1)
        s.hairlineFade=1.25
        return s
    }
    var body:some View {
        GeometryReader { geo in
            DistortionWave(isRevealed:revealed,
                           source:source ?? CGRect(x:(geo.size.width-48)/2,y:geo.size.height-2,width:48,height:2),
                           style:style,onFinish:finished) {
                Image(uiImage:texture).resizable()
            } revealed: {
                if let incoming { Image(uiImage:incoming).resizable() } else { Color.clear }
            }
        }.task {
            do {try await Task.sleep(for:.milliseconds(20))} catch{return}
            revealed=true
        }
    }
}

private struct RemoteHingeObserver: ViewModifier {
    @Binding var closed: Bool
    @Binding var partial: Bool
    @Binding var full: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, next in
                closed = next.hinge?.status == .closed
                partial = next.hinge?.status == .partiallyOpen
                full = next.hinge?.status == .fullyOpen
            }
        } else { content }
    }
}

private enum DockEdge {
    case left,right,top,bottom
    static func resolve(_ dock:CGRect,_ size:CGSize,_ delta:CGSize) -> Self? {
        let x:Self? = delta.width <= -14 && dock.minX <= 18 ? .left :
            delta.width >= 14 && size.width-dock.maxX <= 18 ? .right:nil
        let y:Self? = delta.height <= -14 && dock.minY <= 18 ? .top :
            delta.height >= 14 && size.height-dock.maxY <= 18 ? .bottom:nil
        return abs(delta.width) >= abs(delta.height) ? x ?? y : y ?? x
    }
    var side:Bool {self == .left || self == .right}
    var outward:CGSize {
        CGSize(width:self == .left ? -1:self == .right ? 1:0,height:self == .top ? -1:self == .bottom ? 1:0)
    }
    func center(_ dock:CGRect,_ size:CGSize,sideCutout:Bool=false,topCutout:Bool=false)->CGPoint {
        let length=side ? size.height:size.width
        let margin=min(66,length/2)
        var along=min(length-margin,max(margin,side ? dock.midY:dock.midX))
        if (side ? sideCutout:self == .top && topCutout),abs(along-length/2)<104 {
            along=along<length/2 ? margin:length-margin
        }
        return CGPoint(x:side ? (self == .left ? 24:size.width-24):along,
                       y:side ? along:(self == .top ? 24:size.height-24))
    }
    var icon:String {
        switch self {case .left:"chevron.right";case .right:"chevron.left";case .top:"chevron.down";case .bottom:"chevron.up"}
    }
    var alignment:Alignment {
        switch self {case .left:.leading;case .right:.trailing;case .top:.top;case .bottom:.bottom}
    }
}

private struct DockPressStyle:ButtonStyle {
    let edge:DockEdge
    let reduce:Bool
    func makeBody(configuration:Configuration)->some View {
        let pressed=configuration.isPressed
        configuration.label
            .scaleEffect(pressed && !reduce ? 0.91:1)
            .offset(x:pressed && !reduce ? edge.outward.width*4:0,y:pressed && !reduce ? edge.outward.height*4:0)
            .opacity(pressed ? 0.78:1)
            .animation(reduce ? nil:.spring(response:0.21,dampingFraction:0.72),value:pressed)
    }
}

// Store the fraction of available travel so the dock survives rotation and split view.
struct FloatingToolsLayout {
    let dock:CGRect
    let fraction:CGPoint
    static func startX(_ fraction:CGFloat,fullWidth:Bool,area:CGRect,width:CGFloat,controls:Bool)->CGFloat {
        guard !fullWidth else {return fraction}
        let bar:CGFloat=controls ? 278:136
        let left=area.midX-bar/2 + (fraction-0.5)*max(0,area.width-bar-20)
        return max(0,min(1,left/max(1,width-bar)))
    }
    // Avoid the camera only when parked. During a drag the handle must follow the finger.
    func restingY(sideInset:CGFloat,bounds:CGSize)->CGFloat {
        let parked=visibleBar(sideInset:sideInset,bounds:bounds)
        return min(1,max(0,(parked.minY-10)/max(1,bounds.height-78)))
    }
    func visibleBar(sideInset:CGFloat,bounds:CGSize)->CGRect {
        guard sideInset>32, dock.minX<sideInset || bounds.width-dock.maxX<sideInset,
              abs(dock.midY-bounds.height/2)<104 else {return dock}
        let y=dock.midY<bounds.height/2 ? max(10,bounds.height/2-104-dock.height/2)
                                         : min(bounds.height-dock.height-10,bounds.height/2+104-dock.height/2)
        return CGRect(x:dock.minX,y:y,width:dock.width,height:dock.height)
    }
    init(bounds:CGSize,controls:Bool,x:CGFloat,y:CGFloat,translation:CGSize) {
        let width:CGFloat=controls ? 278:136
        let dx=max(0,bounds.width-width),dy=max(0,bounds.height-78)
        let left=min(dx,max(0,x*dx+translation.width)),top=min(dy,max(0,y*dy+translation.height))
        dock=CGRect(x:left,y:10+top,width:width,height:58)
        fraction=CGPoint(x:dx>0 ? left/dx:x,y:dy>0 ? top/dy:y)
    }

    static func panel(in size:CGSize,avoiding dock:CGRect,size preferred:CGSize)->CGRect {
        let w=max(1,size.width-16),h=max(1,size.height-16)
        let areas=[
            CGRect(x:8,y:8,width:w,height:max(0,dock.minY-16)),
            CGRect(x:8,y:dock.maxY+8,width:w,height:max(0,size.height-dock.maxY-16)),
            CGRect(x:8,y:8,width:max(0,dock.minX-16),height:h),
            CGRect(x:dock.maxX+8,y:8,width:max(0,size.width-dock.maxX-16),height:h)
        ]
        var best=CGRect.zero,score:CGFloat = -1
        for (i,area) in areas.enumerated() {
            let width=min(preferred.width,area.width),height=min(preferred.height,area.height)
            // Prefer a full-size panel, then the largest usable area. Keep the keys wide.
            let value=width*height*(width < min(255,w) ? 0.55:1)
            guard value>score else {continue}
            score=value
            let x=min(area.maxX-width,max(area.minX,dock.midX-width/2))
            let y=min(area.maxY-height,max(area.minY,dock.midY-height/2))
            best=CGRect(x:i==2 ? area.maxX-width:x,y:i==0 ? area.maxY-height:y,width:width,height:height)
        }
        return best
    }
}

private struct DuoResizablePad<Content:View>: View {
    @Binding var size:CGSize
    var avoiding:CGRect?=nil
    @ViewBuilder let content: () -> Content
    @GestureState private var drag = CGSize.zero
    @GestureState private var movement = CGSize.zero
    @State private var position = CGSize.zero
    private func clamped(_ value:CGSize,_ panel:CGSize,_ bounds:CGSize)->CGSize {
        CGSize(width:max(panel.width-bounds.width,min(0,value.width)),height:max(panel.height-bounds.height,min(0,value.height)))
    }

    private func moved(_ proposed:CGSize,_ box:CGRect,_ bounds:CGSize)->CGSize {
        let panel=box.size
        let candidate=clamped(CGSize(width:box.maxX-bounds.width+proposed.width,height:box.maxY-bounds.height+proposed.height),panel,bounds)
        let result=CGRect(x:bounds.width-panel.width+candidate.width,y:bounds.height-panel.height+candidate.height,width:panel.width,height:panel.height)
        if let avoiding, result.intersects(avoiding) { return .zero }
        return CGSize(width:result.minX-box.minX,height:result.minY-box.minY)
    }

    private func resized(_ delta:CGSize, in bounds:CGSize)->CGSize {
        let width=min(bounds.width,size.width)-delta.width
        let height=min(bounds.height,size.height)-delta.height
        return CGSize(width:min(bounds.width,max(255,width)),height:min(bounds.height,max(200,height)))
    }

    var body: some View {
        GeometryReader { geo in
            let requested=resized(drag,in:geo.size)
            let box=avoiding.map {FloatingToolsLayout.panel(in:geo.size,avoiding:$0,size:requested)}
                ?? CGRect(origin:CGPoint(x:geo.size.width-requested.width,y:geo.size.height-requested.height),size:requested)
            let panel=box.size
            let origin=CGSize(width:box.maxX-geo.size.width,height:box.maxY-geo.size.height)
            content().frame(width:panel.width,height:max(1,panel.height-26))
                .padding(.top,26).background(.regularMaterial,in:RoundedRectangle(cornerRadius:20))
                .overlay(alignment:.topLeading) {
                    Image(systemName:"arrow.up.left.and.arrow.down.right")
                        .frame(width:44,height:28).contentShape(Rectangle()).accessibilityLabel("调整键盘大小")
                        .gesture(DragGesture(coordinateSpace:.global).updating($drag){v,d,_ in d=v.translation}
                            .onEnded { v in size=resized(v.translation,in:geo.size) })
                        .accessibilityIdentifier("floating-keyboard-resize")
                }
                .overlay(alignment:.top) {
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Capsule().fill(.secondary).frame(width:54,height:5).frame(width:150,height:26).contentShape(Rectangle())
                            .accessibilityLabel("移动键盘")
                            .gesture(DragGesture(coordinateSpace:.global).updating($movement){v,d,_ in d=v.translation}
                                .onEnded {v in position=moved(CGSize(width:position.width+v.translation.width,height:position.height+v.translation.height),box,geo.size)})
                    }
                }
                .offset(moved(CGSize(width:position.width+movement.width,height:position.height+movement.height),box,geo.size))
                .offset(origin)
                .onChange(of:avoiding) { _,_ in position = .zero }
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.bottomTrailing)
        }
    }
}

private struct RelayRecoverySheet:View {
    let reason:RelayRestriction
    let account:CloudAccount?
    let retry:()->Void
    let home:()->Void
    @State private var details=false
    var body:some View {
        MembershipPages(showing:$details) {
            ScrollView {
                VStack(spacing:18) {
                    Image(systemName:"network.slash").font(.largeTitle).accessibilityHidden(true)
                    Text("暂时无法直连电脑").font(.title2.bold())
                    Text("请确认电脑在线，尝试切换 Wi-Fi 或蜂窝网络后重新连接。").foregroundStyle(.secondary)
                    if reason == .pro && account != nil {
                        Text("Pro 会员可在直连失败时使用智能中转。").font(.callout)
                    }
                    Button(action:retry) {
                        Text("重新尝试直连").font(.headline).frame(maxWidth:.infinity).padding(.vertical,12)
                    }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.primary)
                     .foregroundStyle(Color(uiColor:.systemBackground))
                    if reason == .pro && account != nil {
                        Button("查看 Pro 会员"){ details=true }
                    }
                    Button("返回主页",action:home).foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).padding(26)
            }
        } detail: { if let account { MembershipView(account:account) } }
        .presentationBackground { StationSheetSurface() }
        .presentationDetents(details ? [.fraction(0.93)]:[.medium,.fraction(0.93)])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled()
    }
}

// Only the primary workspace owns a control context and an RTP stream.
private struct CompanionPreview:View {
    let item:WindowTarget
    let pair:Pairing
    let active:Bool
    let close:()->Void
    let activate:()->Void
    @State private var image:UIImage?
    @State private var unavailable=false

    @MainActor static func available(_ pair:Pairing?)->Bool {
        #if canImport(SharkPeer)
        guard let device=pair?.device else{return false}
        return DirectRequests.routes[device]?.2 == true
        #else
        return false
        #endif
    }
    var body:some View {
        ZStack {
            Color.black
            Button(action:activate) {
                Group {
                    if unavailable {Text("预览已暂停").foregroundStyle(.white)}
                    else if let image {Image(uiImage:image).resizable().scaledToFit()}
                    else {ProgressView().tint(.white)}
                }.frame(maxWidth:.infinity,maxHeight:.infinity).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("切换到"+item.app).disabled(!active)
            VStack {
                HStack {
                    Label(item.app,systemImage:"eye").lineLimit(1).padding(.leading)
                    Spacer()
                    Button(action:close){Image(systemName:"xmark").frame(width:44,height:44)}.accessibilityLabel("关闭预览")
                }.background(.regularMaterial,in:Capsule()).padding(10)
                Spacer()
            }
        }.clipShape(RoundedRectangle(cornerRadius:10))
        .task(id:active) {
            #if canImport(SharkPeer)
            guard active,let device=pair.device else{return}
            while !Task.isCancelled {
                do {
                    guard let state=try await DirectRequests.exchange(.window(item.id),pairing:pair,device:device,companion:true),
                          let jpeg=state.frame?.jpeg, let next=UIImage(data:jpeg) else {
                        unavailable=true
                        try await Task.sleep(for:.seconds(3))
                        continue
                    }
                    try Task.checkCancellation()
                    image=next;unavailable=false
                } catch {if Task.isCancelled{return};unavailable=true}
                do {try await Task.sleep(for:.seconds(unavailable ? 3:1))} catch {return}
            }
            #endif
        }
    }
}


// Scope geometry requests to the window showing this stream, including on iPad.
private struct FullScreenRotation: UIViewRepresentable {
    let enabled: Bool
    final class Anchor: UIView {
        var enabled = false
        private var previous: UIInterfaceOrientationMask?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply(enabled)
        }
        override func willMove(toWindow next: UIWindow?) {
            if next !== window { restore() }
            super.willMove(toWindow:next)
        }
        func apply(_ value: Bool) {
            enabled = value
            guard value else { restore(); return }
            guard previous == nil, let scene = window?.windowScene else { return }
            switch scene.interfaceOrientation {
            case .portrait: previous = .portrait
            case .portraitUpsideDown: previous = .portraitUpsideDown
            default: return
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations:.landscape)) { [weak self] _ in
                self?.previous = nil
            }
        }
        func restore() {
            guard let mask = previous else { return }
            previous = nil
            window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations:mask)) { _ in }
        }
    }
    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.apply(enabled) }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.apply(false) }
}
