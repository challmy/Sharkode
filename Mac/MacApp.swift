import SwiftUI
import ApplicationServices
import ServiceManagement
import SystemConfiguration

#if !HOST_INTEGRATION_TEST
@main enum SharkodeHostEntry {
    @MainActor static func main() {
        if CommandLine.arguments == [CommandLine.arguments[0], SkyCaptureGuard.argument] {
            SkyCaptureGuard.run()
            return
        }
        PulseHostApp.main()
    }
}
#endif
struct PulseHostApp: App {
    @StateObject private var host = Host(account: Host.storedAccount())
    @StateObject private var wake = WakePolicy()
    init() {
        #if PILOT_HOST
        PilotJournal.maintain()
        LiveTrace.maintain()
        if PilotClickProbe.available, let mode = CommandLine.arguments.dropFirst().first,
           mode == "--pilot-test-clicks" || mode == "--pilot-test-marks" {
            PilotClickTrial.runIsolated(compare: mode == "--pilot-test-marks")
        }
        #endif
        if HarnessIntegration.registered { try? HarnessIntegration.syncFiles() }
        // Website builds formerly stored preferences in the sandbox container.
        let defaults=UserDefaults.standard, domain="org.example.community.host", marker="Sharkode.websitePreferencesMigrated"
        guard Bundle.main.bundleIdentifier == domain, !defaults.bool(forKey:marker) else{return}
        let file=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/"+domain+"/Data/Library/Preferences/"+domain+".plist")
        if let data=try? Data(contentsOf:file),let prior=(try? PropertyListSerialization.propertyList(from:data,format:nil)) as? [String:Any] {
            for (key,value) in prior where ["remoteAllowed","wakePolicy"].contains(key) || key.hasSuffix(".revoked") || key.hasSuffix(".activeItem") {
                defaults.set(value,forKey:key)
            }
            defaults.set(true,forKey:marker)
        }
    }
    private static let menuMark: NSImage = {
        let mark = NSImage(named: "PulseMark")?.copy() as? NSImage ?? NSImage()
        mark.size = NSSize(width: 23, height: 23)
        mark.isTemplate = true
        return mark
    }()
    var body: some Scene {
        Window("Sharkode", id: "console") {
            HostView(host: host, wake: wake).modifier(ReleaseReminder(onRequired: { host.stop() })).modifier(InterfaceLocale()).frame(minWidth: 422, minHeight: 370)
                .background(CompactWindowMigration())
        }.defaultSize(width: 458, height: 409)
        MenuBarExtra { MenuControls(host: host).modifier(InterfaceLocale()) } label: {
            Image(nsImage: Self.menuMark).accessibilityLabel("Sharkode")
        }
    }
}

private struct CompactWindowMigration: NSViewRepresentable {
    final class Anchor: NSView {
        @objc private func closingConsole(_ notification:Notification) {
            guard UserDefaults.standard.object(forKey:"keepRunningOnClose") as? Bool == false else {return}
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        override func viewDidMoveToWindow() {
            NotificationCenter.default.removeObserver(self,name:NSWindow.willCloseNotification,object:nil)
            if let window {
                NotificationCenter.default.addObserver(self,selector:#selector(closingConsole(_:)),name:NSWindow.willCloseNotification,object:window)
            }
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak window] in
                let key = "Sharkode.compactWindow.2"
                guard let window, !UserDefaults.standard.bool(forKey:key) else { return }
                let frame = window.frame
                let height = window.frameRect(forContentRect:NSRect(x:0,y:0,width:frame.width,height:409)).height
                if frame.height > height {
                    window.setFrame(NSRect(x:frame.minX,y:frame.maxY-height,width:frame.width,height:height), display:true)
                }
                UserDefaults.standard.set(true, forKey:key)
            }
        }
    }
    func makeNSView(context:Context) -> Anchor { Anchor() }
    func updateNSView(_ view:Anchor, context:Context) {}
}

private struct MenuControls: View {
    #if PILOT_HOST
    @ObservedObject private var pilot = RemotePilot.shared
    #endif
    @Environment(\.locale) private var locale
    @ObservedObject var host: Host
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Button(locale.interfaceText("打开 Sharkode")) { openWindow(id: "console"); NSApp.activate(ignoringOtherApps: true) }
        #if PILOT_HOST
        PilotProbeSwitch()
        if pilot.owner != nil { Button("停止 Pilot  ·  " + pilot.shortcut) { pilot.close() } }
        #endif
        if host.online { Button(locale.interfaceText("禁止连接")) { host.allow(false) } }
        Button(locale.interfaceText("退出 Sharkode")) { host.stop(); NSApp.terminate(nil) }
    }
}

struct HostView: View {
    @AppStorage(GravitySetup.preference) private var gravityEnabled = true
    @State private var gravityExpanded = false
    @State private var gravityReady = GravitySetup.ready
    @State private var gravityInstalled = GravitySetup.installed
    @State private var gravityError = ""
    @State private var gravityFound = false
    @State private var dshEnabled = HarnessIntegration.registered
    @State private var topicsBusy=false
    @State private var topicsError=""
    @State private var dshBusy = false
    @State private var dshResult = ""
    #if PILOT_HOST
    @ObservedObject private var pilot = RemotePilot.shared
    @State private var pilotHelp = false
    @State private var configuringPilot = false
    @State private var bindAfterPilot = false
    @State private var pilotModel = ""
    @State private var showingPilot = Bundle.main.bundleIdentifier == "org.example.community.host.pilotdev" && CommandLine.arguments.contains("--pilot")
    #endif
    @State private var configuringSky=false
    @ObservedObject private var skyConsent=SkyConsent.shared

