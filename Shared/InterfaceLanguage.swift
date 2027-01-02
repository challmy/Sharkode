import SwiftUI

enum InterfaceLanguage: String, CaseIterable, Identifiable {
    case simplified = "zh-Hans", english = "en", japanese = "ja", korean = "ko"
    case traditional = "zh-Hant", spanish = "es"

    static let preference = "Sharkode.interfaceLanguage"
    var id: Self { self }
    var name: String {
        switch self {
        case .simplified: "简体中文"
        case .english: "English"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .traditional: "繁體中文"
        case .spanish: "Español"
        }
    }
}

struct InterfaceLocale: ViewModifier {
    @AppStorage(InterfaceLanguage.preference) private var language = InterfaceLanguage.simplified
    func body(content: Content) -> some View {
        content.environment(\.locale, Locale(identifier: language.rawValue))
    }
}

struct InterfaceLanguagePicker: View {
    @Environment(\.locale) private var locale
    @AppStorage(InterfaceLanguage.preference) private var language = InterfaceLanguage.simplified
    var compact = false
    var body: some View {
        if compact {
            Menu {
                ForEach(InterfaceLanguage.allCases) { item in
                    Button { language = item } label: {
                        if item == language { Label(item.name, systemImage: "checkmark") }
                        else { Text(verbatim: item.name) }
                    }
                }
            } label: {
                Image(systemName: "globe").frame(width: 44, height: 44)
            }.accessibilityLabel(locale.interfaceText("语言")).accessibilityIdentifier("guest-language")
        } else { choices }
    }
    private var choices: some View {
        Picker(selection: $language) {
            ForEach(InterfaceLanguage.allCases) { item in
                Text(verbatim: item.name).tag(item)
            }
        } label:{Label(locale.interfaceText("语言"),systemImage:"globe")}.accessibilityIdentifier("interface-language")
    }
}

// Resolve existing display messages in the selected bundle, including messages from a host.
// Device names, transcripts and conversation titles are supplied separately as arguments.
extension Locale {
    func interfaceText(_ key: String, _ argument: String? = nil) -> String {
        // Older hosts send keychain errors with the OSStatus already interpolated.
        // Translate only these two known messages and preserve the diagnostic code.
        if argument == nil, key.hasSuffix("）。"), let open = key.lastIndex(of:"（"),
           let status = Int(key[key.index(after:open)..<key.index(key.endIndex,offsetBy:-2)]) {
            let stem = String(key[..<open])
            if stem == "无法定位本机凭据" || stem == "无法清理本机凭据" {
                return interfaceText(stem + "（%@）。", String(status))
            }
        }
        let resource = Bundle.main.path(forResource: identifier, ofType: "lproj")
        let value = resource.flatMap(Bundle.init(path:))?.localizedString(forKey: key, value: key, table: nil) ?? key
        return argument.map { String(format: value, locale: self, $0) } ?? value
    }
}

