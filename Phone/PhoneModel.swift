import SwiftUI
import UIKit
import CoreMedia
import OSLog
import Security

private enum Vault {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "PulseLink.Pairing",
        kSecAttrAccount as String: "pairedMac"
    ]
    static func read() -> Pairing? {
        var item: CFTypeRef?
        let lookup = query.merging([kSecReturnData as String: true]) { _, new in new }
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: data)
    }
    static func write(_ pairing: Pairing?) throws {
        guard let pairing else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkError("无法移除设备密钥。") }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(pairing), kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound { result = SecItemAdd(query.merging(attributes) { _, v in v } as CFDictionary, nil) }
        guard result == errSecSuccess else { throw LinkError("无法保存设备密钥。") }
    }
}

struct PairedComputer: Codable, Identifiable {
    var pair: Pairing
    var alias: String?
    var displayName: String { alias ?? name }
    var name: String
    var id: String { pair.device?.uuidString ?? "\(pair.host):\(pair.port)" }
    init(_ pair: Pairing, name: String? = nil) {
        self.pair = pair
        self.name = name ?? pair.device.map { "电脑 · " + $0.uuidString.suffix(4) } ?? pair.host
    }
}

@MainActor final class ConnectionProgress: ObservableObject {
    struct Sample: Decodable, Equatable {
        let phase: Int
        let ms: Int
        let manual: Bool?

        init(phase:Int, ms:Int, manual:Bool? = nil) {
            self.phase = phase
            self.ms = ms
            self.manual = manual
        }
    }
    enum Path: String {
        case lan, v6, v4, mesh, relay, peer, node = "private"
        static let visible: [Path] = [.lan,.v6,.v4,.mesh,.node,.relay]
        var title: String {
            switch self {
            case .lan: "局域网直连"
            case .node: "私有中转"
            case .mesh: "Tailscale 虚拟网络直连"
            case .v6: "IPv6 公网直连"
            case .v4: "IPv4 NAT 穿透直连"
            case .peer: "P2P 直连"
            case .relay: "服务器中转"
            }
        }
    }
    @Published private(set) var paths: [Path:Sample] = [:]
    @Published private(set) var ready = false
    var restoringPeer = false
    private var attempt = 0
    private var relay: UUID?
    @Published private var connected = false
    var waitingForFrame: Bool { connected || paths[.relay]?.phase == 4 }
    var displayedPaths: [Path] {
        Path.visible.filter { $0 != .mesh || paths[$0] != nil }
    }
    func idleLabel(_ path:Path, policy:String) -> String {
        if path == .relay { return policy == "off" || policy.hasSuffix("+official") ? "备用" : "未启用" }
        if path == .node && policy == "off" { return "未启用" }
        if ready || waitingForFrame { return "未使用" }
        if path == .node && policy.hasPrefix("auto") { return "备用" }
        if path != .node && policy == "only" { return "未使用" }
        return "待探测"
    }
    func statusNote(_ previous:String) -> String {
        waitingForFrame || ready ? "" : previous
    }
    func begin() -> Int {
        attempt += 1
        connected = false
        paths = paths.filter { $0.key == .relay }
        paths[.peer] = Sample(phase:2,ms:0)
        return attempt
    }
    func sample(_ raw:String, attempt id:Int, open:Bool = false) {
        guard id == attempt, !ready,
              let result = try? JSONDecoder().decode([String:Sample].self,from:Data(raw.utf8)) else {return}
        var next = paths.filter { $0.key == .relay }
        for (key,value) in result {
            if let route = Path(rawValue:key), route != .relay { next[route] = value }
        }
        if connected != open { connected = open }
        if result.isEmpty || (open && !result.values.contains(where: {$0.phase == 4})) {
            next[.peer] = Sample(phase:open ? 4:2,ms:0)
        }
        if paths != next {paths = next}
    }
    func failed(_ id:Int) {
        guard id == attempt, !ready else {return}
        attempt += 1
        connected = false
        for key in Array(paths.keys) where key != .relay && paths[key]?.phase != 3 {
            paths[key] = Sample(phase:1,ms:0)
        }
    }
    func cancelServer(_ session:UUID) {
        guard relay == session, !ready else {return}
        relay = nil
        paths[.relay] = nil
    }
    func server(_ session:UUID, phase:Int, ms:Int = 0) {
        guard !ready else {return}
        if phase == 2 {relay = session}
        guard relay == session else {return}
        paths[.relay] = Sample(phase:phase,ms:ms)
        if phase == 1 || phase == 5 {relay = nil}
    }
    func complete(direct:Bool, relayed:Bool) {
        guard !ready else {return}
        ready = true
        paths = paths.filter { key, sample in
            guard sample.phase != 2 else {return false}
            if key == .relay {return relayed || sample.phase == 1}
            return direct || sample.phase != 4
        }
        if direct && !paths.values.contains(where: {$0.phase == 4}) {paths[.peer] = Sample(phase:4,ms:0)}
        if relayed {paths[.relay] = Sample(phase:4,ms:paths[.relay]?.ms ?? 0)}
    }
}