    @Environment(\.locale) private var locale
    @ObservedObject var host: Host
    @ObservedObject var wake: WakePolicy
    @State private var screen = CGPreflightScreenCaptureAccess()
    @State private var input = AXIsProcessTrusted()
    private enum Page { case home, settings }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var verifiedCode: Pairing?
    @State private var checkCodeError=""
    @State private var codeRetry=0
    @State private var showingCode = false
    private enum SettingsTab: String, CaseIterable {
        case general = "通用", connection = "连接与隐私", account = "账号与更新"
    }
    @State private var canvasSettingsOpen = false
    @State private var settingsTab = SettingsTab.general
    @State private var page = Page.home
    @State private var confirmUnlink = false
    @State private var unlinkError: String?
    @State private var lidHelp = false
    @State private var wakeHelp = false
    @State private var screenHelp = false
    @State private var lidMinutes = 30
    @State private var confirmLid = false
    @State private var batteryLid = false
    @State private var accessReady = false
    @AppStorage("keepRunningOnClose") private var keepRunningOnClose = true
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginBusy = false
    @State private var loginNote = ""
    @AppStorage("sharkAnimationEnabled") private var sharkAnimationEnabled = true
    @Environment(\.scenePhase) private var phase
    var body: some View {
        VStack(alignment: .leading, spacing: page == .settings ? 9 : 16) {
            HStack {
                if page != .home {
                    Button { navigate(.home) } label: { Image(systemName: "chevron.left").frame(width: 30,height: 30) }
                        .buttonStyle(HostButtonStyle(role: .icon)).accessibilityLabel(locale.interfaceText("返回")).help(locale.interfaceText("返回"))
                }
                StationWordmark()
                Spacer(minLength: 10)
                if page == .home {
                    VStack(alignment:.trailing, spacing:3) {
                        Text(Host.currentComputer.replacingOccurrences(of: ".local", with: ""))
                            .font(.system(size:12,weight:.medium))
                        HStack(spacing:5) {
                            Circle().fill(statusColor).frame(width:6,height:6)
                            Text(locale.interfaceText(statusLabel)).font(.caption2)
                        }.foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle)
                    .help(host.cloudNote.isEmpty ? locale.interfaceText(statusLabel) : locale.interfaceText(host.cloudNote))
                    Button { navigate(.settings) } label: {
                        Image(systemName:"gearshape").frame(width:32,height:32)
                    }.buttonStyle(HostButtonStyle(role:.icon)).accessibilityLabel(locale.interfaceText("设置")).help(locale.interfaceText("设置"))
                }
            }
            if (!screen || !input) && page != .settings {
                Spacer()
                VStack(alignment:.leading,spacing:12) {
                    Text(locale.interfaceText("允许这台 Mac 连接")).font(.title2.weight(.medium))
                    Text(locale.interfaceText("两项权限就绪后，即可绑定设备。")).font(.callout).foregroundStyle(.secondary)
                    permissionRow("屏幕录制", detail:"在 iPhone 上显示选中的窗口", allowed:screen, grant:grantScreen)
                    Divider()
                    permissionRow("辅助功能", detail:"在选中的窗口点按和输入", allowed:input, grant:grantInput)
                }.hostPanel()
            } else {
            ZStack(alignment:.bottom) {
            switch page {
            case .home:
                VStack { Spacer(minLength:0)
                VStack(alignment: .leading, spacing: 12) {
                    if host.online && gravityFound && gravityEnabled && gravityScope && !gravityReady {
                        Button {
                            settingsTab = .connection
                            gravityExpanded = true
                            canvasSettingsOpen = true
                            page = .settings
                        } label: {
                            Label(gravityInstalled ? "Antigravity 后台续聊 · 待启用" : "Antigravity 后台续聊 · 待授权", systemImage:"bubble.left.and.text.bubble.right")
                                .font(.callout).foregroundStyle(Color.accentColor)
                        }.buttonStyle(.plain)
                    }
                    if host.credentialExpired && host.account == nil {
                        Text("登录已失效，已退出这台 Mac。请在手机删除旧设备后重新扫码。").font(.callout).foregroundStyle(.secondary)
                    }
                    if host.account != nil {
                        Toggle(isOn: Binding(get: { host.online }, set: { host.allow($0) })) {
                            Text(locale.interfaceText("允许远程连接"))
                                .font(.system(size: 14, weight: .medium))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch)
                        .controlSize(.regular)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        Divider()
                    }
                    Button {
                        verifiedCode=nil;checkCodeError="";showingCode=true
                    } label: {
                        Label(locale.interfaceText("绑定设备"),systemImage:"qrcode.viewfinder").frame(maxWidth:.infinity)
                    }.buttonStyle(HostButtonStyle(role:.primary))
                    .popover(isPresented:$showingCode, arrowEdge:.top) {
                        VStack(alignment:.leading,spacing:10) {
                            if let pair = host.invitation ?? verifiedCode {
                                PairCard(pair:pair)
                            } else if checkCodeError.isEmpty && host.bindingNote.isEmpty {
                                ProgressView(locale.interfaceText("正在生成绑定码")).padding()
                            } else {
                                Text(locale.interfaceText(checkCodeError.isEmpty ? host.bindingNote : checkCodeError)).font(.callout)
                                Button(locale.interfaceText("刷新绑定码")) { codeRetry += 1 }.buttonStyle(.bordered)
                            }
                        }.padding(10).frame(width:306).fixedSize(horizontal:false,vertical:true)
                         .task(id:codeRetry){
                            do {
                                 checkCodeError=""
                                while !Task.isCancelled {
                                    if let pair=try await host.checkBindingForCode(){
                                        verifiedCode=pair
                                        try await Task.sleep(for:.seconds(4))
                                    } else {
                                        verifiedCode=nil
                                        if !host.binding {host.invite()}
                                        return
                                    }
                                }
                            } catch {
                                guard !Task.isCancelled else { return }
                                verifiedCode=nil
                                checkCodeError=error.localizedDescription
                            }
                         }
                    }
                }.hostPanel()
                }.transition(.asymmetric(insertion:.move(edge:.leading).combined(with:.opacity),removal:.offset(x:-32).combined(with:.opacity)))
            case .settings:
                VStack(spacing: 8) {
                    Picker(locale.interfaceText("设置"), selection: $settingsTab) {
                        ForEach(SettingsTab.allCases, id: \.self) { tab in
                            Text(locale.interfaceText(tab.rawValue)).tag(tab)
                        }
                    }.labelsHidden().pickerStyle(.segmented)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 11) {
                            switch settingsTab {
                            case .general: generalSettings
                            case .connection:
                                if canvasSettingsOpen { canvasSettings }
                                else { connectionSettings }
                            case .account: accountSettings
                            }
                        }.padding(.bottom, 1)
                    }.id(settingsTab).id(canvasSettingsOpen)
                    .onChange(of: settingsTab) { _, _ in canvasSettingsOpen = false }
                }
                .transition(.asymmetric(insertion:.move(edge:.trailing).combined(with:.opacity),removal:.move(edge:.trailing).combined(with:.opacity)))
            }
            }.frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
            }
        }.padding(.horizontal, 20).padding(.vertical, page == .settings ? 12 : 20)
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .background {
            GeometryReader { bounds in
                if sharkAnimationEnabled { SharkWater(active:phase != .background)
                    .opacity(page == .settings ? 0.13 : 1)
                    .frame(width:bounds.size.width,height:bounds.size.height * 0.80)
                    .offset(y:-6) }
            }.background(Station.paper).clipped()
        }
        .disabled(host.unlinking)
        .overlay { if host.unlinking { ProgressView(locale.interfaceText("正在解除绑定")).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
        .alert(locale.interfaceText("退出账号并解除这台 Mac 的绑定？"), isPresented: $confirmUnlink) {
            Button(locale.interfaceText("取消"), role: .cancel) {}
            Button(locale.interfaceText("退出并解绑"), role: .destructive) {
                Task {
                    do { try await host.unlinkAccount(); page = .home }
                    catch {  unlinkError = locale.interfaceText("远程连接已暂停。请重试以完成解绑。") + "\n" + locale.interfaceText(error.localizedDescription) }
                }
            }
        } message: { Text(locale.interfaceText("所有已配对的手机将无法再连接这台 Mac。再次使用时可重新扫码。")) }
        .alert(locale.interfaceText("解绑未完成"), isPresented: Binding(get: { unlinkError != nil }, set: { if !$0 { unlinkError = nil } })) {
            Button(locale.interfaceText("好")) { unlinkError = nil }
        } message: { Text(unlinkError ?? "") }
        #if PILOT_HOST
        .sheet(isPresented:$showingPilot) { HostPilot(account: host.account) }
        .onChange(of:host.account?.username){_,_ in showingPilot=false}
        #endif
        .preferredColorScheme(.light)
        .onChange(of:host.account?.username) { _, account in if account != nil { showingCode = false; navigate(.home) } else { verifiedCode=nil; codeRetry += 1; navigate(.home) } }
        .task {
            host.cleanRevokedCredentials()
            if let started=UserDefaults.standard.object(forKey:"sky.resumeSetup") as? Date {
                UserDefaults.standard.removeObject(forKey:"sky.resumeSetup")
                if host.account != nil && Date().timeIntervalSince(started)<86400 {
                    settingsTab = .connection
                    page = .settings
                    configuringSky=true
                }
            }
            while !Task.isCancelled {
                refreshAccess()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .onChange(of:phase) { _,new in if new == .active { refreshAccess() } }
    }
    private func chooseAgentPath(_ kind:String) {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=kind=="folders" || kind=="excluded"
        panel.canChooseFiles = !panel.canChooseDirectories
        panel.allowsMultipleSelection=true
        panel.showsHiddenFiles=true
        panel.prompt="确定"
        panel.message=kind=="adapters" ? "仅选择可信的 ACP 程序。已知客户端（如 dsh、agy）将使用对应的 ACP 启动参数，其他程序直接启动。":kind=="imports" ? "选择含 user / assistant 消息的 JSONL 文件，仅供已配对手机阅读。":kind=="excluded" ? "隐藏该目录及其子目录的会话。":"允许已配对手机读取并继续此项目的对话。"
        guard panel.runModal() == .OK else{return}
        let paths=panel.urls.map{$0.resolvingSymlinksInPath().path}.filter{path in
            if kind=="adapters"{return FileManager.default.isExecutableFile(atPath:path)}
            if kind=="imports"{return path.lowercased().hasSuffix(".jsonl")}
            return true
        }
        if !paths.isEmpty {host.updateAgentAccess(kind,paths:host.agentPaths(kind)+paths)}
    }
    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(locale.interfaceText(title))
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 6).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(HostPanel(compact: true))
        }
    }

    private func settingsRow<Control: View>(_ title: String, icon: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 8) {
            SettingsIcon(name: icon)
            Text(locale.interfaceText(title)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            control().labelsHidden().accessibilityLabel(locale.interfaceText(title))
        }.frame(minHeight: 34)
    }

    private func settingsNote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.leading, 26).padding(.bottom, 8)
    }

    private func infoButton(_ title: String, _ detail: String, _ open: Binding<Bool>) -> some View {
        Button { open.wrappedValue.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary).frame(width: 22,height: 24)
        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
        .popover(isPresented: open) {
            VStack(alignment: .leading, spacing: 8) {
                Text(locale.interfaceText(title)).font(.headline)
                Text(detail).fixedSize(horizontal: false, vertical: true)
            }.font(.callout).padding(16).frame(width: 280)
        }
    }
    private func lidTime(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
    }

    @ViewBuilder private var generalSettings: some View {
        settingsGroup("启动与运行") {
            settingsRow("登录 Mac 时自动启动", icon: "power") {
                Toggle("", isOn: Binding(get: { loginStatus == .enabled || loginStatus == .requiresApproval }, set: setLoginItem))
                    .toggleStyle(.switch).disabled(loginBusy)
            }
            if loginStatus == .requiresApproval {
                Button(locale.interfaceText("前往系统设置允许登录项")) { SMAppService.openSystemSettingsLoginItems() }.padding(.bottom, 8)
            }
            if !loginNote.isEmpty { settingsNote(locale.interfaceText(loginNote)) }
            Divider()
            settingsRow("关闭窗口后继续运行", icon: "macwindow") {
                Toggle("", isOn: $keepRunningOnClose).toggleStyle(.switch)
            }
            Divider()
            settingsRow("空闲时保持唤醒", icon: "sun.max") {
                infoButton("保持唤醒", locale.interfaceText(wake.note) + " 此项仅控制空闲睡眠。合盖远控请另行开启合盖不息屏。", $wakeHelp)
                Picker("", selection: $wake.mode) {
                    ForEach(WakeMode.allCases) { Text(locale.interfaceText($0.label)).tag($0) }
                }.frame(width: 144, alignment: .trailing)
            }
            if let lid = wake.lidStatus {
                Divider()
                settingsRow("合盖不息屏", icon: "laptopcomputer") {
                    if wake.lidSession {
                        Text(lidTime(wake.sessionMinutes)).foregroundStyle(.secondary)
                    } else if wake.canStartLidSession {
                        Picker("持续时间", selection: $lidMinutes) {
                            ForEach(wake.onAC ? [30,60,120,240,480] : [10,15,30], id: \.self) { n in
                                Text(lidTime(n)).tag(n)
                            }
                        }.frame(width: 96).onChange(of: wake.onAC) { _ in lidMinutes = 30 }
                    }
                    infoButton("合盖不息屏", "合盖后让 Mac 继续运行，内屏仍会关闭。接电最长 8 小时，电池最长 30 分钟。请保持通风，勿放入包内。\n" + (wake.lidMessage.isEmpty ? lid : wake.lidMessage), $lidHelp)
                    if wake.lidSession || wake.canStartLidSession {
                        Toggle("开启合盖不息屏", isOn: Binding(get: { wake.lidSession }, set: { enabled in
                            if enabled { batteryLid = !wake.onAC; confirmLid = true }
                            else { wake.stopLidSession() }
                        })).toggleStyle(.switch)
                    } else {
                        Text("已由系统管理").foregroundStyle(.secondary)
                    }
                }.alert("开启合盖不息屏 · " + lidTime(lidMinutes) + "？", isPresented:$confirmLid) {
                    Button("取消",role:.cancel) {}
                    Button("继续授权") {
                        #if SHARKODE_LID
                        wake.remoteScreen = true
                        #endif
                        wake.startLidSession(battery:batteryLid, minutes:lidMinutes)
                    }
                } message: {
                    Text((batteryLid ? "电量必须高于 30%，降至 30% 时结束。" : "拔电时结束。") + "将开启远控虚拟屏并临时禁用睡眠。供电切换、温度过高、退出或到期时尝试恢复。异常断电后设置可能保留。仅限通风桌面，勿放入包内。")
                }
                #if SHARKODE_LID
                settingsRow("合盖远控虚拟屏", icon:"display.2") {
                    infoButton("合盖远控虚拟屏", wake.screenStatus.isEmpty ? "共享时，合盖后若无可用屏幕，自动创建 1080p 虚拟屏。开盖或停止共享后移除。" : wake.screenStatus, $screenHelp)
                    Toggle("", isOn:$wake.remoteScreen).toggleStyle(.switch)
                }
                #endif
                if !wake.lidMessage.isEmpty && !wake.lidMessage.hasPrefix("已开启") && wake.lidMessage != "合盖不息屏已结束" {
                    settingsNote(wake.lidMessage)
                }
            }
        }
        settingsGroup("个性化") {
            settingsRow("语言", icon: "globe") { InterfaceLanguagePicker().frame(width: 144, alignment: .trailing) }
            Divider()
            settingsRow("鲨鱼动画", icon: "PulseMark") { Toggle("", isOn: $sharkAnimationEnabled).toggleStyle(.switch) }
        }
    }

    private var gravityApp: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.google.antigravity") }
    private var gravityScope: Bool { host.agentAuto && host.agentGravity && host.agentPaths("excluded").isEmpty }
    private var gravityStatus: String {
        if !host.agentGravity { return "未共享" }
        if !gravityEnabled { return "仅查看" }
        if !gravityScope { return "已限制" }
        return gravityReady ? "可续聊" : gravityInstalled ? "待启用" : "待授权"
    }
    private func connectGravity() {
        gravityError = ""
        guard gravityScope, let app = gravityApp else { gravityError="请先安装 Antigravity 并允许共享正文。"; return }
        guard let source = Bundle.main.url(forResource:"CanvasGravity",withExtension:nil) else {
            gravityError="未找到内置组件，请更新 Sharkode。"; return
        }
        do {
            try GravitySetup.install(from:source,to:GravitySetup.directory)
            gravityInstalled = true
            gravityEnabled = true
            gravityExpanded = true
            NSWorkspace.shared.openApplication(at:app,configuration:.init()) { _,error in
                if error != nil { Task { @MainActor in gravityError = "请手动打开 Antigravity。" } }
            }
        } catch { gravityError=error.localizedDescription }
    }
    private var gravitySettings: some View {
        DisclosureGroup(isExpanded:$gravityExpanded) {
            settingsRow("共享对话正文",icon:"text.bubble") {
                Toggle("",isOn:Binding(get:{host.agentGravity},set:{host.updateAgentAccess("gravity",enabled:$0)}))
                    .toggleStyle(.switch).disabled(host.savedPairing?.device==nil)
            }
            if host.agentGravity {
                settingsRow("后台续聊",icon:"bubble.left.and.bubble.right") {
                    Toggle("",isOn:$gravityEnabled).toggleStyle(.switch).disabled(!gravityScope)
                }
                if !gravityScope { settingsNote("已有排除目录，桌面续聊暂停。") }
                else if gravityEnabled && !gravityFound { settingsNote("请先安装并打开 Antigravity 桌面版。") }
                else if gravityEnabled && !gravityReady {
                    settingsNote(gravityInstalled ? "打开 Antigravity → Automations，启用 Sharkode Canvas。列表未出现时请重启 Antigravity。" : "安装本地组件后，已配对手机可向已有桌面会话发送文字，可能消耗模型额度。")
                    Button(gravityInstalled ? "打开 Antigravity" : "允许并接入") { connectGravity() }
                }
            }
            if !gravityError.isEmpty { settingsNote(gravityError) }
        } label: {
            settingsRow("Antigravity",icon:"bubble.left.and.text.bubble.right") {
                Text(gravityStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var canvasSettings: some View {
        Button { canvasSettingsOpen = false } label: {
            Label(locale.interfaceText("连接与隐私"), systemImage: "chevron.left")
        }.buttonStyle(.plain).foregroundStyle(Color.accentColor).padding(.vertical, 5)
        settingsGroup("Sharkode Canvas") {
            settingsRow("自动发现所有项目",icon:"bubble.left.and.bubble.right") {
                Toggle("",isOn:Binding(get:{host.agentAuto},set:{host.updateAgentAccess("discover",enabled:$0)}))
                  .toggleStyle(.switch).disabled(host.savedPairing?.device==nil)
            }
            settingsNote("允许已配对手机读取支持的本机会话、发起任务及审批。会启动已安装的 Codex 和受支持的 ACP 工具。更改范围会断开当前对话。")
            if HarnessIntegration.app != nil || dshEnabled {
                Divider()
                settingsRow("DeepSeek Harness",icon:"bubble.left.and.text.bubble.right") {
                    if dshBusy { ProgressView().controlSize(.small) }
                    Button(dshEnabled ? "卸载插件" : "启用后台续聊") {
                        let enable = !dshEnabled
                        dshBusy = true
                        dshResult = ""
                        Task { @MainActor in
                            defer { dshBusy=false; dshEnabled=HarnessIntegration.registered }
                            do {
                                try await HarnessIntegration.change(enable:enable)
                                dshResult = enable ? "已安装，启动 Harness 后即可在授权范围内续聊。" : "已卸载 Canvas 插件。"
                            } catch { dshResult=error.localizedDescription }
                        }
                    }.disabled(dshBusy)
                }
                settingsNote(dshEnabled ? "已安装本地插件，可后台切换会话。卸载会重启正在运行的 Harness，请先完成任务。" : "点击即同意安装本地插件并重启 Harness。允许本机当前用户向已有会话发送文字，请先完成正在运行的任务。")
                if !dshResult.isEmpty { settingsNote(dshResult) }
            }
            if host.agentAuto {
                settingsRow("共享 Cherry Studio 智能体记录",icon:"text.bubble") {
                    Toggle("",isOn:Binding(get:{host.agentCherry},set:{host.updateAgentAccess("cherry",enabled:$0)}))
                      .toggleStyle(.switch).disabled(host.savedPairing?.device==nil)
                }
                settingsNote("已配对手机可只读查看近期智能体对话正文，不包含思考和工具记录。")
                settingsRow("Cherry Studio 普通助手",icon:"bubble.left.and.bubble.right") {
                    if host.cherryTopics != nil {Button("停止共享"){host.clearCherryTopics();topicsError=""}}
                    Button(topicsBusy ? "导入中…" : host.cherryTopics == nil ? "导入并共享":"刷新") {
                        topicsBusy=true
                        topicsError=""
                        Task { @MainActor in
                            defer {topicsBusy=false}
                            do {try await host.importCherryTopics()} catch {topicsError="导入失败，请检查 Chrome、Cherry Studio 和共享范围。"}
                        }
                    }.disabled(topicsBusy || host.savedPairing?.device==nil || !host.agentPaths("excluded").isEmpty)
                }
                settingsNote(topicsError.isEmpty ? "使用本机 Chrome 在临时副本中读取最近 32 个话题，每个最多 200 条。仅在内存中共享，暂停电脑端共享或点击停止共享可清除。已导入 \(host.cherryTopics?.count ?? 0) 个。" : topicsError)
                gravitySettings
            }
            if host.agentAuto || !host.agentPaths("folders").isEmpty {
                settingsRow("文件夹访问",icon:"folder") {
                    Button("重新检查") { host.prepareCanvasAccess(recheck:true) }
                    Button("系统设置") {
                        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"){NSWorkspace.shared.open(url)}
                    }
                }
                if !host.canvasAccessIssues.isEmpty {
                    settingsNote("请在系统设置的“文件与文件夹”中允许访问：" + host.canvasAccessIssues.joined(separator:"、"))
                }
            }
            settingsRow("接入范围",icon:"folder.badge.plus") {
                Menu("手动接入") {
                    Button("添加项目文件夹…"){chooseAgentPath("folders")}
                    Button("排除私人文件夹…"){chooseAgentPath("excluded")}
                    Button("接入 ACP 可执行文件…"){chooseAgentPath("adapters")}
                    Button("导入 JSONL 记录（只读）…"){chooseAgentPath("imports")}
                    Divider()
                    Button("关闭并清除接入",role:.destructive){host.updateAgentAccess("clear")}
                }.disabled(host.savedPairing?.device==nil)
            }
            ForEach(["folders","excluded","adapters","imports"],id:\.self){ kind in
                ForEach(host.agentPaths(kind),id:\.self){ path in
                    HStack {
                        Text(["folders":"项目","excluded":"排除","adapters":"ACP","imports":"只读"][kind] ?? "").font(.caption)
                        Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
                        Spacer()
                        Button("移除"){host.updateAgentAccess(kind,paths:host.agentPaths(kind).filter{$0 != path})}
                    }
                }
            }
        }
    }

    @ViewBuilder private var connectionSettings: some View {
        settingsGroup("语音控制") {
            #if PILOT_HOST
            pilotRow
            Divider()
            #endif
            Button { configuringSky = true } label: {
                HStack(spacing: 8) {
                    SettingsIcon(name: "sparkles", tint: .blue)
                    Text(locale.interfaceText("Skydive 实时传音"))
                    Spacer(minLength: 0)
                    SetupLink(status: locale.interfaceText(skyConsent.remembered != nil ? "已记住手机" : (host.microphoneAllowed ? "已允许传音" : "未开启")))
                }.frame(minHeight: 35).contentShape(Rectangle())
            }.buttonStyle(.plain).sheet(isPresented: $configuringSky) { SkySetup(host: host) }
        }
        settingsGroup("AI 对话") {
            Button {
                gravityReady = GravitySetup.ready
                gravityInstalled = GravitySetup.installed
                gravityExpanded = gravityEnabled && gravityScope && !gravityReady && gravityApp != nil
                canvasSettingsOpen = true
            } label: {
                HStack(spacing: 8) {
                    SettingsIcon(name: "bubble.left.and.bubble.right")
                    Text("Sharkode Canvas")
                    Spacer(minLength: 0)
                    SetupLink(status: locale.interfaceText(host.savedPairing?.device == nil ? "未配对" : host.agentAuto ? "自动发现" : "手动接入"))
                }.frame(minHeight: 35).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        settingsGroup("隐私屏") {
            settingsRow("允许手机开启隐私屏", icon: "eye.slash") {
                Toggle("", isOn: Binding(get: { host.privacyAllowed }, set: { host.allowPrivacy($0) }))
                    .toggleStyle(.switch).disabled(host.account == nil)
            }
            Divider()
            settingsRow("隐私屏退出键", icon: "keyboard") {
                Picker("", selection: Binding(get: { host.privacyExitKey }, set: { host.setPrivacyExitKey($0) })) {
                    ForEach(PrivacyExitKey.choices, id: \.self) { Text(verbatim: $0).tag($0) }
                }.frame(width: 144, alignment: .trailing).disabled(host.curtainLease != nil)
            }
            settingsNote(locale.interfaceText("退出键只关闭当前隐私屏，手机仍可再次开启。"))
            if host.privacyExitKey != "Esc" { settingsNote(locale.interfaceText("长按 Esc 2 秒也可退出。")) }
        }
        settingsGroup("连接设置") {
            #if canImport(SharkPeer)
            settingsRow("允许临时端口映射",icon:"network") {
                Toggle("",isOn:Binding(get:{host.temporaryMapping},set:{host.allowTemporaryMapping($0)}))
                    .toggleStyle(.switch).disabled(host.account == nil || !host.online)
            }
            if host.temporaryMapping {
                settingsRow("首次直连也尝试映射",icon:"bolt") {
                    Toggle("",isOn:Binding(get:{host.initialMapping},set:{host.allowInitialMapping($0)})).toggleStyle(.switch)
                }
            }
            settingsNote(locale.interfaceText("尝试直连时可向路由器申请一个临时 UDP 端口，停止共享时释放。请在不信任的网络上关闭此选项。"))
            Divider()
            #endif
            VPNAssistant(server: host.account?.serviceHost ?? CloudAccount.service, port: Int(host.account?.port ?? 443))
                .disclosureGroupStyle(SettingDisclosure())
            Divider()
            HStack(spacing: 8) {
                SettingsIcon(name: "lock.shield")
                Text(locale.interfaceText("系统权限"))
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { permissionLinks }.fixedSize()
                    VStack(alignment: .trailing, spacing: 6) { permissionLinks }
                }
            }.padding(.vertical, 6).frame(minHeight: 34)
        }
    }

    #if PILOT_HOST
    private var pilotState: PilotSetupState {
        PilotSetupState(modelName: pilotModel, screen: screen, input: input, host: host, consent: skyConsent)
    }

    private var pilotStatus: String {
        if !pilot.allowed { return "已关闭" }
        if pilot.owner != nil { return pilot.phase.isEmpty ? "使用中" : pilot.phase }
        return pilotState.ready ? "已就绪" : "待完成 \(pilotState.remaining) 项"
    }

    private var pilotRow: some View {
        HStack(spacing: 8) {
            Button { configuringPilot = true } label: {
                HStack(spacing: 8) {
                    SettingsIcon(name: "PilotMark", tint: .purple)
                    Text("Sharkode Pilot")
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            infoButton("Sharkode Pilot", "用手机直连这台 Mac 的主屏幕，点语音控制选择 Sharkode Pilot。普通模式按住说话，实时交互模式开启免提。全屏时从「…」进入语音控制。\n\n普通模式使用云端听写，实时模式直接向所配置的实时服务发送语音和目标窗口画面，可能产生费用。Pilot 会直接操作这台 Mac。再次点语音控制可退出。", $pilotHelp)
            Button { configuringPilot = true } label: {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    SetupLink(status: pilotStatus)
                }.frame(minHeight: 35).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("配置 Sharkode Pilot").accessibilityValue(pilotStatus)
        }
        .onAppear { pilotModel = PilotSetup.savedModel() }
        .sheet(isPresented: $configuringPilot, onDismiss: {
            if bindAfterPilot {
                bindAfterPilot = false
                navigate(.home)
                verifiedCode = nil
                checkCodeError = ""
                showingCode = true
            }
        }) {
            PilotSetup(host: host, screen: $screen, input: $input, model: $pilotModel, refresh: refreshAccess,
                       screenGrant: grantScreen, inputGrant: grantInput, bind: {
                bindAfterPilot = true
                configuringPilot = false
            })
        }
    }
    #endif

    @ViewBuilder private var accountSettings: some View {
        settingsGroup("当前账号") {
            if let account = host.account {
                HStack(spacing: 8) {
                    SettingsIcon(name: "person.crop.circle")
                    Text(account.username).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .help(account.username)
                }.frame(minHeight: 38)
                Divider()
                Button(role: .destructive) { confirmUnlink = true } label: {
                    HStack(spacing: 8) {
                        SettingsIcon(name: "rectangle.portrait.and.arrow.right", tint: .red)
                        Text(locale.interfaceText("退出并解除绑定"))
                    }.frame(minHeight: 38).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.red)
            } else {
                settingsRow("未绑定", icon: "person.crop.circle") {
                    Button(locale.interfaceText("绑定设备")) {
                        navigate(.home)
                        verifiedCode = nil
                        checkCodeError = ""
                        showingCode = screen && input
                    }
                }
            }
        }
        settingsGroup("软件更新") {
            HStack(spacing: 8) {
                SettingsIcon(name: "arrow.triangle.2.circlepath")
                ReleaseSettings()
            }.frame(minHeight: 40)
        }
    }

    private func navigate(_ next: Page) {
        canvasSettingsOpen = false
        showingCode = false
        withAnimation(reduceMotion ? nil : .spring(duration:0.38,bounce:0.10)) { page = next }
    }
    private var statusLabel: String {
        guard screen && input else { return "待授权" }
        guard host.account != nil else { return "未绑定" }
        guard host.online else { return "访问已暂停" }
        if host.cloudNote == "手机可连接" { return host.cloudNote }
        return host.cloudNote.isEmpty || host.cloudNote == "正在连接" ? "正在连接" : "连接异常"
    }
    private var statusColor: Color {
        switch statusLabel {
        case "手机可连接": .green
        case "正在连接", "待授权", "连接异常": .orange
        default: .gray
        }
    }
    private func refreshAccess() {
        if phase == .active && (canvasSettingsOpen || host.online) {
            gravityInstalled = GravitySetup.installed
            gravityReady = GravitySetup.ready
            gravityFound = gravityApp != nil
        }
        screen = CGPreflightScreenCaptureAccess()
        input = AXIsProcessTrusted()
        loginStatus = SMAppService.mainApp.status
        guard screen && input else {
            if accessReady {
                host.stop()
                host.cancelInvite()
                showingCode = false; navigate(.home)
            }
            accessReady = false
            return
        }
        guard !accessReady else { return }
        accessReady = true
        if host.account != nil && UserDefaults.standard.bool(forKey:"remoteAllowed") { host.start() }
    }
    private func setLoginItem(_ enable: Bool) {
        loginBusy = true
        loginNote = ""
        Task { @MainActor in
            defer { loginStatus = SMAppService.mainApp.status; loginBusy = false }
            do {
                if enable { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch { loginNote = error.localizedDescription }
        }
    }
    private func permissionRow(_ title:String, detail:String, allowed:Bool, grant:@escaping () -> Void) -> some View {
        HStack {
            VStack(alignment:.leading,spacing:3) {
                Text(locale.interfaceText(title)).font(.body.weight(.medium))
                Text(locale.interfaceText(detail)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(locale.interfaceText(allowed ? "已允许" : "去授权"), action:grant)
                .buttonStyle(.bordered).disabled(allowed)
        }
    }
    @ViewBuilder private var permissionLinks: some View {
        permission("屏幕录制", allowed: screen, grant: grantScreen)
        permission("辅助功能", allowed: input, grant: grantInput)
    }

    private func permission(_ title: String, allowed: Bool, grant: @escaping () -> Void) -> some View {
        let status = locale.interfaceText(allowed ? "已允许" : "去授权")
        return Button(action: grant) {
            Label(locale.interfaceText(title), systemImage: allowed ? "checkmark.circle.fill" : "arrow.up.right.square")
                .font(.callout).foregroundStyle(allowed ? Color.secondary : Color.accentColor)
        }.buttonStyle(.plain).disabled(allowed).help(status).accessibilityValue(status)
    }
    private func grantScreen() {
        HostPermission.screen.request()
        screen = HostPermission.screen.granted
    }
    private func grantInput() {
        HostPermission.accessibility.request()
        input = HostPermission.accessibility.granted
    }
}

private struct PairCard: View {
    @Environment(\.locale) private var locale
    let pair: Pairing
    @State private var image: NSImage?
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image("PulseMark").resizable().frame(width: 26, height: 26)
                Text(locale.interfaceText("设备绑定码")).font(.headline)
                Spacer()
                if let device = pair.device {
                    Text(String(device.uuidString.suffix(4))).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 216, height: 216).accessibilityLabel(locale.interfaceText("电脑绑定二维码"))
            }
            Rectangle().fill(Color.gray.opacity(0.4)).frame(height: 0.5)
            HStack {
                Label(locale.interfaceText(pair.claim == nil ? "用 Sharkode 扫描" : "扫码绑定后自动允许远程连接"), systemImage: "viewfinder").font(.caption)
                Spacer()
                Button(locale.interfaceText("复制配对链接")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(pair.link, forType: .string)
                }.buttonStyle(.plain).font(.caption.weight(.medium))
            }
        }.foregroundStyle(Station.ink).hostPanel()
        .task(id: pair.link) {
            image = BindingCode.image(pair.link).map { NSImage(cgImage: $0, size: .init(width: $0.width, height: $0.height)) }
        }
    }
}


private struct HostPanel: ViewModifier {
    var compact = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content.padding(.horizontal, 16).padding(.vertical, compact ? 3 : 16)
            .background(Station.paper.opacity(reduceTransparency ? 1 : (compact ? 0.94 : 0.68)), in: shape)
            .overlay { shape.strokeBorder(Station.ink.opacity(compact ? 0.15 : 0.35), lineWidth: 0.75).allowsHitTesting(false) }
    }
}

private extension View {
    func hostPanel() -> some View { modifier(HostPanel()) }
}

private struct HostButtonStyle: ButtonStyle {
    enum Role { case primary, icon }
    let role: Role
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        let prominent = role == .primary
        let shape = RoundedRectangle(cornerRadius: role == .icon ? 10 : 16, style:.continuous)
        configuration.label
            .font(.system(size:role == .icon ? 15 : 14,weight:.medium))
            .foregroundStyle(prominent ? Color.white : Station.ink)
            .frame(minHeight:role == .icon ? 32 : 42)
            .background(prominent ? Station.ink.opacity(hovering ? 0.85 : 1) : Color.white.opacity(hovering ? 0.87 : 0.40), in: shape)
            .overlay { shape.strokeBorder(Station.ink.opacity(hovering ? 0.45 : 0.19),lineWidth:0.8).allowsHitTesting(false) }
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.966 : 1))
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration:0.15),value:hovering)
            .animation(reduceMotion ? nil : .spring(duration:0.22),value:configuration.isPressed)
    }
}

private struct SettingsIcon: View {
    let name: String
    var tint: Color = Station.ink.opacity(0.8)

    var body: some View {
        Group {
            if name == "PulseMark" || name == "PilotMark" {
                Image(name).renderingMode(.template).resizable().scaledToFit()
            } else {
                Image(systemName: name).font(.system(size: 14, weight: .medium))
            }
        }.foregroundStyle(tint).frame(width: 18, height: 18).accessibilityHidden(true)
    }
}

private struct SettingDisclosure: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: 8) {
                    SettingsIcon(name: "point.3.connected.trianglepath.dotted")
                    configuration.label
                    Spacer()
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(minHeight: 36).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if configuration.isExpanded { configuration.content.padding(.bottom, 12) }
        }
    }
}