#if os(macOS)
import Sparkle
@MainActor private enum MacReleaseInstaller {
    static let localPilot = Bundle.main.bundleIdentifier == "org.example.community.host.pilotdev"
    static let controller = SPUStandardUpdaterController(startingUpdater:true,updaterDelegate:nil,userDriverDelegate:nil)
}
#endif
private struct ReleaseMessage: Decodable { let version:String; let build:Int; let notes:String; let minimumBuild:Int? }
struct ReleaseReminder: ViewModifier {
    var onRequired: () -> Void = {}
    @State private var required: ReleaseMessage?
    @State private var checking = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var message: ReleaseMessage?
    @State private var presented = false
    @AppStorage("Sharkode.lastReleaseNotice") private var last = ""
    #if os(iOS)
    private let platform = "ios"
    private let destination = "https://apps.apple.com/app/id0000000000"
    #else
    private let platform = "macos"
    private let destination = "https://gateway.example.invalid/"
    #endif
    func body(content:Content)->some View {
        Group {
            if let n = required {
                ScrollView {
                    VStack(spacing:16) {
                        Image(systemName:"arrow.down.app").font(.largeTitle)
                        Text("请更新 Sharkode 后继续使用").font(.headline)
                        Text("Sharkode "+n.version+" ("+String(n.build)+")")
                        Text(n.notes).foregroundStyle(.secondary)
                        Button("前往更新",action:update).buttonStyle(.borderedProminent)
                        Button("重新检查"){ Task { await check() } }.disabled(checking)
                    }.multilineTextAlignment(.center).frame(maxWidth:.infinity).padding(32)
                }
            } else { content }
        }.task(id:phase) {
            guard phase == .active else{return}
            #if os(macOS)
            guard !MacReleaseInstaller.localPilot else { return }
            #endif
            while !Task.isCancelled {
                await check()
                do { try await Task.sleep(for:.seconds(90)) } catch {return}
            }
        }
        #if os(macOS)
        // Keep optional notices inside the console. An alert sheet can block
        // remote input even when that sheet is excluded from screen capture.
        .safeAreaInset(edge:.top,spacing:0) {
            if presented, required == nil, let n = message {
                HStack(spacing:10) {
                    Image(systemName:"arrow.down.circle.fill").font(.title2)
                    VStack(alignment:.leading,spacing:3) {
                        Text("Sharkode " + n.version + " 可更新").font(.headline)
                        if !n.notes.isEmpty { Text(n.notes).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(n.notes) }
                    }
                    Spacer(minLength:4)
                    Button("稍后") { presented=false }.buttonStyle(.borderless)
                    Button("更新") { presented=false; update() }.buttonStyle(.borderedProminent)
                }.padding(12).background(.regularMaterial)
            }
        }
        #else
        .alert("发现新版本",isPresented:$presented,presenting:message){ _ in
            Button("前往更新",action:update)
            Button("稍后",role:.cancel){}
        } message:{ n in Text("Sharkode "+n.version+"\n"+n.notes) }
        #endif
    }
    private func update() {
        #if os(macOS)
        MacReleaseInstaller.controller.checkForUpdates(nil)
        #else
        if let url=URL(string:destination){openURL(url)}
        #endif
    }
    @MainActor private func check() async {
        guard !checking, let url=URL(string:"https://"+SharkodeService.activeHost+"/v1/updates/"+platform) else{return}
        checking=true
        defer { checking=false }
        var req=URLRequest(url:url); req.timeoutInterval=8; req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data,response)=try? await URLSession.shared.data(for:req),
              let status=(response as? HTTPURLResponse)?.statusCode,!Task.isCancelled else{return}
        if status==204 { required=nil; presented=false; return }
        let local=Bundle.main.infoDictionary ?? [:]
        guard status==200,let n=try? JSONDecoder().decode(ReleaseMessage.self,from:data),
              let raw=local["CFBundleVersion"] as? String,let localBuild=Int(raw) else{return}
        if localBuild < (n.minimumBuild ?? 0) {
            presented=false
            if required == nil { onRequired() }
            required=n
            return
        }
        required=nil
        #if os(iOS)
        guard let version=local["CFBundleShortVersionString"] as? String,n.version.compare(version,options:.numeric) == .orderedDescending else{return}
        #else
        guard n.build>localBuild else{ presented=false; return }
        #endif
        let key=platform+"-"+n.version+"-"+String(n.build)
        guard last != key else{return}
        last=key;message=n;presented=true
    }
}

/// Manual checks remain available even when an operator's update notice is disabled.
struct ReleaseSettings: View {
    #if os(iOS)
    var account: CloudAccount? = nil
    @State private var feedback = false
    #endif
    @Environment(\.locale) private var locale
    var body: some View {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "—"
        let build = info["CFBundleVersion"] as? String ?? "—"
        #if os(macOS)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(locale.interfaceText("当前版本"))
                Text("\(version) (\(build))").monospacedDigit().font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 6)
            Spacer()
            if MacReleaseInstaller.localPilot {
                Text("Sharkode Host Dev").foregroundStyle(.secondary)
            } else {
                Button(locale.interfaceText("检查更新")) {
                    MacReleaseInstaller.controller.checkForUpdates(nil)
                }
            }
        }
        #else
        LabeledContent(locale.interfaceText("当前版本"), value: "\(version) (\(build))")
        HStack {
            Link(destination: URL(string:"https://apps.apple.com/app/id0000000000")!) {Label(locale.interfaceText("检查更新"),systemImage:"arrow.up.circle")}
            Spacer()
            Button { feedback=true } label:{Label(locale.interfaceText("提交反馈"),systemImage:"square.and.pencil")}
        }.buttonStyle(.borderless).sheet(isPresented:$feedback){if let account {PhoneFeedback(account:account)}}
        
        #endif
    }
}