@MainActor
final class PhoneModel: ObservableObject {
    @Published private(set) var progress = ConnectionProgress()
    @Published private(set) var account: CloudAccount?
    @Published private(set) var computers: [PairedComputer] = []
    @Published var chatFocus:String?
    func enterChat(_ focus:String="") {
        select(nil)
        suspend()
        privacySuspended = false
        chatFocus=focus
    }
    var pairing: Pairing? { computers.first?.pair }
    var currentName: String { computers.first?.displayName ?? "绑定电脑" }
    static func library(_ user: CloudAccount) -> String {
        let namespace = user.serviceHost == SharkodeService.activeHost && user.port == 443 ? SharkodeService.originalHost : user.host.lowercased()
        return "devices/\(namespace)/\(user.port)/\(user.username)"
    }
    init() {
        if let user = SecureStore.read(CloudAccount.self, CloudAccount.storage) {
            if UserDefaults.standard.bool(forKey:"erase.pending."+SentHistory.digest(Self.library(user))){do {try completeLocalErasure(user)}catch{self.error=error.localizedDescription}}
            else {signedIn(user)}
        }
    }
    struct AccessNotice: Codable {
        let state:String
        let reason:String?
        let until:Int64?
    }
    @Published private(set) var suspension:AccessNotice?
    private func accessKey(_ a:CloudAccount)->String { "access.v1."+SentHistory.digest(Self.library(a)) }
    func refreshAccess(_ a:CloudAccount) async throws {
        let data = try await a.post("commerce/access",timeout:6)
        let result = try JSONDecoder().decode(AccessNotice.self,from:data)
        try Task.checkCancellation()
        guard account?.token == a.token else {return}
        if result.state == "account_disabled" {
            if suspension == nil {preserveDraft(); resetDevice()}
            UserDefaults.standard.set(data,forKey:accessKey(a))
            suspension=result
        } else if result.state == "active", suspension != nil {
            UserDefaults.standard.removeObject(forKey:accessKey(a))
            suspension=nil
        }
    }
    func signedIn(_ user: CloudAccount) {
        if account?.username == user.username, account?.serviceHost == user.serviceHost, account?.port == user.port { account = user; return }
        if account != nil { preserveDraft(); resetDevice() }
        suspension=UserDefaults.standard.data(forKey:accessKey(user)).flatMap {try? JSONDecoder().decode(AccessNotice.self,from:$0)}
        account = user
        let key = Self.library(user)
        let stored = SecureStore.read([PairedComputer].self, key) ?? []
        computers = stored.filter { $0.pair.device != nil }
        if computers.count != stored.count { try? store(computers); error = "请扫描电脑上的新码，切换到账号连接。" }
        if computers.isEmpty, let legacy = Vault.read(), legacy.device != nil {
            do {
                let migrated = [PairedComputer(legacy)]
                try SecureStore.save(migrated, key)
                computers = migrated
                try Vault.write(nil)
            } catch { self.error = error.localizedDescription }
        }
        for computer in computers {
            migrateLastText(key + "/last-sent/" + computer.id,computer:computer,window:nil)
        }
    }
    func deleteCurrentAccount() async throws {
        guard let a=account,!sending else {throw LinkError("请稍后重试。")}
        let root=Self.library(a)
        if !UserDefaults.standard.bool(forKey:"erase.pending."+SentHistory.digest(root)) {
            _ = try await a.post("account/delete",data:JSONEncoder().encode(["confirm":a.username]))
            UserDefaults.standard.set(true,forKey:"erase.pending."+SentHistory.digest(root))
        }
        try completeLocalErasure(a)
    }
    private func completeLocalErasure(_ a:CloudAccount) throws {
        let root=Self.library(a)
        resetDevice()
        #if canImport(SharkPeer)
        TailnetSession.shared.eraseAccount(root)
        #endif
        try SecureStore.removeLibrary(root)
        try SecureStore.remove("island/"+root)
        try SentHistory.erase(root); try Vault.write(nil); try SecureStore.remove(CloudAccount.storage)
        UserDefaults.standard.removeObject(forKey:CloudVoiceConsent.key(a))
        UserDefaults.standard.removeObject(forKey:WristBridge.preference(root))
        UserDefaults.standard.removeObject(forKey:"erase.pending."+SentHistory.digest(root))
        computers=[]; account=nil
    }
    func signOut() {
        preserveDraft()
        do {
            try Vault.write(nil)
            try SecureStore.remove(CloudAccount.storage)
            resetDevice(); computers = []; account = nil
        } catch { self.error = error.localizedDescription }
    }
    private func store(_ items: [PairedComputer]) throws {
        guard let account else { throw LinkError("请先登录手机账号。") }
        try SecureStore.save(items, Self.library(account))
        computers = items
    }
    func switchTo(_ item: PairedComputer) throws {
        guard !sending else { throw LinkError("请等待本次输入送达。") }
        if item.id == computers.first?.id { return }
        preserveDraft()
        try store([item] + computers.filter { $0.id != item.id })
        resetDevice()
    }
    private func rememberName(_ name: String) {
        guard !name.isEmpty, var first = computers.first, first.name != name else { return }
        first.name = name
        try? store([first] + Array(computers.dropFirst()))
    }
    func rename(_ id: String, to name: String) throws {
        var items = computers
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let cleaned = name.trimmingCharacters(in:.whitespacesAndNewlines)
        items[index].alias = cleaned.isEmpty ? nil : String(cleaned.prefix(48))
        try store(items)
    }
    @Published var activityNote = ""
    var historyAccount: String? { account.map(Self.library) }
    private func migrateLastText(_ storage: String, computer: PairedComputer, window: WindowTarget?) {
        guard let account = historyAccount, let text = SecureStore.read(String.self,storage), !text.isEmpty else { return }
        do {
            let id = "legacy-" + SentHistory.digest(computer.id + "/" + text)
            try SentHistory.save(SentCommand(id:id,text:text,computer:computer.displayName,window:window?.historyLabel,date:nil),account:account)
            try SecureStore.remove(storage)
        } catch { self.error = "旧版记录仍保存在本机，暂未能迁移。" }
    }
    private func draftKey(_ window: WindowTarget) -> String? {
        guard let account, let device = computers.first else { return nil }
        return Self.library(account) + "/draft/" + device.id + "/" + window.id
    }
    func preserveDraft() {
        guard let target, let key = draftKey(target) else { return }
        do { try SecureStore.save(draft, key) } catch { self.error = error.localizedDescription }
    }
    @Published var snapshot: Snapshot? {
        didSet { if snapshot?.frame == nil { liveFrameID = nil } }
    }
    // Keep input fresh without invalidating the entire SwiftUI workspace on each video frame.
    private var liveFrameID: UUID?
    private func inputFrame(for displayed: Snapshot) -> UUID? {
        guard let frame = displayed.frame, displayed.instance == snapshot?.instance,
              displayed.videoSelection == snapshot?.videoSelection else { return nil }
        return frame.id == snapshot?.frame?.id ? (liveFrameID ?? frame.id) : frame.id
    }
    @Published var online = false
    @Published var delivery = 0
    @Published var sending = false
    @Published var draft = ""
    @Published var switchingPreview = false
    let videoFeed=CanvasVideoFeed()
    @Published var picture: UIImage?
    @Published var error = ""
    @Published var networkNote = ""
    @Published var relayRestriction:RelayRestriction?
    @Published var captureUnavailable=false
    @Published private(set) var target: WindowTarget?
    @Published private(set) var focus: UUID?
    static let desktop = WindowTarget(id: "desktop", app: "整块主屏幕", title: "")
    private var draftByWindow: [String: String] = [:]
    private static let lastTargetKey = "PulseLink.LastWindow"
    func restoreTarget() async {
        guard target == nil, let pairing, let saved = UserDefaults.standard.stringArray(forKey: Self.lastTargetKey),
              saved.count >= 2 else { return }
        let current = revision
        #if canImport(SharkPeer)
        if let device=pairing.device, let account=try? CloudTransport.account(pairing) {
            WindowPreviewOffer.prepare(device:device,server:account.serviceHost)
        }
        #endif
        if saved[1] == Self.desktop.id, let state = try? await CloudTransport.exchange(.status,pairing:pairing),
           !Task.isCancelled, current == revision, state.instance.uuidString == saved[0] {
            snapshot = state
            readPrivacy(state)
            select(Self.desktop)
            return
        }
        guard let state = try? await CloudTransport.exchange(.windows, pairing: pairing),
              !Task.isCancelled, current == revision, state.instance.uuidString == saved[0] else { return }
        snapshot = state
        readPrivacy(state)
        if let window = state.windows?.first(where: { $0.id == saved[1] && (saved.count < 4 || $0.app == saved[2]) }) { select(window) }
    }
    func select(_ target: WindowTarget?) {
        RelayIdle.shared.reset()
        progress = ConnectionProgress()
        #if canImport(SharkPeer)
        OpeningTrace.current?.finish()
        OpeningTrace.current = target == nil ? nil : pairing.flatMap {OpeningTrace($0,host:snapshot,kind:self.target==nil ? "open":"switch")}
        #endif
        relayRestriction=nil
        captureUnavailable=false
        if target == nil { leavePrivacy() }
        if let prior = self.target { draftByWindow[prior.id] = draft; preserveDraft() }
        draft = target.flatMap { item in draftByWindow[item.id] ?? draftKey(item).flatMap { SecureStore.read(String.self,$0) } } ?? ""
        unconfirmed = nil
        if let target, let key=draftKey(target), let computer=computers.first, let account=historyAccount {
            let previous = SecureStore.read(String.self,key + "/previous")
            migrateLastText(key + "/previous",computer:computer,window:target)
            let pending = SecureStore.read(DesktopAction.self,key + "/pending")
            let archived = pending.map { SentHistory.contains($0.id.uuidString,account:account) } ?? false
            if archived, let pending, case .type(let sent, _) = pending.gesture, sent == draft {
                draft = ""
            } else if let previous, previous == draft,
                      SentHistory.contains("legacy-" + SentHistory.digest(computer.id + "/" + previous),account:account) {
                draft = ""
            }
            if archived { try? SecureStore.remove(key + "/pending") }
            else { unconfirmed = pending }
            try? SecureStore.save(draft,key)
            draftByWindow[target.id] = draft
        }
        activityNote = ""
        if let target, let session = snapshot?.instance {
            UserDefaults.standard.set([session.uuidString, target.id, target.app, target.title], forKey: Self.lastTargetKey)
        } else { UserDefaults.standard.removeObject(forKey: Self.lastTargetKey) }
        readUntil = .distantPast
        revision += 1
        voiceProbe?.cancel();voiceProbe=nil;voiceHint=nil
        switchingPreview = self.target != nil && target != nil && picture != nil
        // picture is only the decoder seed for live AVC. Keep the actual
        // displayed frame while switching targets and detaching its layer.
        if switchingPreview, let visible = videoFeed.displayedImage() { picture = visible }
        online = false
        self.target = target
        if !switchingPreview { picture = nil }
        focus = nil
        snapshot?.frame = nil
        error = ""
        networkNote = ""
    }
    func choose(_ window:WindowTarget) async throws {
        if window.outsideCurrentSpace != nil {
            guard let device = pairing else { throw LinkError("请先选择电脑。") }
            let current = revision
            prepareWindowOffer(snapshot, pairing: device)
            let ready = try await CloudTransport.exchange(.revealWindow(window.id), pairing:device)
            guard revision == current, !Task.isCancelled else { throw CancellationError() }
            // Older Macs omit transport capabilities in the list. The reveal
            // response already has them; keep the current picture until select.
            if snapshot?.instance != ready.instance || (snapshot?.supportsPeer == nil && snapshot?.frame == nil) {
                snapshot = ready
            }
        }
        if target?.id == window.id, online, snapshot?.frame != nil {return}
        select(window)
    }
    private func prepareWindowOffer(_ host:Snapshot?,pairing:Pairing) {
        #if canImport(SharkPeer)
        if !WindowVideoRoute.canReuse(pairing), host?.mediaPush != false, host?.supportsPeer != false, host?.supportsVideo != false,
           let device=pairing.device, let account=try? CloudTransport.account(pairing) {
            WindowPreviewOffer.prepare(device:device,server:account.serviceHost)
        }
        #endif
    }
    @Published private(set) var privacyAllowed: Bool?
    @Published private(set) var privacyActive = false
    @Published private(set) var privacyExitKey = "Esc"
    @Published private(set) var changingPrivacy = false
    private var privacyWorker: Task<Void, Never>?
    private var privacyLease: (instance: UUID, device: UUID?, lease: UUID)?
    private var privacySuspended = false
    func togglePrivacy() async throws {
        guard !changingPrivacy, let pairing, let instance = snapshot?.instance else { return }
        let enable = !privacyActive
        guard !enable || (online && target != nil) else { throw LinkError("请先打开电脑画面。") }
        privacyRead = UUID()
        changingPrivacy = true
        defer { changingPrivacy = false }
        let lease = UUID()
        let account = try CloudTransport.account(pairing)
        let answer = try await CloudTransport.exchange(.privacyScreen(instance, lease, enable ? "on" : "off"), pairing: pairing, using: account, timeout: 4)
        guard answer.instance == instance, snapshot?.instance == instance, self.pairing?.device == pairing.device,
              !enable || (target != nil && online && !privacySuspended) else { return }
        privacyWorker?.cancel()
        privacyExitKey = PrivacyExitKey.normalized(answer.privacyExitKey)
        privacyLease = nil
        privacyActive = enable && answer.privacyActive == true
        privacyWorker = nil
        guard privacyActive, answer.privacyManualOff != true else { return }
        keepLegacyPrivacy(instance: instance, lease: lease, pairing: pairing, immediate: false)
    }