private struct VPNAssistant: View {
    @Environment(\.locale) private var locale
    let server:String
    let port:Int
    @State private var result=""
    @State private var busy=false
    @State private var copied=false

    private func rules() -> String {
        let physical = (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []).filter {
            let kind=SCNetworkInterfaceGetInterfaceType($0) as String?
            return kind == "Ethernet" || kind == "IEEE80211"
        }.compactMap { SCNetworkInterfaceGetBSDName($0) as String? }
        var networks=Set<String>(), first:UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&first)==0 {
            defer { freeifaddrs(first) }
            var entry=first
            while let node=entry {
                let row=node.pointee
                entry=row.ifa_next
                guard physical.contains(String(cString:row.ifa_name)), row.ifa_flags & UInt32(IFF_RUNNING) != 0,
                      let addr=row.ifa_addr, addr.pointee.sa_family==AF_INET, let mask=row.ifa_netmask else {continue}
                let ip=UnsafeRawPointer(addr).assumingMemoryBound(to:sockaddr_in.self).pointee.sin_addr.s_addr
                let bits=UnsafeRawPointer(mask).assumingMemoryBound(to:sockaddr_in.self).pointee.sin_addr.s_addr
                guard bits != 0 else { continue }
                var net=in_addr(s_addr:ip & bits)
                var buffer=[CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET,&net,&buffer,socklen_t(buffer.count)) != nil {
                    networks.insert("IP-CIDR,"+String(cString:buffer)+"/"+String(bits.nonzeroBitCount)+",DIRECT,no-resolve")
                }
            }
        }
        return (["DOMAIN,"+server+",DIRECT"]+networks.sorted()).joined(separator:"\n")
    }

    var body: some View {
        DisclosureGroup(locale.interfaceText("VPN 分流助手")) {
            VStack(alignment:.leading,spacing:8) {
                Text("在 VPN 的按应用分流中，将此应用设为直连。").font(.callout)
                Text(Bundle.main.bundlePath).textSelection(.enabled).font(.caption)
                Text("支持规则列表的客户端可复制域名和本机物理网卡的 IPv4 网段，放在全局规则前。点对点连接也可能经过 VPN。").font(.caption)
                HStack {
                    Button(copied ? "已复制规则" : "复制直连规则") {
                        NSPasteboard.general.clearContents()
                        copied=NSPasteboard.general.setString(rules(),forType:.string)
                    }
                    Button(busy ? "测试中…" : "测试连接") {
                        busy=true
                        Task { @MainActor in
                            defer {busy=false}
                            var parts=URLComponents()
                            parts.scheme="https";parts.host=server;parts.port=port;parts.path="/health"
                            guard let url=parts.url else {result="服务器地址无效";return}
                            var ok=false
                            do {
                                let (_,response)=try await URLSession.shared.data(for:URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:5))
                                ok=(response as? HTTPURLResponse)?.statusCode==204 && response.url?.host==server
                            } catch {}
                            result=(ok ? "服务器可达" : "服务器检查失败")+" · 近 15 秒："+HostVideoPath.recent
                        }
                    }.disabled(busy)
                }
                Text(result.isEmpty ? "请在手机观看画面时测试，以确认实际传输方式。" : result).font(.caption)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
import Foundation
import CoreAudio

// Write only to the exact virtual device. No default-output fallback.
final class SkyOutput: @unchecked Sendable {
    private let lock=NSLock()
    private var ring=[Float](repeating:0,count:5760)
    private var head=0, count=0
    private var device=AudioDeviceID(0)
    private var proc:AudioDeviceIOProcID?
    static func read<T>(_ id:AudioObjectID,_ key:AudioObjectPropertySelector,_ initial:T,scope:AudioObjectPropertyScope=kAudioObjectPropertyScopeGlobal)->T? {
        var a=AudioObjectPropertyAddress(mSelector:key,mScope:scope,mElement:0)
        var n=UInt32(MemoryLayout<T>.size),v=initial
        let ok=withUnsafeMutablePointer(to:&v){AudioObjectGetPropertyData(id,&a,0,nil,&n,$0)}
        return ok==0 ? v:nil
    }
    // The real-time path only accepts exact, known UIDs. Installer files never qualify.
    static let ownUID = "cn.sharkode.microphone.2ch"
    static let blackHoleUID = "BlackHole2ch_UID"

    enum AudioCheck: Equatable {
        case ready, missing, pendingRestart, otherChannels(Int), unavailable, format, speaker

        var hint: String? {
            switch self {
            case .ready: return nil
            case .missing: return "需要 BlackHole 2ch。若已通过 Homebrew 安装，请先重启 Mac。"
            case .pendingRestart: return "已找到驱动，但 macOS 尚未加载。请先重启 Mac，再回来检测，无需重复下载。"
            case .otherChannels(let count): return "检测到 BlackHole \(count)ch。实时传音需要单独安装 BlackHole 2ch，安装后重启 Mac。"
            case .unavailable: return "macOS 暂时无法读取音频设备。请在“音频 MIDI 设置”中确认设备可用，再重新检测。"
            case .format: return "请在“音频 MIDI 设置”中选中此设备，将格式设为 48,000 Hz、双声道、32 位浮点。"
            case .speaker: return "请在“系统设置 → 声音 → 输出”中选择扬声器或耳机，避免把系统声音送入传音设备。"
            }
        }
    }
    struct AudioStatus: Equatable {
        let name: String
        let check: AudioCheck
        var title: String {
            switch check {
            case .ready: return name + " · 48 kHz"
            case .pendingRestart: return name + " · 待加载"
            default: return name
            }
        }
    }
    static func status() -> AudioStatus {
        if let device = resolve() {
            return AudioStatus(name: device.name, check: checkDevice(device.id))
        }
        return inactiveStatus()
    }
    // This check runs in the configuration panel only, never for incoming audio.
    static func inactiveStatus(
        driverRoot: URL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true),
        deviceLookup: (String) -> AudioDeviceID? = lookup
    ) -> AudioStatus {
        func present(_ stem: String) -> Bool {
            let file = driverRoot.appendingPathComponent(stem + ".driver/Contents/Info.plist")
            return FileManager.default.fileExists(atPath: file.path)
        }
        if present("BlackHole2ch") { return AudioStatus(name: "BlackHole 2ch", check: .pendingRestart) }
        if present("SharkodeMicrophone") { return AudioStatus(name: "Sharkode Microphone", check: .pendingRestart) }
        for count in [16, 64] where deviceLookup("BlackHole\(count)ch_UID") != nil || present("BlackHole\(count)ch") {
            return AudioStatus(name: "BlackHole \(count)ch", check: .otherChannels(count))
        }
        return AudioStatus(name: "实时音频组件", check: .missing)
    }

    static func resolve(
        deviceLookup: (String) -> AudioDeviceID? = lookup,
        deviceList: () -> [String: AudioDeviceID] = listedDevices
    ) -> (id: AudioDeviceID, name: String)? {
        let own = deviceLookup(ownUID)
        if let own, checkDevice(own) == .ready { return (own, "Sharkode Microphone") }
        if let id = deviceLookup(blackHoleUID) { return (id, "BlackHole 2ch") }
        // A newly registered HAL device can be visible before UID translation works.
        let listed = deviceList()
        if let id = listed[blackHoleUID] { return (id, "BlackHole 2ch") }
        if let id = own ?? listed[ownUID] { return (id, "Sharkode Microphone") }
        return nil
    }
    static func listedDevices() -> [String: AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0, size % stride == 0 else { return [:] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size / stride))
        let result = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard result == noErr else { return [:] }
        var found = [String: AudioDeviceID]()
        for id in ids.prefix(Int(size / stride)) where id != 0 {
            guard let result = read(id, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?),
                  let uid = result else { continue }
            let key = uid.takeRetainedValue() as String
            if key == ownUID || key == blackHoleUID { found[key] = id }
        }
        return found
    }
    static func find() -> AudioDeviceID? { resolve()?.id }
    static var ready: Bool { find().map(checkDevice) == .ready }
    static func checkFormat(_ format: AudioStreamBasicDescription?, device: AudioDeviceID,
                            speaker: AudioDeviceID?) -> AudioCheck {
        guard let f = format else { return .unavailable }
        guard f.mSampleRate == 48000, f.mChannelsPerFrame == 2, f.mFormatID == kAudioFormatLinearPCM,
              f.mFormatFlags & kAudioFormatFlagIsFloat != 0, f.mBitsPerChannel == 32 else { return .format }
        guard let speaker, speaker != 0, speaker != device else { return .speaker }
        return .ready
    }
    private static func checkDevice(_ id: AudioDeviceID) -> AudioCheck {
        guard read(id, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1 else { return .unavailable }
        let format = read(id, kAudioDevicePropertyStreamFormat, AudioStreamBasicDescription(), scope: kAudioDevicePropertyScopeOutput)
        return checkFormat(format, device: id, speaker: read(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0)))
    }
    fileprivate static func lookup(_ name:String)->AudioDeviceID? {
        var uid=name as CFString
        var addr=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyTranslateUIDToDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        var id:AudioDeviceID=0,n:UInt32=4
        let status=withUnsafePointer(to:&uid){AudioObjectGetPropertyData(1,&addr,UInt32(MemoryLayout<CFString>.size),$0,&n,&id)}
        return status==0 && id != 0 ? id:nil
    }
    static var selected:Bool {
        guard let id=find() else{return false}
        return read(1,kAudioHardwarePropertyDefaultInputDevice,UInt32(0))==id &&
            read(1,kAudioHardwarePropertyDefaultOutputDevice,UInt32(0)) != id
    }
    fileprivate static func setInput(_ id:AudioDeviceID)->Bool {
        var address=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultInputDevice,
            mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        var next=id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),&next)==noErr
    }
    func start() -> Bool {
        guard proc == nil, let id = Self.find(), Self.checkDevice(id) == .ready else { return false }
        device=id
        guard AudioDeviceCreateIOProcIDWithBlock(&proc,id,nil,{[weak self] _,_,_,out,_ in
            self?.render(out)
        })==0,let proc else{return false}
        if AudioDeviceStart(id,proc) != 0 {stop();return false}
        return true
    }
    func push(_ bytes:Data) {
        guard bytes.count==640 else{return}
        lock.withLock {
            bytes.withUnsafeBytes { raw in
                for i in 0..<320 {
                    let a=Float(raw.loadUnaligned(fromByteOffset:i*2,as:Int16.self))/32768
                    let b=Float(raw.loadUnaligned(fromByteOffset:min(i+1,319)*2,as:Int16.self))/32768
                    for j in 0..<3 {
                        if count==ring.count {head=(head+1)%ring.count; count-=1}
                        ring[(head+count)%ring.count]=a+(b-a)*Float(j)/3
                        count+=1
                    }
                }
            }
        }
    }
    func render(_ out:UnsafeMutablePointer<AudioBufferList>){
        let buffers=UnsafeMutableAudioBufferListPointer(out)
        for b in buffers {if let ptr=b.mData {memset(ptr,0,Int(b.mDataByteSize))}}
        guard let first=buffers.first, first.mNumberChannels>0,lock.try() else{return}
        defer {lock.unlock()}
        let frames=min(count,Int(first.mDataByteSize/4/first.mNumberChannels))
        for b in buffers {
            let channels=Int(b.mNumberChannels)
            guard let dst=b.mData?.assumingMemoryBound(to:Float.self),frames*channels*4<=b.mDataByteSize else{continue}
            for i in 0..<frames {for c in 0..<channels {dst[i*channels+c]=ring[(head+i)%ring.count]}}
        }
        head=(head+frames)%ring.count;count-=frames
    }
    func stop(){
        if let proc {AudioDeviceStop(device,proc);AudioDeviceDestroyIOProcID(device,proc);self.proc=nil}
        lock.withLock {head=0;count=0}
    }
    deinit {stop()}
}

