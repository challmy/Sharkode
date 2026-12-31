#if canImport(SharkPeer)
import SwiftUI
import SharkPeer

struct TailnetHint: Codable, Equatable {
    let address: String
    let port: Int

    init?(_ ip: String, _ number: String) {
        let address = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = digits.isEmpty ? 0 : Int(digits), digits.isEmpty || port > 0,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              PeerValidTailnetTarget(address, port) else { return nil }
        self.address = address
        self.port = port
    }
    static func key(_ account: String, _ device: String) -> String {
        account + "/tailnet/" + device.lowercased()
    }
}

private struct NodeSnapshot: Decodable, Equatable {
    var state = "Off"
    var addresses: [String]?
    var login: String?
    var loginURL: URL? {
        guard state == "NeedsLogin", let login, let url = URL(string: login),
              url.scheme == "https", url.host == "login.tailscale.com",
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        return url
    }
}

// Serialize startup, status and logout away from SwiftUI and ICE callbacks.
private actor NodeWorker {
    private var owner: String?
    private func folder(_ id: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "Tailnet-" + SentHistory.digest(id), directoryHint: .isDirectory)
    }
    func start(_ id: String) -> Bool {
        if owner == id { return true }
        if owner != nil { _ = PeerStopTailnet(false, nil); owner = nil }
        var url = folder(id)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            guard PeerStartTailnet(url.path, nil) else { return false }
            owner = id
            return true
        } catch { return false }
    }
    func refresh() -> NodeSnapshot {
        (try? JSONDecoder().decode(NodeSnapshot.self, from: Data(PeerTailnetStatus().utf8))) ?? NodeSnapshot(state: "Error")
    }
    func stop(_ id: String, erase: Bool) -> Bool {
        var ok = true
        if owner == id {
            ok = PeerStopTailnet(erase, nil)
            owner = nil
        }
        if erase {
            let url = folder(id)
            if FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) } catch { return false }
            }
        }
        return ok
    }
}

@MainActor final class TailnetSession: ObservableObject {
    static let shared = TailnetSession()
    static let changed = Notification.Name("Sharkode.tailnetChanged")
    private let worker = NodeWorker()
    private var poll: Task<Void,Never>?
    private var order: Task<Void,Never>?
    private(set) var account: String?
    @Published private(set) var enabled = false
    @Published private var status = NodeSnapshot()
    @Published private(set) var busy = false
    @Published var warning = false
    var loginURL: URL? { status.loginURL }
    var addresses: [String] { status.addresses ?? [] }
    var canRetry: Bool {
        status.state == "Error" || status.state == "Stopped" || (status.state == "NeedsLogin" && loginURL == nil)
    }
    var stateTitle: String {
        switch status.state {
        case "Running" where !addresses.isEmpty: return "已连接"
        case "NeedsLogin": return "等待登录"
        case "NeedsMachineAuth": return "等待管理员批准"
        case "Error", "Stopped": return "连接失败"
        default: return "正在连接"
        }
    }
    private func key(_ id: String) -> String { "tailnet.enabled." + SentHistory.digest(id) }
    func hint(_ device: UUID) -> TailnetHint? {
        guard let account else { return nil }
        return SecureStore.read(TailnetHint.self,TailnetHint.key(account,device.uuidString))
    }
    func use(_ id: String?) {
        guard account != id else { return }
        let old = account
        account = id
        warning = false
        change(id.map { UserDefaults.standard.bool(forKey:key($0)) } ?? false, previous:old)
    }
    func setEnabled(_ on: Bool, erase: Bool = false) {
        guard let account else { return }
        UserDefaults.standard.set(on, forKey:key(account))
        change(on, previous:account, erase:erase)
    }
    func eraseAccount(_ id: String) {
        UserDefaults.standard.removeObject(forKey:key(id))
        if account == id { account = nil }
        change(false, previous:id, erase:true)
    }
    private func change(_ on: Bool, previous: String?, erase: Bool = false) {
        poll?.cancel()
        let refreshRoute = enabled || !addresses.isEmpty
        enabled = on
        status = NodeSnapshot()
        busy = on || previous != nil
        let prior = order, next = account
        order?.cancel()
        order = Task {
            await prior?.value
            if let previous {
                let ok = await worker.stop(previous, erase:erase)
                if erase && !ok { warning = true }
            }
            guard !Task.isCancelled else { return }
            if refreshRoute { Self.reconnect() }
            if on, let next {
                let started = await worker.start(next)
                guard !Task.isCancelled else { return }
                if started { monitor() } else { status = NodeSnapshot(state:"Error") }
            }
            busy = false
        }
    }
    private func monitor() {
        poll?.cancel()
        poll = Task {
            while !Task.isCancelled {
                let next = await worker.refresh()
                guard !Task.isCancelled else { return }
                let old = addresses
                if status != next { status = next }
                if old != addresses { Self.reconnect() }
                try? await Task.sleep(for: .seconds(addresses.isEmpty ? 1 : 15))
            }
        }
    }
    func resume() { if enabled && !busy { monitor() } }
    static func reconnect() {
        WindowPreviewOffer.discard()
        WindowVideoRoute.discard()
        NotificationCenter.default.post(name:changed,object:nil)
    }
}