    private func keepLegacyPrivacy(instance: UUID, lease: UUID, pairing: Pairing, immediate: Bool) {
        privacyWorker?.cancel()
        privacyLease = (instance, pairing.device, lease)
        privacyWorker = Task { [weak self] in
            do {
                var delay = immediate ? 0 : 3000
                var retry = false
                let account = try CloudTransport.account(pairing)
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(delay))
                    // Switching targets clears online until the first fresh frame.
                    // Wait briefly without sending any renewals against stale video.
                    for _ in 0..<12 {
                        if self?.online == true, Date().timeIntervalSince(self?.lastFrameAt ?? .distantPast) < 6 { break }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard !Task.isCancelled, self?.privacySuspended == false,
                          self?.online == true, self?.target != nil, self?.snapshot?.instance == instance,
                          self?.pairing?.device == pairing.device,
                          Date().timeIntervalSince(self?.lastFrameAt ?? .distantPast) < 6 else { break }
                    do {
                        let reply = try await CloudTransport.exchange(.privacyScreen(instance, lease, "renew"), pairing: pairing, using: account, timeout: 2)
                        try Task.checkCancellation()
                        guard reply.instance == instance, reply.privacyActive == true else { break }
                        self?.privacyActive = true
                        retry = false
                        delay = 3000
                    } catch {
                        let transient = (error as? URLError).map { [.timedOut, .networkConnectionLost, .notConnectedToInternet].contains($0.code) } ?? false
                        guard !retry, transient || error is HostDidNotAnswer else { break }
                        retry = true
                        delay = 250
                    }
                }
            } catch {}
            guard !Task.isCancelled else { return }
            self?.privacyLease = nil
            self?.privacyWorker = nil
            self?.privacyActive = false
            self?.error = "隐私屏已退出或连接中断，请确认电脑屏幕状态。"
        }
    }

    func prepareResumedPreview() {
        guard target != nil, let pairing else { return }
        prepareWindowOffer(snapshot, pairing: pairing)
    }

    private var privacyRead = UUID()

    private func readPrivacy(_ state: Snapshot) {
        guard state.privacyAllowed != nil else { return }
        privacyRead = UUID()
        privacyExitKey = PrivacyExitKey.normalized(state.privacyExitKey)
        privacyAllowed = state.privacyAllowed
        privacyActive = state.privacyActive == true
    }

    func resumePrivacy() {
        let wasSuspended = privacySuspended
        privacySuspended = false
        guard wasSuspended, privacyActive, privacyLease == nil, let pairing,
              let instance = snapshot?.instance else { return }
        let read = UUID()
        privacyRead = read
        Task { [weak self] in
            guard let state = try? await CloudTransport.exchange(.status, pairing: pairing),
                  let self, self.privacyRead == read, !self.privacySuspended, !self.changingPrivacy,
                  self.pairing?.device == pairing.device, self.snapshot?.instance == instance,
                  state.instance == instance else { return }
            self.readPrivacy(state)
        }
    }

    private func leavePrivacy() {
        privacyRead = UUID()
        privacyLease = nil
        privacyWorker?.cancel()
        privacyWorker = nil
        privacyAllowed = nil
        privacyExitKey = "Esc"
        privacyActive = false
    }

    // Share one in-flight window lookup. Never cache authorization or window contents.
    private var voiceProbe:Task<Bool,Never>?
    private var voiceHint:(available:Bool,until:ContinuousClock.Instant)?
    var recentVoiceChoice:Bool? {
        guard let hint=voiceHint,ContinuousClock.now<hint.until else {return nil}
        return hint.available
    }
    func voiceChoiceAvailable() async -> Bool {
        if let recentVoiceChoice {return recentVoiceChoice}
        if let voiceProbe {return await voiceProbe.value}
        let current=revision
        let probe=Task { @MainActor in
            defer {if current==revision {voiceProbe=nil}}
            guard !Task.isCancelled,let list=try? await windows(),current==revision else {return false}
            return VoiceChoices.supportsSkydive(list)
        }
        voiceProbe=probe
        return await probe.value
    }

    func windows() async throws -> [WindowTarget] {
        guard let pairing else { throw LinkError("请先配对电脑。") }
        let current = revision
        prepareWindowOffer(snapshot,pairing:pairing)
        let state = try await CloudTransport.exchange(.windows, pairing: pairing)
        guard current == revision else { throw CancellationError() }
        prepareWindowOffer(state,pairing:pairing)
        rememberName(state.computer)
        if snapshot?.instance != state.instance || (snapshot?.supportsPeer == nil && snapshot?.frame == nil) {
            snapshot = state
        }
        if !changingPrivacy { readPrivacy(state) }
        guard let windows = state.windows else { throw LinkError("请更新电脑端以使用窗口模式。") }
        if target?.isDisplay==true {
            let available=VoiceChoices.supportsSkydive(windows)
            voiceHint=(available,.now.advanced(by:.seconds(available ? 15:3)))
        }
        return windows
    }
    private var revision = 0
    var attachmentRevision:Int { revision }
    private var unconfirmed: DesktopAction?
    private(set) var lastFrameAt = Date.distantPast

    func connectAccountDevice(_ id:UUID,name:String) async throws {
        guard let owner=account,!sending else {throw CancellationError()}
        let version=revision
        let pair=try await AccountJoin.connect(owner,device:id)
        try Task.checkCancellation()
        guard version==revision,account?.token==owner.token,!sending else {throw CancellationError()}
        let item=PairedComputer(pair,name:name.isEmpty ? nil:name)
        preserveDraft()
        try store([item]+computers.filter{$0.id != item.id})
        resetDevice()
    }
    func pair(_ link: String) async throws -> String {
        let version = revision
        var candidate = try Pairing(link: link)
        let state: Snapshot?
        if let claim = candidate.claim, let device = candidate.device {
            let user = try CloudTransport.account(candidate)
            _ = try await user.post("enroll/claim", data: JSONEncoder().encode(["device":device.uuidString.lowercased(),"secret":claim]))
            candidate.claim = nil
            state = nil
        } else {
            if let device=candidate.device {
                let user=try CloudTransport.account(candidate)
                let raw=try await user.post("commerce/binding-state",data:JSONEncoder().encode(["device":device.uuidString.lowercased()]))
                if try JSONDecoder().decode([String:String].self,from:raw)["state"] != "active" {
                    throw LinkError("这台电脑的旧绑定已移除。请在电脑上重新打开「绑定设备」，扫描新码。")
                }
            }
            state = try await CloudTransport.exchange(.status, pairing: candidate)
        }
        guard version == revision else { throw CancellationError() }
        let item = PairedComputer(candidate, name: state?.computer)
        preserveDraft()
        try store([item] + computers.filter { $0.id != item.id })
        resetDevice()
        snapshot = state; online = state != nil
        return item.id
    }
    func forget(_ id: String) async throws {
        guard !sending else { throw LinkError("请等待本次输入送达。") }
        if let account {
            _ = try await account.post("commerce/unlink",data:JSONEncoder().encode(["Device":id]))
        }
        try discardDevices([id])
    }

    func syncRevocations() async {
        guard let account, !sending else { return }
        let ids = computers.map(\.id)
        do {
            for offset in stride(from: 0, to: ids.count, by: 128) {
                let batch = Array(ids[offset..<min(offset + 128, ids.count)])
                let data = try await account.post("commerce/revoked", data: JSONEncoder().encode(batch))
                let revoked = try JSONDecoder().decode([String].self, from: data)
                guard !Task.isCancelled, self.account?.token == account.token, !sending else { return }
                try discardDevices(Set(batch).intersection(revoked))
            }
        } catch { /* Offline devices stay paired until the server confirms revocation. */ }
    }

    private func discardDevices(_ ids: Set<String>) throws {
        guard computers.contains(where: { ids.contains($0.id) }) else { return }
        let current = computers.first.map { ids.contains($0.id) } ?? false
        if current { preserveDraft() }
        try store(computers.filter { !ids.contains($0.id) })
        #if canImport(SharkPeer)
        if let account = historyAccount {
            for id in ids {
                try? SecureStore.remove(TailnetHint.key(account,id))
                try? SecureStore.remove(DirectAddressHint.key(account,id))
            }
        }
        #endif
        if current { resetDevice() }
    }
    func archiveClearedDraft() throws {
        guard !sending, !draft.isEmpty, let user = historyAccount, let target, let key = draftKey(target) else { return }
        try SentHistory.save(SentCommand(id:UUID().uuidString,text:draft,computer:currentName,window:target.historyLabel,
                                         date:Date(),cleared:true),account:user)
        try SecureStore.save("",key)
        try SecureStore.remove(key+"/pending")
        unconfirmed = nil
        draftByWindow[target.id] = ""
        draft = ""
    }
    private func resetDevice() {
        chatFocus=nil
        #if canImport(SharkPeer)
        WindowVideoRoute.discard()
        WindowPreviewOffer.discard()
        #endif
        self.target = nil
        select(nil)
        draftByWindow.removeAll()
        snapshot = nil; picture = nil; online = false; draft = ""
    }
    func suspend() {
        #if canImport(SharkPeer)
        OpeningTrace.current?.finish();OpeningTrace.current=nil
        #endif
        guard !privacySuspended else { return }
        privacySuspended = true
        let option = BackgroundConnection.selected
        privacyWorker?.cancel()
        privacyWorker = nil
        #if canImport(SharkPeer)
        if online, !switchingPreview, let pairing, let target {
            WindowVideoRoute.pause(pairing, target:target == Self.desktop ? "$main-display" : target.id,
                                   for:option)
        } else { WindowVideoRoute.discard() }
        WindowPreviewOffer.discard()
        #endif
        preserveDraft()
        online = false; focus = nil; snapshot?.frame = nil
    }
    private var videoRetryAfter = Date.distantPast
    private var readUntil = Date.distantPast

    private func videoFeedSizeMatches(_ frame: DesktopFrame, _ size: CGSize) -> Bool {
        guard let sets=frame.avcParameterSets, let format=try? WindowVideoSample.format(sets) else{return false}
        let dimensions=CMVideoFormatDescriptionGetDimensions(format)
        return size.width==CGFloat(dimensions.width) && size.height==CGFloat(dimensions.height)
    }
    func refresh(beforeReveal: @MainActor () -> Void) async {
        guard let pairing, let target else { return }
        #if canImport(SharkPeer)
        if OpeningTrace.current==nil {OpeningTrace.current=OpeningTrace(pairing,host:snapshot,kind:"resume")}
        if progress.ready {
            let next = ConnectionProgress()
            next.restoringPeer = WindowVideoRoute.resuming(pairing)
            progress = next
        }
        let trace=OpeningTrace.current
        trace?.progress = progress
        #endif
        let version = revision
        do {
            let decoder = WindowVideoDecoder()
            videoFeed.clear()
            var directDecoderInUse=false
            var videoSize=CGSize.zero
            var lastMetadata = -Double.infinity
            let mode = target.isDisplay ? "display" : "window"
            let performanceLog = Logger(subsystem:"org.example.community.mobile",category:"VideoPlayback")
            var intervalStart = ProcessInfo.processInfo.systemUptime
            var previousArrival = intervalStart, previousSample:Double?
            var maxArrivalGap = 0.0, maxCaptureGap = 0.0, receivedBatches = 0, submittedFrames = 0
            defer { if version==revision {videoFeed.clear()} }
            let connectionStarted = ProcessInfo.processInfo.systemUptime
            var firstPicture = true
            var shownThrough = 0.0
            var lastDecodedID: UUID?
            var playback = RemoteFrameClock()
            var presentationClock = VideoDeliveryClock()
            let incoming = CloudTransport.frames(pairing, window: target == Self.desktop ? nil : target.id,knownHost:snapshot) { [weak self] in
                guard let self else { return (false, false, false) }
                return (version == revision && Date() < readUntil, snapshot?.supportsMotionFrames == true,
                        version == revision && snapshot?.supportsVideo == true && Date() >= videoRetryAfter)
            }
            for try await state in incoming {
                guard version == revision, !Task.isCancelled else { return }
                guard let newest = state.frame else { throw LinkError("电脑没有返回可显示的画面。") }
                if let previous = snapshot?.instance, previous != state.instance { focus = nil; unconfirmed = nil; shownThrough = 0; lastDecodedID = nil; presentationClock = VideoDeliveryClock() }
                let arrival = ProcessInfo.processInfo.systemUptime
                maxArrivalGap = max(maxArrivalGap,arrival-previousArrival)
                previousArrival=arrival
                if let capture=newest.sampledAt {
                    if let previousSample {maxCaptureGap=max(maxCaptureGap,capture-previousSample)}
                    previousSample=capture
                }
                receivedBatches += 1
                rememberName(state.computer)
                // The network reader queues only its newest batch while playback runs.
                // Every displayed image retains its own input token and capture time.
                let prefix = state.motionFrames ?? []
                var frames: [DesktopFrame]
                if lastDecodedID == newest.id { continue }
                if prefix.isEmpty || lastDecodedID == prefix.last?.id {
                    frames = [newest]
                } else if let lastDecodedID, let index = prefix.lastIndex(where: { $0.id == lastDecodedID }) {
                    frames = Array(prefix[(index + 1)...]) + [newest]
                } else {
                    frames = prefix + [newest]
                }
                // Decode the required references, but catch up to the interaction
                // instead of replaying a network backlog after the finger moves.
                // A delayed video batch can arrive during pointer movement or passive
                // viewing as well as scrolling. Decode its references, but only
                // present the last ~two 60 Hz intervals so stale motion is not replayed.
                let liveVideo = newest.avcPayload != nil
                // A burst can include many valid references with nearly identical
                // arrival times. Only the newest should advance the visible input token.
                let behind = presentationClock.behind(capture: liveVideo ? newest.sampledAt : nil, arrival: arrival)
                let cutoff = (newest.sampledAt ?? 0) - (liveVideo ? (behind ? 0 : 1.0/30) : 0.12)
                let earliestVisible = liveVideo || Date() < readUntil ? (frames.firstIndex { ($0.sampledAt ?? .infinity) >= cutoff } ?? 0) : 0

                for (index, frame) in frames.enumerated() {
                    var image: UIImage?
                    var pixels:CVPixelBuffer?
                    let fresh = index >= earliestVisible && (frame.sampledAt ?? 0) > shownThrough
                    #if canImport(SharkPeer)
                    // Invisible reference frames never start a presentation check.
                    let previousBuffer=fresh && liveVideo && trace?.needsBuffer(newest.id)==true ? videoFeed.visibleBuffer():nil
                    #endif
                    var renderedDirectly=false
                    if frame.avcPayload != nil {
                        do {
                            if videoSize != .zero, frame.avcParameterSets == nil || videoFeedSizeMatches(frame, videoSize),
                               videoFeed.enqueueVideo(frame,visible:fresh) {
                                lastDecodedID=frame.id
                                directDecoderInUse=true
                                guard fresh else {continue}
                                renderedDirectly=true
                            } else {
                                // A fallback decoder that skipped this GOP cannot resume on a P-frame.
                                if directDecoderInUse && frame.avcParameterSets == nil { continue }
                                directDecoderInUse=false
                                if frame.avcParameterSets != nil { videoFeed.clear() }
                                let decoded = try await decoder.decodePixels(frame)
                                lastDecodedID = frame.id
                                guard fresh else {continue}
                                pixels=decoded
                                let size=CGSize(width:CVPixelBufferGetWidth(decoded),height:CVPixelBufferGetHeight(decoded))
                                if size != videoSize || picture==nil {image=UIImage(ciImage:CIImage(cvPixelBuffer:decoded));videoSize=size}
                            }
                        } catch {
                            #if canImport(SharkPeer)
                            trace?.mark("decodeError")
                            #endif
                            lastDecodedID = nil
                            videoRetryAfter = Date().addingTimeInterval(15)
                            break
                        }
                    } else {
                        videoFeed.clear();videoSize = .zero;directDecoderInUse=false
                        guard let raw = UIImage(data: frame.jpeg) else { throw LinkError("电脑没有返回可显示的画面。") }
                        image = await raw.byPreparingForDisplay() ?? raw
                    }
                    // Live AVC arrives paced by the sender. Sleeping here blocks decoding the next frame.
                    if !renderedDirectly, pixels == nil, let time = frame.sampledAt { try await Task.sleep(until: playback.deadline(for:time)) }
                    guard version == revision, !Task.isCancelled else { return }
                    if let time = frame.sampledAt { shownThrough = max(shownThrough, time) }
                    var shown = state
                    shown.frame = frame
                    shown.motionFrames = nil
                    // Capture the outgoing workspace in the last synchronous
                    // instant before publishing the incoming picture.
                    if picture == nil || switchingPreview { beforeReveal() }
                    if let pixels {videoFeed.show(pixels)}
                    #if canImport(SharkPeer)
                    if liveVideo || state.videoSelection == nil {trace?.submitted(newest.id,feed:videoFeed,previous:previousBuffer,avc:liveVideo,decoded:pixels != nil)}
                    #endif
                    let tick=ProcessInfo.processInfo.systemUptime
                    videoFeed.receivePointer(frame.pointer)
                    liveFrameID = frame.id
                    if image != nil || tick - lastMetadata >= 0.5 || snapshot?.instance != state.instance
                        || snapshot?.videoSelection != state.videoSelection || snapshot?.inputEnabled != state.inputEnabled
                        || snapshot?.frame?.target != frame.target {
                        snapshot=shown;lastMetadata=tick
                    }
                    if let image {picture=image}
                    if switchingPreview {switchingPreview=false}
                    if firstPicture {
                        if !progress.ready {progress.complete(direct:false,relayed:false)}
                        firstPicture = false
                        let elapsed = Int((tick - connectionStarted) * 1000)
                        let media = state.videoSelection != nil ? "peer-switch" : (liveVideo ? "avc" : "still")
                        performanceLog.info("mode=\(mode,privacy:.public) firstSubmitMs=\(elapsed) media=\(media,privacy:.public)")
                    }
                    lastFrameAt = Date()
                    if !online {online=true}
                    if !privacySuspended, privacyWorker == nil, let pending = privacyLease {
                        privacyLease = nil
                        if pending.device == pairing.device, pending.instance == state.instance {
                            keepLegacyPrivacy(instance: pending.instance, lease: pending.lease, pairing: pairing, immediate: true)
                        } else { leavePrivacy() }
                    }
                    if !networkNote.isEmpty {networkNote=""}
                    submittedFrames += 1
                }
                if arrival-intervalStart>=5 {
                    let arrivalMS=Int(maxArrivalGap*1000), sampleMS=Int(maxCaptureGap*1000)
                    let span=Int((arrival-intervalStart)*1000)
                    performanceLog.info("mode=\(mode,privacy:.public) intervalMs=\(span) batches=\(receivedBatches) submitted=\(submittedFrames) maxDeliveryGapMs=\(arrivalMS) maxSampleGapMs=\(sampleMS)")
                    if #available(iOS 17.4,*) {
                        Task { @MainActor [weak self] in
                            guard let self,let counts=await videoFeed.rendererCounts(),version==revision else {return}
                            performanceLog.info("mode=\(mode,privacy:.public) rendererTotal=\(counts.total) rendererDropped=\(counts.dropped)")
                        }
                    }
                    intervalStart=arrival;maxArrivalGap=0;maxCaptureGap=0;receivedBatches=0;submittedFrames=0
                }
            }
        } catch {
            guard version == revision, !Task.isCancelled else { return }
            #if canImport(SharkPeer)
            let socketInterruption = RoutedPreview.isTemporaryDisconnect(error)
            #else
            let socketInterruption = false
            #endif
            relayRestriction=error as? RelayRestriction
            #if canImport(SharkPeer)
            if error is RoutedPreview.CaptureFailure {
                captureUnavailable=true
                trace?.mark("captureError");trace?.finish()
            }
            if relayRestriction != nil {trace?.mark("denied");trace?.finish()}
            if (captureUnavailable || relayRestriction != nil), OpeningTrace.current === trace {OpeningTrace.current=nil}
            #endif
            let transient = socketInterruption || error is URLError || (error as? RemoteRejection)?.isPreviewTransient == true
            if !transient { picture = nil; switchingPreview = false }
            online = false
            snapshot?.frame = nil
            let ns=error as NSError
            networkNote = ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut ? "上次请求超时，正在重新连接。" : (ns.domain==NSPOSIXErrorDomain && ns.code==Int(ENOTCONN)) || (ns.domain==NSURLErrorDomain && ns.code==NSURLErrorNetworkConnectionLost) ? "与电脑的连接已中断，正在重连。请确认电脑端已允许连接。" : error.localizedDescription
        }
    }
    private var readingRequest: Task<Snapshot, Error>?

    func scroll(x: Double, y: Double, delta: Int, displayed: Snapshot?) async -> Bool {
        RelayIdle.shared.touch()
        guard online, !sending, readingRequest == nil, let pairing, let state = displayed, let frameID = inputFrame(for: state),
              Date().timeIntervalSince(lastFrameAt) < 5 else { return false }
        let version = revision
        readUntil = Date().addingTimeInterval(0.9)
        let precise = state.supportsFluidScroll == true
        let gesture: Gesture = precise ? .scrollPixels(x, y, delta) : .scroll(x, y, delta)
        let action = DesktopAction(id: UUID(), instance: state.instance, frame: frameID, gesture: gesture)
        let request = Task {
            #if canImport(SharkPeer)
            if try await DirectInput.send(action,device:pairing.device){return state}
            #endif
            if precise, try await PreviewViewer.input(action, device: pairing.device) { return state }
            return try await CloudTransport.exchange(.control(action), pairing: pairing)
        }
        readingRequest = request
        defer { readingRequest = nil }
        do {
            _ = try await request.value
            return version == revision && !sending && !Task.isCancelled
        } catch {
            if version == revision && !Task.isCancelled { self.error = error.localizedDescription }
            return false
        }
    }

    // The pad serializes its own inputs. Do not pause the picture or publish
    // global voice-send state for every mouse position.
    // Keep the original route for key-up even if the viewer changes computers.
    struct CommandSession {
        let id:UUID,instance:UUID,frame:UUID
        let pairing:Pairing
        @MainActor func send(_ phase:CommandPhase) async throws {
            let action=DesktopAction(id:UUID(),instance:instance,frame:frame,gesture:.command(phase,id))
            #if canImport(SharkPeer)
            if try await DirectInput.send(action,device:pairing.device){return}
            #endif
            _=try await CloudTransport.exchange(.control(action),pairing:pairing)
        }
    }
    func commandSession(_ id:UUID)->CommandSession? {
        guard online,let pairing,let state=snapshot,state.supportsCommandHold==true,state.inputEnabled,
              let frame=inputFrame(for:state),Date().timeIntervalSince(lastFrameAt)<5 else{return nil}
        return CommandSession(id:id,instance:state.instance,frame:frame,pairing:pairing)
    }

    func padMove(_ gesture: Gesture) async -> Bool {
        guard gesture.isPointerMotion || gesture.isContinuousDelta, !Task.isCancelled, online, !sending,
              let pairing, let state=snapshot, state.supportsPointerPad == true,
              let frameID=inputFrame(for: state), Date().timeIntervalSince(lastFrameAt)<5 else { return false }
        let version=revision
        let action=DesktopAction(id:UUID(),instance:state.instance,frame:frameID,gesture:gesture)
        if gesture.isProjectedMotion {videoFeed.sentPointer(action.id)}
        #if canImport(SharkPeer)
        OpeningTrace.current?.interacted()
        do { if try await DirectInput.send(action,device:pairing.device){return version==revision} } catch {return false}
        if case .pointerMove = gesture, await PeerPointer.move(action,device:pairing.device){return version==revision && !Task.isCancelled}
        #endif
        do {
            if try await !PreviewViewer.input(action,device:pairing.device) {
                try Task.checkCancellation()
                guard version==revision else {return false}
                _ = try await CloudTransport.exchange(.control(action),pairing:pairing)
            }
            return version==revision && !Task.isCancelled
        } catch {
            if version==revision && !Task.isCancelled {self.error=error.localizedDescription}
            return false
        }
    }

    func act(_ gesture: Gesture, displayed: Snapshot?) async {
        RelayIdle.shared.touch()
        guard !sending else {error="正在等待电脑确认上一项操作。";return}
        if case .type = gesture, readingRequest != nil {error="桌面仍在滚动，停下后再点发送。";return}
        guard online, let pairing, let state = displayed, let frameID = inputFrame(for: state),
              Date().timeIntervalSince(lastFrameAt) < 5 else { error = "正在等待新的屏幕画面。"; return }
        #if canImport(SharkPeer)
        OpeningTrace.current?.interacted()
        #endif
        var action = DesktopAction(id: UUID(), instance: state.instance, frame: frameID, gesture: gesture, focus: focus)
        if case .type(let text, let enter) = gesture {
            if let previous = unconfirmed, previous.instance == state.instance,
               case .type(let prior, let priorEnter) = previous.gesture, prior == text, priorEnter == enter { action = previous }
            unconfirmed = action
        }
        if gesture.isPrimaryClick { readUntil = Date().addingTimeInterval(0.9) }
        let version = revision
        let deviceID = computers.first?.id
        let deviceName = currentName
        let window = target
        let accountKey = historyAccount
        let key = window.flatMap(draftKey)
        sending = true
        let pendingNotice=Task { @MainActor in
            guard case .type = gesture else{return}
            do {try await Task.sleep(for:.milliseconds(1200))} catch {return}
            if version==revision {activityNote="文字已提交，正在等待电脑确认。"}
        }
        defer { pendingNotice.cancel();activityNote="";sending=false }
        if let readingRequest { _ = await readingRequest.result }
        guard version == revision, !Task.isCancelled else { return }
        do {
            if case .type = gesture {
                guard let key, accountKey != nil else { throw LinkError("请先选择电脑窗口。") }
                try SecureStore.save(draft,key)
                try SecureStore.save(action,key + "/pending")
            }
            var handled=false
            #if canImport(SharkPeer)
            handled=try await DirectInput.send(action,device:pairing.device)
            #endif
            if !handled, try await !PreviewViewer.input(action, device: pairing.device) {
                _ = try await CloudTransport.exchange(.control(action), pairing: pairing)
            }
            if case .type(let text, _) = gesture, let accountKey, let key {
                let record = SentCommand(id:action.id.uuidString,text:text,computer:deviceName,
                                         window:window?.historyLabel,date:Date())
                do { try SentHistory.save(record,account:accountKey) }
                catch { throw LinkError("电脑已响应，历史未能保存，原文仍在草稿中。") }
                if SecureStore.read(String.self,key) == text { try SecureStore.save("",key) }
                try SecureStore.remove(key + "/pending")
                if historyAccount == accountKey, computers.first?.id == deviceID,
                   let window, draftByWindow[window.id] == text { draftByWindow[window.id] = "" }
                guard version == revision else { return }
                if draft == text { draft = ""; if let window { draftByWindow[window.id] = "" } }
                unconfirmed = nil
                delivery += 1
            } else if version == revision, gesture.isPrimaryClick { focus = action.id }
            guard version == revision else { return }
            error = ""
        } catch {
            guard version == revision else { return }
            // An explicit rejection is distinct from a lost acknowledgement.
            if error is RemoteRejection, case .type = gesture {
                unconfirmed = nil
                if let key { try? SecureStore.remove(key + "/pending") }
            }
            if case .type = gesture, error is VoiceReceiptMissing {
                self.error="未收到电脑确认。草稿已保留，请先查看电脑上的输入框和对话。"
            } else { self.error = error.localizedDescription }
        }
    }
}