// This helper never records. Its parent holds the only writer to stdin.
// A closed pipe also restores the route after the host is killed.
final class SkyCaptureGuard {
    static let argument = "--sky-input-guard"
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private let cable: AudioDeviceID
    private let prior: String
    private var changed = false
    private let input = kAudioDevicePropertyScopeInput
    private struct Control: Hashable {
        let uid:String
        let channel:UInt32
        let selector:UInt32
        var protectedValue:UInt32 {selector == kAudioDevicePropertyMute ? 1 : 0}
    }
    private var owned = [Control:UInt32]()
    private static func uid(_ id:AudioDeviceID)->String? {
        guard let cf=SkyOutput.read(id,kAudioDevicePropertyDeviceUID,nil as Unmanaged<CFString>?) ?? nil else{return nil}
        return cf.takeRetainedValue() as String
    }
    private static var current:AudioDeviceID? {
        SkyOutput.read(system,kAudioHardwarePropertyDefaultInputDevice,UInt32(0))
    }
    init?(){
        guard let id=Self.current,let uid=Self.uid(id),let cable=SkyOutput.find(),SkyOutput.ready else{return nil}
        self.prior=uid
        self.cable=cable
    }
    static func ids(_ id:UInt32,_ key:UInt32,_ scope:UInt32=kAudioObjectPropertyScopeGlobal)->[UInt32]? {
        var a=AudioObjectPropertyAddress(mSelector:key,mScope:scope,mElement:0)
        var n:UInt32=0
        guard AudioObjectGetPropertyDataSize(id,&a,0,nil,&n)==noErr,n%4==0,n<=65536 else{return nil}
        if n==0{return []}
        var values=[UInt32](repeating:0,count:Int(n/4))
        guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&values)==noErr else{return nil}
        return Array(values.prefix(Int(n/4)))
    }
    private func value(_ id:UInt32,_ c:Control)->UInt32? {
        var a=AudioObjectPropertyAddress(mSelector:c.selector,mScope:input,mElement:c.channel)
        var v:UInt32=0,n:UInt32=4
        return AudioObjectGetPropertyData(id,&a,0,nil,&n,&v)==noErr ? v:nil
    }
    private func write(_ id:UInt32,_ c:Control,_ v:UInt32)->Bool {
        var a=AudioObjectPropertyAddress(mSelector:c.selector,mScope:input,mElement:c.channel)
        var raw=v
        guard AudioObjectSetPropertyData(id,&a,0,nil,4,&raw)==noErr else{return false}
        for _ in 0..<10 {
            if value(id,c)==v{return true}
            usleep(3000)
        }
        return false
    }
    private func quiet(_ id:UInt32,_ uid:String,_ channel:UInt32)->Bool {
        for selector in [kAudioDevicePropertyMute,kAudioDevicePropertyVolumeScalar] {
            let key=Control(uid:uid,channel:channel,selector:selector)
            guard let before=value(id,key) else{continue}
            if before==key.protectedValue{return true}
            var a=AudioObjectPropertyAddress(mSelector:selector,mScope:input,mElement:channel)
            var settable:DarwinBoolean=false
            guard AudioObjectIsPropertySettable(id,&a,&settable)==noErr,settable.boolValue else{continue}
            if owned[key]==nil{owned[key]=before}
            if write(id,key,key.protectedValue){return true}
        }
        return false
    }
    func protect()->Bool {
        guard let devices=Self.ids(Self.system,kAudioHardwarePropertyDevices),devices.contains(cable),
              SkyOutput.find()==cable, SkyOutput.ready,
              SkyOutput.read(cable,kAudioDevicePropertyMute,UInt32(0),scope:input) != 1,
              SkyOutput.read(cable,kAudioDevicePropertyVolumeScalar,Float32(0),scope:input) != 0 else{return false}
        for id in devices where id != cable {
            guard let streams=Self.ids(id,kAudioDevicePropertyStreams,input) else{return false}
            if streams.isEmpty || SkyOutput.read(id,kAudioDevicePropertyDeviceIsAlive,UInt32(0))==0{continue}
            guard let uid=Self.uid(id) else{return false}
            if quiet(id,uid,0){continue}
            var channels:UInt32=0
            for stream in streams {
                guard let f=SkyOutput.read(stream,kAudioStreamPropertyVirtualFormat,AudioStreamBasicDescription()),f.mChannelsPerFrame<=128 else{return false}
                channels+=f.mChannelsPerFrame
            }
            guard channels>0,(1...channels).allSatisfy({quiet(id,uid,$0)}) else{return false}
        }
        if Self.current != cable {
            guard !changed, let old=Self.current,Self.uid(old)==prior,SkyOutput.setInput(cable) else{return false}
            changed=true
            for _ in 0..<40 where Self.current != cable{usleep(5000)}
        }
        return Self.current==cable && SkyOutput.selected
    }
    func restore(){
        for _ in 0..<5 {
            if changed,Self.current==cable,let id=SkyOutput.lookup(prior){
                _=SkyOutput.setInput(id)
                for _ in 0..<20 where Self.current==cable{usleep(5000)}
            }
            for (control,previous) in owned {
                guard let id=SkyOutput.lookup(control.uid),let v=value(id,control) else{continue}
                if v != control.protectedValue || write(id,control,previous){owned.removeValue(forKey:control)}
            }
            if owned.isEmpty && (!changed || Self.current != cable){return}
            usleep(40000)
        }
    }
    static func run(){
        var info=stat()
        guard fstat(STDIN_FILENO,&info)==0,info.st_mode & S_IFMT == S_IFIFO,
              let exe=Bundle.main.executablePath else{return}
        let fd=open(exe,O_RDONLY)
        guard fd>=0 else{return}
        defer{close(fd)}
        // A previous session may still be restoring its devices.
        var locked=false
        for _ in 0..<30 {
            if flock(fd,LOCK_EX|LOCK_NB)==0 {locked=true;break}
            usleep(10000)
        }
        guard locked,let guardMic=SkyCaptureGuard() else{return}
        defer{guardMic.restore()}
        guard guardMic.protect() else{return}
        signal(SIGPIPE,SIG_IGN)
        var marker:UInt8=1
        guard Darwin.write(STDOUT_FILENO,&marker,1)==1 else{return}
        var pipe=pollfd(fd:STDIN_FILENO,events:Int16(POLLIN),revents:0)
        while true {
            let status=poll(&pipe,1,200)
            if status<0 && errno==EINTR{continue}
            if status != 0 || !guardMic.protect(){return}
        }
    }
}