struct TailnetSettings: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject private var node = TailnetSession.shared
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL
    @State private var confirm = false
    @State private var selection: String?
    private var selected: PairedComputer? {
        model.computers.first { $0.id == selection } ?? model.computers.first
    }
    var body: some View {
        Form {
            Section {
                Toggle(isOn:Binding(get:{node.enabled},set:{node.setEnabled($0)})) {
                    Label("内置 Tailscale",systemImage:"point.3.connected.trianglepath.dotted")
                }.disabled(node.busy || model.historyAccount == nil).accessibilityIdentifier("tailnet-toggle")
                if node.enabled {
                    LabeledContent("节点状态") {
                        HStack(spacing:6) {
                            if node.busy { ProgressView().controlSize(.small) }
                            if !node.addresses.isEmpty { Circle().fill(.green).frame(width:7,height:7) }
                            Text(locale.interfaceText(node.stateTitle))
                        }
                    }
                    if let url = node.loginURL {
                        Button { openURL(url) } label: { Label("登录 Tailscale",systemImage:"arrow.up.right.square") }
                            .foregroundStyle(Color.accentColor).accessibilityIdentifier("tailnet-login")
                    }
                    ForEach(node.addresses,id:\.self) { ip in
                        LabeledContent(ip.contains(":") ? "IPv6" : "IPv4") {
                            Text(verbatim:ip).font(.footnote.monospaced()).textSelection(.enabled).privacySensitive()
                        }
                    }
                    if node.canRetry {
                        Button("重试连接") { node.setEnabled(true) }.disabled(node.busy)
                    }
                    Button("退出 Tailscale",role:.destructive) { confirm=true }.disabled(node.busy)
                }
            } footer: {
                Text("仅供 Sharkode 使用，不占用系统 VPN。电脑也需加入同一 Tailscale 网络。关闭后保留登录。")
            }
            if let account = model.historyAccount, let computer = selected {
                Section {
                    if model.computers.count > 1 {
                        Picker("被控电脑",selection:Binding(get:{computer.id},set:{selection=$0})) {
                            ForEach(model.computers) { item in Text(verbatim:item.displayName).tag(item.id) }
                        }
                    } else { LabeledContent("被控电脑",value:computer.displayName) }
                }
                TailnetEditor(key:TailnetHint.key(account,computer.id))
                    .id(TailnetHint.key(account,computer.id))
            } else {
                Section { Text("绑定电脑后可指定 Tailscale 地址。").foregroundStyle(.secondary) }
            }
        }
        .contentMargins(.top,6,for:.scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .stationGlassList()
        .navigationTitle("Tailscale 高级设置")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("退出并移除本机节点？",isPresented:$confirm,titleVisibility:.visible) {
            Button("退出 Tailscale",role:.destructive) { node.setEnabled(false,erase:true) }
        }
        .alert("请检查 Tailscale 管理台中的节点状态。",isPresented:$node.warning) {Button("好"){}}
    }
}

private struct TailnetEditor: View {
    let key: String
    @State private var saved: TailnetHint?
    @State private var ip = ""
    @State private var port = ""
    @State private var failed = false
    @FocusState private var editing: Bool
    private var value: TailnetHint? { TailnetHint(ip,port) }
    private func load(_ hint: TailnetHint?) {
        saved = hint
        ip = hint?.address ?? ""
        port = hint.map { $0.port == 0 ? "" : String($0.port) } ?? ""
    }
    private func save(_ target: TailnetHint?) {
        do {
            if let target { try SecureStore.save(target,key) }
            else { try SecureStore.remove(key) }
            editing = false
            load(target)
            TailnetSession.reconnect()
        } catch { failed = true }
    }
    var body: some View {
        Section {
            LabeledContent("电脑 IP") {
                TextField("自动发现",text:$ip).multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled().focused($editing).keyboardType(.asciiCapable).accessibilityIdentifier("tailnet-ip")
            }
            LabeledContent("UDP 端口") {
                TextField("自动",text:$port).multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled().focused($editing).keyboardType(.numberPad).accessibilityIdentifier("tailnet-port")
            }
            if value == nil && (!ip.isEmpty || !port.isEmpty) {
                Text("请输入 Tailscale IPv4 或 IPv6，端口留空或填写 1–65535。").font(.footnote).foregroundStyle(.orange)
            }
            Button("保存并应用") { if let value { save(value) } }
                .disabled(value == nil || value == saved).accessibilityIdentifier("tailnet-apply")
            if saved != nil {
                Button("恢复自动发现",role:.destructive) { save(nil) }.accessibilityIdentifier("tailnet-reset")
            }
        } header: { Text("手动地址") } footer: {
            Text("仅对此电脑生效。端口留空时尝试协商的 UDP 端口。需先连接内置或系统 Tailscale，失败时仍可用其他线路。")
        }

        .onAppear { load(SecureStore.read(TailnetHint.self,key)) }
        .alert("无法保存设置",isPresented:$failed) {Button("好"){}}
    }
}
#endif