#if canImport(SharkPeer)
// A selection owns a trace, not an ICE session. Keep timestamps local and
// batch only relative timings, never a frame ID, title, address or SDP.
@MainActor final class OpeningTrace {
    var viaPrivateNode=false
    var progress: ConnectionProgress?
    static var current:OpeningTrace?
    private let account:CloudAccount, endpoint:String
    private let start=ProcessInfo.processInfo.systemUptime
    private var elapsed:Int {min(120000,Int((ProcessInfo.processInfo.systemUptime-start)*1000))}
    private var group:[String:Any], points=[[String:Any]](), seen=Set<String>()
    private var attempts=0, shown:Int?, ended=false, flushed=false
    private var directIDs=[UUID](), sourceIsDirect=false, sourceEpoch=0
    private var relayIDs=[UUID](), relaySession:UUID?, verifiedRelay:UUID?
    private var verifyingEpoch:Int?, interaction:Int?
    private var clock:Task<Void,Never>?
    init?(_ pairing:Pairing, host:Snapshot?, kind:String){
        guard let a=try? CloudTransport.account(pairing),let device=pairing.device else{return nil}
        account=a
        endpoint="routes/\(device.uuidString.lowercased())/\(UUID().uuidString.lowercased())/experience"
        let p=RoutedPreview.currentPath
        let net=p.usesInterfaceType(.wifi) ? "wifi" : p.usesInterfaceType(.cellular) ? "cell" : p.usesInterfaceType(.wiredEthernet) ? "wired":"other"
        group=["OS":UIDevice.current.userInterfaceIdiom == .pad ? "ipad":"ios",
               "Build":Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0,
               "Network":net,"Quality":RemoteQuality.selected.rawValue,"Kind":kind,"Warm":WindowVideoRoute.canReuse(pairing)]
        observe(host)
        mark("start")
        // Snapshot slow opens even when the app terminates before the
        // 30-second timeout. Fast opens already flush on first display.
        Task { [weak self] in
            try? await Task.sleep(for:.seconds(2))
            guard let self,!ended,!flushed else{return}
            flush()
        }
        timer(30)
    }
    func observe(_ host:Snapshot?){
        guard !flushed else{return}
        let os=host?.hostPlatform ?? "unknown"
        group["Host"]=["windows","macos"].contains(os) ? os:"unknown"
        group["Desktop"]=min(99999,max(0,host?.desktopBuild ?? 0))
    }
    private func timer(_ seconds:Int){
        clock?.cancel()
        clock=Task { [weak self] in
            do { try await Task.sleep(for:.seconds(seconds)) } catch {return}
            guard let self else{return}
            if shown == nil && !seen.contains("timeout") {mark("timeout"); flush();timer(60)}
            else {if shown != nil {mark("complete30")};finish()}
        }
    }
    func attempt(warm:Bool){
        guard !ended,attempts<32 else{return}
        if !flushed && attempts==0 {group["Warm"]=warm}
        if seen.contains("visible") {mark("reconnect")}
        attempts+=1
        mark("attempt")
    }
    private var reportedGaps=0
    func mark(_ event:String, age:Int=0){
        guard !ended,age>=0,points.count<48 else{return}
        if event=="freeze" {
            guard reportedGaps<8,points.count<44 else{return}
            reportedGaps+=1
        } else if event != "attempt" && !seen.insert(event).inserted {return}
        points.append(["Event":event,"Attempt":attempts,"Ms":max(0,elapsed-age)])
    }
    func direct(_ frame:DesktopFrame?){
        guard !ended,let frame else{return}
        if attempts==0 {attempt(warm:true)}
        mark("frame")
        if directIDs.count==8 {directIDs.removeFirst()}
        directIDs.append(frame.id)
    }
    // Only a frame from this exact WebSocket may confirm its traffic.
    // Polling, stale surfaces and a subsequent direct connection do not qualify.
    func relay(_ id:UUID, session:UUID){
        guard !ended,!seen.contains("relayVisible") else{return}
        if relaySession != session {
            relayIDs.removeAll(keepingCapacity:true)
            relaySession=session
            sourceEpoch+=1
        }
        if relayIDs.count==8 {relayIDs.removeFirst()}
        relayIDs.append(id)
    }
    func interacted(){
        // Do not charge idle time to the first gesture. Consecutive gestures
        // share a single wait until a new visible frame is submitted.
        if !ended,shown != nil,interaction==nil {interaction=elapsed}
    }
    private func settleInteraction(){
        guard let began=interaction else{return}
        interaction=nil
        if elapsed-began>500 {mark("freeze")}
    }
    func submitted(_ id:UUID,feed:CanvasVideoFeed,previous:CVPixelBuffer?,avc:Bool,decoded:Bool){
        guard !ended else{return}
        settleInteraction()
        let direct=directIDs.contains(id), event=direct ? (viaPrivateNode ? "privateVisible":"visible"):"relayVisible"
        if progress?.ready == false {progress?.complete(direct:direct, relayed:relayIDs.contains(id))}
        if sourceIsDirect != direct {sourceIsDirect=direct;sourceEpoch+=1}
        let epoch=sourceEpoch
        guard !seen.contains(event),verifyingEpoch != epoch else{return}
        if decoded && direct {mark("decode")}
        guard avc else{mark("renderUnknown");return}
        let preview = !direct && relayIDs.contains(id) ? relaySession : nil
        verifyingEpoch=epoch
        Task { [weak self,weak feed] in
            guard let self else{return}
            defer {if verifyingEpoch==epoch {verifyingEpoch=nil}}
            for _ in 0..<36 {
                try? await Task.sleep(for:.milliseconds(16))
                guard !ended,sourceEpoch==epoch,let feed else{return}
                if let rendered=feed.visibleBuffer(),rendered !== previous {
                    if direct {mark("decode")}
                    if let preview {verifiedRelay=preview}
                    mark(event)
                    if shown==nil {shown=elapsed;mark("outcome");timer(30)}
                    flush()
                    return
                }
            }
            mark("renderUnknown")
        }
    }
    func needsBuffer(_ id:UUID)->Bool {
        let direct=directIDs.contains(id)
        return !ended && (direct != sourceIsDirect || verifyingEpoch != sourceEpoch) &&
            !seen.contains(direct ? (viaPrivateNode ? "privateVisible":"visible"):"relayVisible")
    }
    func finish(){
        guard !ended else{return}
        settleInteraction()
        if shown==nil && !seen.contains("timeout") && !seen.contains("denied") && !seen.contains("decodeError") && !seen.contains("captureError") {mark("cancel")}
        if shown==nil {mark("outcome")}
        if ProcessInfo.processInfo.thermalState.rawValue>=2 {mark("thermal")}
        ended=true; clock?.cancel();flush()
    }
    private func flush(){
        guard !points.isEmpty else{return}
        var json=group;json["Points"]=points
        guard let data=try? JSONSerialization.data(withJSONObject:json) else{return}
        flushed=true
        Task { [account,endpoint,verifiedRelay] in
            _ = try? await account.post(endpoint,data:data,timeout:4,visiblePreview:verifiedRelay)
        }
    }
}
#endif