@MainActor final class SkyInputLease {
    private let process=Process()
    private let signal=Pipe()
    private let reply=Pipe()
    var alive:Bool {process.isRunning}
    func start() async ->Bool {
        guard let url=Bundle.main.executableURL else{return false}
        process.executableURL=url
        process.arguments=[SkyCaptureGuard.argument]
        process.standardInput=signal
        process.standardOutput=reply
        do {try process.run()}catch{return false}
        var fd=pollfd(fd:reply.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
        for _ in 0..<120 {
            if poll(&fd,1,0)>0{
                var marker:UInt8=0
                return Darwin.read(fd.fd,&marker,1)==1 && marker==1 && alive
            }
            if !alive || Task.isCancelled{return false}
            try? await Task.sleep(for:.milliseconds(10))
        }
        return false
    }
    func end(){try? signal.fileHandleForWriting.close()}
    deinit{try? signal.fileHandleForWriting.close()}
}

#if canImport(SharkPeer)
import SharkPeer
import Security
import CryptoKit
import LocalAuthentication

@MainActor final class SkyConsent: ObservableObject {
    static let shared=SkyConsent()
    private let key="sky.trustedPhone.v1"
    @Published private(set) var remembered=UserDefaults.standard.data(forKey:"sky.trustedPhone.v1")
    @Published var routeHint=""
    @Published private(set) var phone:Data?
    private var channel:UUID?
    func attach(_ channel:UUID) {self.channel=channel;phone=nil}
    func identify(_ channel:UUID,_ digest:Data) {
        if self.channel==channel && phone==nil {phone=digest}
    }
    func detach(_ channel:UUID) {
        if self.channel==channel {phone=nil;self.channel=nil}
    }
    func permits(_ channel:UUID)->Bool {
        self.channel==channel && phone != nil && phone==remembered
    }
    func remember(_ digest:Data) async throws {
        guard digest==phone else {throw LinkError("手机已切换，请重新确认。")}
        let approved=try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
            localizedReason:"允许这台手机在下次连接时使用实时传音")
        guard approved,phone==digest,remembered==nil else {throw LinkError("手机已切换，请重新确认。")}
        UserDefaults.standard.set(digest,forKey:key)
        remembered=digest
    }
    func revoke(){
        remembered=nil
        UserDefaults.standard.removeObject(forKey:key)
        SkyReceiver.current?.stop()
        #if PILOT_HOST
        RemotePilot.shared.close()
        #endif
    }
    static func label(_ id:Data)->String { id.prefix(4).map{String(format:"%02X",$0)}.joined() }
}

private struct SetupLink: View {
    let status: String
    var body: some View {
        HStack(spacing: 8) {
            Text(status).lineLimit(1)
            Image(systemName: "chevron.right").font(.caption)
        }.foregroundStyle(.secondary)
    }
}

private func setupMark(_ done: Bool) -> some View {
    Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed")
        .foregroundStyle(done ? Color.green : Color.secondary).frame(width: 16)
        .accessibilityLabel(done ? "已完成" : "待完成")
}

private func setupRow(_ title: String, _ done: Bool, _ action: String,
                      alwaysShow: Bool = false, enabled: Bool = true,
                      _ perform: @escaping () -> Void) -> some View {
    HStack(spacing: 10) {
        setupMark(done)
        Text(title).lineLimit(1).truncationMode(.middle)
        Spacer()
        if !done || alwaysShow { Button(action, action: perform).controlSize(.small).disabled(!enabled) }
    }.frame(minHeight: 24)
}

private struct PhoneAudioConsent: View {
    @ObservedObject var host: Host
    @Binding var pending: Bool
    var completed: Bool? = nil
    @ObservedObject private var consent = SkyConsent.shared
    @State private var note = ""
    var body: some View {
        VStack(alignment:.leading,spacing:9){
            HStack(spacing: 10) {
                if let completed { setupMark(completed) }
                if consent.remembered != nil {
                    Text("仅允许已记住的手机传音")
                } else {
                    Text("允许已配对手机传音")
                    Spacer()
                    Toggle("允许已配对手机传音", isOn: Binding(get: { host.microphoneAllowed }, set: { host.allowMicrophone($0) }))
                        .labelsHidden().toggleStyle(.switch)
                        .disabled(host.account == nil || !host.online || pending)
                }
            }
            if let id=consent.remembered {
                HStack {
                    Text("仅允许 · "+SkyConsent.label(id)).monospacedDigit()
                    Spacer()
                    Button("撤销"){host.allowPilotVoice(false);host.allowMicrophone(false);consent.revoke()}.disabled(pending)
                }
            } else if let id=consent.phone {
                HStack {
                    Text("手机 · "+SkyConsent.label(id)).font(.system(.body,design:.monospaced))
                    Spacer()
                    Button("仅允许这台手机"){
                        pending=true;note=""
                        Task {
                            defer {pending=false}
                            do {
                                try await consent.remember(id)
                                host.allowPilotVoice(false)
                                host.allowMicrophone(false)
                            } catch {note=(error as? LinkError)?.message ?? "未保存授权，请重新验证。"}
                        }
                    }.disabled(pending || host.account==nil || !host.online)
                }
            } else {
                Text("在手机上直连这台 Mac 的桌面，即可记住这台手机。").font(.caption)
            }
            if consent.phone != nil && consent.remembered == nil {
                Text("请核对手机提示里的识别码。仅允许这台手机后，其他手机将无法传音。").font(.caption).foregroundStyle(.secondary)
            }
            if !note.isEmpty {Text(note).foregroundStyle(.orange)}
        }.frame(maxWidth:.infinity,alignment:.leading).hostPanel()
    }
}

#if PILOT_HOST
@MainActor private extension PilotSetupState {
    init(modelName: String, screen: Bool, input: Bool, host: Host, consent: SkyConsent) {
        self.init(model: !modelName.isEmpty, screen: screen, input: input, paired: host.account != nil,
                  connected: host.online, audio: Self.audioAuthorized(all: host.pilotVoiceAllowed,
                    remembered: consent.remembered, current: consent.phone))
    }
}

private struct PilotSetup: View {
    @ObservedObject var host: Host
    @Binding var screen: Bool
    @Binding var input: Bool
    @Binding var model: String
    let refresh: () -> Void
    let screenGrant: () -> Void
    let inputGrant: () -> Void
    let bind: () -> Void
    @AppStorage(PilotJournal.key) private var recording = false
    @ObservedObject private var remote = RemotePilot.shared
    @ObservedObject private var consent = SkyConsent.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @StateObject private var editor = Workspace()
    @AppStorage(BailianProfile.mode) private var realtime=false
    @State private var realtimeEditor=false

    static func savedModel() -> String {
        if UserDefaults.standard.bool(forKey:BailianProfile.mode) {
            return BailianProfile.saved()?.model ?? ""
        }
        guard let profile = SecureStore.read(PilotProfile.self, PilotStore.model) else { return "" }
        let workspace = Workspace()
        do { try profile.apply(to: workspace); return workspace.model } catch { return "" }
    }

    // Read live bindings inside the sheet, even when the parent displays only "已关闭".
    private var state: PilotSetupState {
        PilotSetupState(modelName: model, screen: screen, input: input, host: host, consent: consent)
    }

    private var summary: String {
        if !remote.allowed { return state.ready ? "手机唤醒已关闭" : "手机唤醒已关闭 · 待完成 \(state.remaining) 项" }
        if remote.owner != nil { return "按 " + remote.shortcut + " 停止当前任务" }
        return state.ready ? "已就绪，手机直连后即可使用" : "还有 \(state.remaining) 项待完成"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image("PilotMark").resizable().scaledToFit().frame(width:30,height:30).foregroundStyle(.purple)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sharkode Pilot").font(.title2.bold())
                    Text(summary).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    refresh()
                    model = Self.savedModel()
                } label: { Image(systemName: "arrow.clockwise") }.help("重新检测")
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("允许手机唤醒 Pilot")
                    Spacer()
                    Toggle("允许手机唤醒 Pilot", isOn: Binding(get: { remote.allowed }, set: { enabled in
                        if enabled && consent.remembered == nil { host.allowPilotVoice(true) }
                        remote.allow(enabled)
                    }))
                        .labelsHidden().toggleStyle(.switch)
                }
                Divider().padding(.vertical, 3)
                Picker("模型模式",selection:Binding(get:{realtime},set:{value in
                    if value && BailianProfile.saved()==nil {realtimeEditor=true;return}
                    realtime=value
                    model=Self.savedModel()
                })){
                    Text("普通视觉").tag(false)
                    Text("实时交互").tag(true)
                }.pickerStyle(.segmented).disabled(remote.owner != nil)
                if realtime {
                    LiveTraceOptions()
                    Text("手机确认免提后持续传音和目标窗口画面，直接说话即可操作。退出即停。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                } else {
                Toggle("说话时提前启动应用", isOn: Binding(get: { remote.prelaunch }, set: { remote.setPrelaunch($0) }))
                    .toggleStyle(.switch).disabled(!remote.allowed)
                Text("听清打开指令后，可在后台启动应用。取消语音不会关闭已启动的应用。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false, vertical:true)
                }
                setupRow(state.model ? "模型 · " + model : "配置模型", state.model, state.model ? "更改模型" : "去配置",
                         alwaysShow: true, enabled: remote.owner == nil) {
                    if realtime {realtimeEditor=true;return}
                    if let profile = SecureStore.read(PilotProfile.self, PilotStore.model) { try? profile.apply(to: editor) }
                    editing = true
                }
                setupRow("屏幕录制", state.screen, "去授权", screenGrant)
                setupRow("辅助功能", state.input, "去授权", inputGrant)
                setupRow("绑定手机", state.paired, "去绑定", enabled: state.screen && state.input, bind)
                setupRow("允许远程连接", state.connected, "开启",
                         enabled: state.paired && state.screen && state.input) { host.allow(true) }
                if PilotJournal.available {
                    Divider()
                    Toggle("本机任务回放", isOn: $recording).toggleStyle(.switch)
                    Text("仅开发版。保存脱敏指令、动作和画面预览，自动遮挡可能遗漏。最近 12 次，最长 24 小时。敏感操作前请关闭。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("打开记录文件夹") { PilotJournal.maintain(show: true) }
                        Spacer()
                        Button("清空记录", role: .destructive) { PilotJournal.maintain(clear: true) }
                    }
                }
                if PilotClickProbe.available {
                    Divider()
                    PilotProbeSwitch().toggleStyle(.switch)
                    PilotProbeOptions()
                    Text("仅拦截点击落点，其他操作仍会执行。预览 20 秒后关闭。")
                        .font(.caption).foregroundStyle(.secondary)
                    if state.model && remote.owner == nil { PilotTrialButton() }
                }
            }.hostPanel()
            if let remembered=consent.remembered {
                Text("仅允许已记住的手机 · "+SkyConsent.label(remembered)).font(.caption)
            } else if !host.pilotVoiceAllowed {
                setupRow("允许已配对手机发送 Pilot 指令",false,"允许",enabled:host.online) {host.allowPilotVoice(true)}
            }
            if consent.remembered != nil && !state.audio {
                Text("当前连接的手机与已记住的手机不一致。请换回已记住的手机，或撤销后重新授权。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if remote.owner != nil { Button("停止 Pilot") { remote.close() }.tint(.red) }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 435)
        .onAppear { model = Self.savedModel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .sheet(isPresented:$realtimeEditor,onDismiss:{model=Self.savedModel()}) {
            BailianSettings {
                remote.close()
                realtime=BailianProfile.saved() != nil
            }
        }
        .sheet(isPresented: $editing, onDismiss: { editor.key = "" }) {
            PilotModelEditor(lab: editor) { profile in
                remote.close()
                model = profile?.model ?? ""
                if profile == nil { editor.address = ""; editor.model = ""; editor.key = "" }
            }
        }
    }
}
#endif

private struct SkySetup:View {
    @ObservedObject private var consent=SkyConsent.shared
    var closeWindow:(()->Void)? = nil
    @ObservedObject var host:Host
    @Environment(\.dismiss) private var dismiss
    @State private var installed=false
    @State private var chat=false
    @State private var access=false
    @State private var note=""
    @State private var audio = SkyOutput.status()
    @State private var pending=false
    private func refresh(){
        let space=NSWorkspace.shared
        chat=space.urlForApplication(withBundleIdentifier:"com.openai.chat") != nil
        installed=space.urlForApplication(withBundleIdentifier:SkyLauncher.identifier).map(SkyLauncher.trusted) ?? false
        access=HostAccess.granted
        audio = SkyOutput.status()
        if audio.check == .ready {UserDefaults.standard.removeObject(forKey:"sky.resumeSetup")}
    }
    private var audioInstaller: URL? {
        Bundle.main.url(forResource: "SharkodeMicrophone", withExtension: "pkg")
    }
    private var audioAction: String {
        switch audio.check {
        case .missing: return audioInstaller == nil ? "获取 BlackHole 2ch" : "安装音频组件"
        case .otherChannels: return audioInstaller == nil ? "安装 2ch" : "安装音频组件"
        case .pendingRestart: return "重新检测"
        case .speaker: return "声音设置"
        default: return "音频设置"
        }
    }
    private func handleAudioAction() {
        audio = SkyOutput.status()
        switch audio.check {
        case .missing, .otherChannels:
            if NSWorkspace.shared.open(audioInstaller ?? URL(string: "https://existential.audio/blackhole/")!) {
                UserDefaults.standard.set(Date(),forKey:"sky.resumeSetup")
            }
        case .speaker:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
        case .format, .unavailable:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Audio MIDI Setup.app"))
        case .ready, .pendingRestart: break
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:12){
                Image(systemName:"sparkles").font(.system(size:26)).foregroundStyle(.blue)
                VStack(alignment:.leading,spacing:3){
                    Text("Skydive").font(.title2.bold())
                    Text(consent.routeHint.isEmpty ? "传音期间切换到虚拟输入，其他麦克风临时静音，会议也会受影响。结束后恢复。" : consent.routeHint)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                Spacer()
                Button { refresh() } label:{ Image(systemName:"arrow.clockwise") }.help("重新检测")
            }
            Button("一键检查并配置") {
                refresh()
                note=""
                if !chat && !installed { NSWorkspace.shared.open(URL(string:"https://chatgpt.com/download/")!) }
                else if !installed { note="请在 ChatGPT 中打开一次 SkyDive，再回来继续。" }
                else if audio.check != .ready {
                    if audio.check == .pendingRestart { note="安装完成后请重启 Mac，再从手机打开 SkyDive。" }
                    else { handleAudioAction() }
                } else if !host.microphoneAllowed && consent.remembered == nil { note="请核对下方手机并允许传音。" }
                else { Task { note = await SkyLauncher.ensureOpen(reopen:true) == nil ? "请从 ChatGPT 打开 SkyDive。" : "已打开 SkyDive，请在手机上继续。" } }
            }.buttonStyle(.borderedProminent)
            VStack(alignment:.leading,spacing:6){
                setupRow("ChatGPT for Mac",chat,"下载") {
                    NSWorkspace.shared.open(URL(string:"https://chatgpt.com/download/")!)
                }
                setupRow(installed ? "Skydive 已安装":"Skydive 尚未就绪",installed,"设置指南"){
                    NSWorkspace.shared.open(URL(string:"https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac")!)
                }
                setupRow(audio.title, audio.check == .ready, audioAction) { handleAudioAction() }
                if let hint = audio.check.hint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 24)
                }
                if case .otherChannels = audio.check, audioInstaller == nil {
                    Text(verbatim: "brew install --cask blackhole-2ch")
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(.leading, 24)
                }
                setupRow("Sharkode 屏幕录制与辅助功能",access,"前往设置"){
                    let permission: HostPermission = HostPermission.screen.granted ? .accessibility : .screen
                    permission.openSettings()
                }
            }.hostPanel()
            Text("首次使用，请在 ChatGPT 中打开 Skydive，按提示允许屏幕录制、控制和麦克风，并选中语音模式。需要有使用资格的账号。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            PhoneAudioConsent(host: host, pending: $pending)
            if !note.isEmpty { Text(note).foregroundStyle(.orange) }
            Text("传音期间会临时切换系统输入，其他使用该输入的应用也能听到。结束后恢复。").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("打开 Skydive"){
                    Task {if await SkyLauncher.ensureOpen(reopen:true)==nil {note="请先从 ChatGPT 启动 Skydive。"}}
                }.disabled(!installed)
                Spacer()
                Button("完成"){if let closeWindow {closeWindow()} else {dismiss()}}.keyboardShortcut(.defaultAction).disabled(pending)
            }
        }.padding(22).frame(width:435)
        .task {
            refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)){_ in refresh()}
    }
}

@MainActor enum SkyLauncher {
    static let identifier="com.openai.sky.dive"
    static func trusted(_ url:URL)->Bool {
        var code:SecStaticCode?, requirement:SecRequirement?
        let rule="anchor apple generic and identifier \"com.openai.sky.dive\" and certificate leaf[subject.OU] = \"2DC432GLL2\""
        guard SecStaticCodeCreateWithPath(url as CFURL,[],&code)==errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString,[],&requirement)==errSecSuccess, let requirement else {return false}
        return SecStaticCodeCheckValidity(code,[],requirement)==errSecSuccess
    }
    static func ensureOpen(reopen:Bool) async -> NSRunningApplication? {
        let existing=NSRunningApplication.runningApplications(withBundleIdentifier:identifier).first { !$0.isTerminated }
        guard let url=existing?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier:identifier),
              trusted(url) else {return nil}
        if let existing,!reopen {return existing}
        let config=NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance=false
        config.activates=true
        config.promptsUserIfNeeded=false
        guard let app=try? await NSWorkspace.shared.openApplication(at:url,configuration:config),
              app.bundleIdentifier==identifier,!app.isTerminated else {return nil}
        return app
    }
}

@MainActor final class SkyReceiver {
    static var sharing = false
    static var allowed = false
    static weak var setupHost:Host?
    private static var setupWindow:NSWindow?
    private static var lastSetup = Date.distantPast
    private static func showSetup() {
        guard let host=setupHost, Date().timeIntervalSince(lastSetup)>5 else {return}
        lastSetup=Date()
        if setupWindow?.isVisible != true {
            let window=NSWindow()
            window.styleMask=[.titled,.closable]
            window.title="Sharkode · SkyDive"
            window.isReleasedWhenClosed=false
            window.contentViewController=NSHostingController(rootView:SkySetup(closeWindow:{[weak window] in window?.close()},host:host))
            window.center()
            setupWindow=window
        }
        NSApp.activate(ignoringOtherApps:true)
        setupWindow?.makeKeyAndOrderFront(nil)
    }
    static weak var current: SkyReceiver?
    private let channel=UUID()
    private var pilotAuthorized:Bool {
        guard Self.sharing else {return false}
        let consent=SkyConsent.shared
        if consent.remembered != nil {return consent.permits(channel)}
        return Self.setupHost?.pilotVoiceAllowed == true
    }
    private var authorized:Bool { Self.sharing && (Self.allowed || SkyConsent.shared.permits(channel)) }
    private var lease:SkyInputLease?
    private var checked=ContinuousClock.now
    private func inspectCapture(){
        guard checked.duration(to:.now) > .milliseconds(750),let target=SkyOutput.find() else{return}
        checked = .now
        guard #available(macOS 14.2,*),let processes=SkyCaptureGuard.ids(1,kAudioHardwarePropertyProcessObjectList) else{return}
        var verified=false,conflict=false
        for pid in processes {
            guard SkyOutput.read(pid,kAudioProcessPropertyIsRunningInput,UInt32(0))==1,
                  let cf=SkyOutput.read(pid,kAudioProcessPropertyBundleID,nil as Unmanaged<CFString>?) ?? nil,
                  [SkyLauncher.identifier,"com.openai.chat"].contains(cf.takeRetainedValue() as String),
                  let ids=SkyCaptureGuard.ids(pid,kAudioProcessPropertyDevices,kAudioDevicePropertyScopeInput) else{continue}
            if ids.contains(target){verified=true}
            if ids.contains(where:{$0 != target}){conflict=true}
        }
        let hint=conflict ? "检测到 ChatGPT 或 SkyDive 使用其他输入。请选系统默认麦克风，重新开启语音。" :
            (verified ? "已检测到 ChatGPT 或 SkyDive 使用虚拟输入。其他麦克风已临时静音。" : "虚拟输入已接管，暂未确认 SkyDive 正在拾音。")
        if SkyConsent.shared.routeHint != hint {SkyConsent.shared.routeHint=hint}
    }
    let output=SkyOutput()
    var token=Data()
    var received=ContinuousClock.now
    var owner:NSRunningApplication?
    private var modeID=Data()
    private var modeApp:NSRunningApplication?
    var frames=0
    init(){
        NotificationCenter.default.addObserver(self,selector:#selector(onQuit),
            name:NSApplication.willTerminateNotification,object:nil)
    }
    @objc private func onQuit(_ note:Notification){stop()}
    func stop(){
        output.stop();token.removeAll();owner=nil
        lease?.end();lease=nil
        if Self.current === self { Self.current=nil;SkyConsent.shared.routeHint="" }
    }
    func run(_ peer:PeerLink,display:@escaping ()->String,valid:@escaping ()->Bool,watching:@escaping ()->Bool) async {
        let consent=SkyConsent.shared
        guard valid(), !Task.isCancelled else {return}
        var setupRequest=Data()
        consent.attach(channel)
        defer {
            #if PILOT_HOST
            RemotePilot.shared.close(channel)
            #endif
            stop();consent.detach(channel)
        }
        do {
            while valid() && !Task.isCancelled {
                let d=try await Task.detached {try peer.readMic(150)}.value
                guard valid(), !Task.isCancelled else{return}
                #if PILOT_HOST
                RemotePilot.shared.poll(channel)
                #endif
                if let lease {
                    if !watching() || !authorized || owner?.isTerminated != false || received.duration(to:.now) > .milliseconds(1500) || !SkyOutput.selected || !lease.alive {
                        stop()
                    } else {inspectCapture()}
                }
                if d.count==33,d.first==13 {
                    consent.identify(channel,Data(SHA256.hash(data:d.dropFirst())))
                    continue
                }
                #if PILOT_HOST
                let pilot = RemotePilot.shared
                if let kind = d.first, kind >= 20 || (kind == 3 && pilot.owner == channel) {
                    if let reply = pilot.handle(d, channel:channel, display:display(),
                        credential:SpeechGateway.deviceToken(Host.storedAccount()),
                        permission:{ [weak self] in
                            self?.pilotAuthorized == true && valid() && watching() && SkyReceiver.current == nil
                        }) {
                        if reply.first==42,pilot.owner==channel {
                            pilot.notifyLive={packet in try? peer.sendMic(packet)}
                        }
                        try? peer.sendMic(reply)
                    }
                    continue
                }
                if pilot.owner != nil, d.count == 17, d.first == 1 || d.first == 10 {
                    try? peer.sendMic(Data([4]) + d.dropFirst())
                    continue
                }
                #endif
                guard d.count==17 || d.count==657 else{continue}
                let id=Data(d[1..<17])
                // Setup can present local UI, never grant access or start recording.
                if d.count==17 && (d.first==14 || d.first==15) {
                    guard Self.sharing, watching() else {continue}
                    if d.first==14 && setupRequest != id {
                        setupRequest=id
                        Self.showSetup()
                    }
                    guard setupRequest==id else {continue}
                    let ready=authorized && SkyOutput.ready &&
                        NSWorkspace.shared.urlForApplication(withBundleIdentifier:SkyLauncher.identifier).map(SkyLauncher.trusted)==true
                    try? peer.sendMic(Data([ready ? 16:17])+id)
                    continue
                }
                if d.first==12 && d.count==17 {
                    guard id==modeID, authorized, watching(),
                          Self.current == nil || Self.current === self else {continue}
                    stop()
                    let app=modeApp
                    modeID.removeAll();modeApp=nil
                    if let app,!app.isTerminated,app.bundleIdentifier==SkyLauncher.identifier {
                        _=app.terminate()
                    }
                    continue
                }
                if (d.first==1 || d.first==10) && d.count==17 {
                    let prepare=d.first==10
                    guard authorized,watching(),Self.current == nil || Self.current === self else {try? peer.sendMic(Data([4])+id);continue}
                    guard SkyOutput.ready else {stop();try? peer.sendMic(Data([7])+id);continue}
                    if lease==nil {
                        let guardMic=SkyInputLease()
                        lease=guardMic
                        Self.current=self
                        guard await guardMic.start(),lease === guardMic,SkyOutput.selected else {
                            stop()
                            consent.routeHint="无法确认麦克风隔离，传音未启动。请检查虚拟输入及其他录音设备。"
                            try? peer.sendMic(Data([7])+id);continue
                        }
                    }
                    guard valid(),!Task.isCancelled,authorized,watching(),lease?.alive==true else{stop();return}
                    let opened=await SkyLauncher.ensureOpen(reopen:prepare)
                    guard valid(),!Task.isCancelled else{return}
                    guard authorized,watching(),Self.current === self,lease?.alive==true,SkyOutput.selected else {stop();try? peer.sendMic(Data([4])+id);continue}
                    guard let app=opened,!app.isTerminated else {stop();try? peer.sendMic(Data([6])+id);continue}
                    if prepare {
                        owner=app;modeID=id;modeApp=app;received = .now
                        try? peer.sendMic(Data([11])+id);continue
                    }
                    if modeApp !== app {modeID=id;modeApp=app}
                    output.stop()
                    guard output.start() else {stop();try peer.sendMic(Data([7])+id);continue}
                    owner=app;token=id;received = .now;frames=0
                    app.activate(options:[])
                    try? peer.sendMic(Data([2])+id)
                } else if id==token {
                    if d.first==3 {stop();continue}
                    guard d.first==8,d.count==657 else{continue}
                    received = .now
                    output.push(Data(d.suffix(640)))
                    frames+=1
                    if frames%8==1 {try? peer.sendMic(Data([9])+id)}
                }
            }
        } catch {}
    }
}
#endif

// Use the official profile manager. Never patch another application's signed bundle.
private enum HarnessIntegration {
    static var root: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support/Sharkode/Plugins/CanvasDSH")
    }
    static var profile: URL {
        let base = ProcessInfo.processInfo.environment["DSH_HOME"].map { URL(fileURLWithPath:$0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh")
        return base.appendingPathComponent("profiles/desktop/package.json")
    }
    static var registered:Bool {
        guard let data = try? Data(contentsOf:profile),
              let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let dsh = json["dsh"] as? [String:Any], let config = dsh["profile"] as? [String:Any],
              let bundles = config["bundles"] as? [String] else { return false }
        return bundles.contains("@sharkode/canvas")
    }
    @MainActor static var app:URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.deepseek.dsh")
    }
    static func syncFiles() throws {
        let fm = FileManager.default
        guard let source = Bundle.main.url(forResource:"CanvasDSH",withExtension:nil) else {
            throw LinkError("当前安装包缺少 Canvas 插件，请更新 Sharkode。")
        }
        for name in ["locale/zh.json","locale/en.json","icon.svg","cordis.patch.yml","index.js","package.json"] {
            let target = root.appendingPathComponent(name)
            let data = try Data(contentsOf:source.appendingPathComponent(name))
            if (try? Data(contentsOf:target)) == data { continue }
            try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
            try data.write(to:target,options:.atomic)
        }
    }
    static func configure(_ cli:URL, enable:Bool) throws {
        if enable { try syncFiles() }
        let arguments = ["plugin","--profile","desktop"] + (enable ? ["add","link:"+root.path] : ["remove","@sharkode/canvas"])
        let environment = ProcessInfo.processInfo.environment.merging(["CI":"true","NO_UPDATE_NOTIFIER":"1","npm_config_offline":"true"]) { _,v in v }
        let result = ProcessRunner.runSync(.init(binary: cli.path, arguments: arguments,
            environment: environment, timeoutSeconds: 35, maxOutputBytes: 0))
        if case .failure(.timedOut) = result { throw LinkError("插件配置超时，请退出 Harness 后重试。") }
        guard case .success(let output) = result, output.exitCode == 0, registered == enable else {
            throw LinkError("插件配置未完成，请更新 DeepSeek Harness 并退出后重试。")
        }
        if !enable { removeFiles() }
    }
    static func removeFiles() {
        let fm = FileManager.default
        for name in ["locale/zh.json","locale/en.json","icon.svg","cordis.patch.yml","index.js","package.json"] {
            try? fm.removeItem(at:root.appendingPathComponent(name))
        }
    }
    @MainActor static func change(enable:Bool) async throws {
        guard let app else { throw LinkError("未找到 DeepSeek Harness 桌面版。") }
        let cli = app.appendingPathComponent("Contents/Resources/runtime/cli/bin/dsh")
        guard FileManager.default.isExecutableFile(atPath:cli.path) else { throw LinkError("请更新 DeepSeek Harness 桌面版。") }
        if !FileManager.default.fileExists(atPath:profile.path) {
            NSWorkspace.shared.open(app)
            throw LinkError("已打开 DeepSeek Harness，完成首次设置后请再次启用。")
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier:"com.deepseek.dsh")
        for item in running { _ = item.terminate() }
        for _ in 0..<60 where running.contains(where:{ !$0.isTerminated }) {
            try await Task.sleep(for:.milliseconds(150))
        }
        guard running.allSatisfy({$0.isTerminated}) else {throw LinkError("请先在 DeepSeek Harness 完成当前任务并退出。")}
        defer { if !running.isEmpty || enable { NSWorkspace.shared.open(app) } }
        try await Task.detached(priority:.userInitiated) {try configure(cli,enable:enable)}.value
    }
}
