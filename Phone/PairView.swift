import SwiftUI
import StoreKit
import CryptoKit
import PhotosUI
import ImageIO
import VisionKit
import AVFoundation

struct Scanner: UIViewControllerRepresentable {
    var relayCode = false
    let failed: (String) -> Void
    let found: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(found, relayCode) }
    class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        var scanned = false
        let relayCode: Bool
        init(_ found: @escaping (String) -> Void, _ relayCode: Bool) { self.found = found; self.relayCode = relayCode }
        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case let .barcode(code) in items {
                if !scanned, let value = code.payloadStringValue,
                   relayCode ? value.range(of:"^sharkode-relay:[a-f0-9]{24}$",options:.regularExpression) != nil : (try? Pairing(link: value)) != nil {
                    scanned = true
                    scanner.stopScanning()
                    found(value)
                }
            }
        }
    }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !context.coordinator.scanned, !scanner.isScanning else { return }
        do { try scanner.startScanning() }
        catch { Task { @MainActor in failed(error.localizedDescription) } }
    }
}

enum PairDestination: Hashable, Identifiable {
    case devices, scanner, link(String)
    var id: Self { self }
}

private struct CompanionHelp: View {
    @Environment(\.locale) private var locale
    var body: some View {
        HStack(spacing:12) {
            Image(systemName:"desktopcomputer").foregroundStyle(.secondary)
            VStack(alignment:.leading,spacing:3) {
                Text(locale.interfaceText("先在电脑安装 Sharkode")).font(.subheadline.weight(.medium))
                Link(ReviewLinks.websiteHost,destination:ReviewLinks.website).font(.footnote)
            }
            Spacer()
            ShareLink(item:ReviewLinks.website) { Image(systemName:"square.and.arrow.up").frame(width:44,height:44) }
        }.buttonStyle(.borderless).padding(.horizontal,12).padding(.vertical,5)
    }
}

struct PairView: View {
    @Environment(\.locale) private var locale
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) var dismiss
    private enum Page { case devices, scanner, link }
    @State private var page: Page
    @State private var text: String
    private let didBind: (String) -> Void
    init(model: PhoneModel, destination: PairDestination, didBind: @escaping (String) -> Void) {
        self.didBind = didBind
        self.model = model
        switch destination {
        case .devices: _page = State(initialValue:.devices); _text = State(initialValue:"")
        case .scanner: _page = State(initialValue:.scanner); _text = State(initialValue:"")
        case .link(let value): _page = State(initialValue:.link); _text = State(initialValue:value)
        }
    }
    @State private var bindError: String?
    @State private var cameraReady = false
    private var account: CloudAccount? { model.account }
    @State private var working = false
    @State private var editingComputer: PairedComputer?
    @State private var editPresented = false
    @State private var removing: PairedComputer?
    @State private var alias = ""
    @State private var availability: [String:String] = [:]
    @State private var note = ""
    var body: some View {
        NavigationStack {
            switch page {
            case .devices: devices
            case .scanner: scannerPage
            case .link: linkPage
            }
        }
        .tint(.primary)
        .presentationDetents(page == .devices ? [.medium,.fraction(0.93)] : [.large])
        .presentationDragIndicator(page == .devices ? .visible : .hidden)
        .interactiveDismissDisabled(working)
        .alert(locale.interfaceText("未能连接电脑"),isPresented:Binding(get:{bindError != nil},set:{if !$0 {bindError=nil}})) {
            Button(locale.interfaceText("好")){bindError=nil; if page == .scanner {dismiss()}}
        } message:{Text(locale.interfaceText(bindError ?? ""))}
    }
    private struct AccountComputer: Decodable, Identifiable {let id:String;let name:String}
    @State private var pending:[AccountComputer] = []
    @State private var connectingID:String?
    private func refreshDirectory() async {
        guard let owner=account else {pending=[];return}
        let local=model.computers
        let ids=Set(local.map{$0.id.lowercased()})
        var names=[String:String]()
        for item in local.prefix(128) where item.pair.device != nil && !item.name.hasPrefix("电脑 · ") {
            names[item.id.lowercased()]=String(item.name.unicodeScalars.filter{!CharacterSet.controlCharacters.contains($0)}.prefix(96).map(Character.init))
        }
        do {
            let data=try await owner.post("commerce/devices",data:JSONEncoder().encode(["names":names]))
            let list=try JSONDecoder().decode([String:[AccountComputer]].self,from:data)["devices"] ?? []
            guard !Task.isCancelled,owner.token==account?.token else{return}
            pending=list.filter{!ids.contains($0.id.lowercased()) && UUID(uuidString:$0.id) != nil}
        } catch {if !Task.isCancelled && owner.token==account?.token {note="账号设备暂未同步，可下拉重试。"}}
    }
    private var devices: some View {
            Form {
                if !model.computers.isEmpty {
                    Section {
                        ForEach(model.computers) { item in
                            HStack(spacing: 2) {
                                Button {
                                    do { try model.switchTo(item); dismiss() }
                                    catch { note = error.localizedDescription }
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(item.displayName)
                                            .font(.body).lineLimit(1).truncationMode(.tail)
                                        HStack(spacing: 6) {
                                            Circle().fill(availability[item.id] == "在线" ? Color.green : Color.secondary.opacity(0.5))
                                                .frame(width: 6, height: 6).accessibilityHidden(true)
                                            Text(locale.interfaceText(availability[item.id] ?? "正在检查")).font(.caption)
                                            if item.id == model.computers.first?.id {
                                                Text(locale.interfaceText("当前")).font(.caption2.weight(.medium))
                                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                                    .overlay { Capsule().strokeBorder(.secondary.opacity(0.35), lineWidth: 0.75) }
                                            }
                                        }.foregroundStyle(.secondary).fixedSize(horizontal: true, vertical: false)
                                    }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                                     .contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                HStack(spacing: 0) {
                                    Button {
                                        editingComputer = item
                                        alias = item.alias ?? ""
                                        editPresented = true
                                    } label: {
                                        Image(systemName: "square.and.pencil")
                                            .font(.system(size: 18, weight: .semibold))
                                            .foregroundStyle(Station.ink.opacity(0.84))
                                    }
                                    .accessibilityLabel(locale.interfaceText("编辑 %@ 的备注", item.displayName))
                                    .accessibilityIdentifier("edit-device-" + item.id)

                                    Button { removing = item } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(AccountActionColor.destructive)
                                    }
                                    .accessibilityLabel(locale.interfaceText("移除 %@", item.displayName))
                                    .accessibilityIdentifier("remove-device-" + item.id)
                                }
                                .buttonStyle(DeviceActionStyle())
                                .background {
                                    Capsule().strokeBorder(Station.ink.opacity(0.18), lineWidth: 0.75)
                                        .frame(height: 32)
                                }
                                .overlay {
                                    Rectangle().fill(Station.ink.opacity(0.16))
                                        .frame(width: 0.75, height: 14)
                                        .allowsHitTesting(false)
                                }
                            }.disabled(working || model.sending)
                        }
                    }
                }

                if !pending.isEmpty {
                    Section {
                        ForEach(pending) { item in
                            Button {
                                guard !working,let id=UUID(uuidString:item.id) else{return}
                                working=true
                                connectingID=item.id
                                Task {
                                    defer {working=false;connectingID=nil}
                                    do {try await model.connectAccountDevice(id,name:item.name);didBind(id.uuidString)}
                                    catch is CancellationError {}
                                    catch {bindError=error.localizedDescription}
                                }
                            } label:{
                                HStack {
                                    Label(item.name.isEmpty ? "电脑 · "+item.id.suffix(4).uppercased() : item.name,systemImage:"desktopcomputer")
                                    Spacer()
                                    if connectingID==item.id {ProgressView()}
                                }
                            }.disabled(working || model.sending)
                        }
                    } header:{Text("账号中的电脑")}
                }
                Section {
                    Button { cameraReady = false; note = ""; page = .scanner } label: { Label(locale.interfaceText("扫描二维码"), systemImage: "qrcode.viewfinder") }
                        .disabled(working)
                }
                CompanionHelp()
                if !note.isEmpty { Text(locale.interfaceText(note)) }
            }
            .task(id:model.computers.map(\.id)+[account?.token ?? ""]) {pending=[];await refreshDirectory()}
            .refreshable {note="";await refreshDirectory()}
            .confirmationDialog(locale.interfaceText("移除这台电脑？"),isPresented:Binding(get:{removing != nil},set:{if !$0 { removing=nil }}),titleVisibility:.visible,presenting:removing) { item in
                Button(locale.interfaceText("移除设备"),role:.destructive) {
                    Task {
                        working=true;defer{working=false}
                        do { try await model.forget(item.id); if model.computers.isEmpty { dismiss() } }
                        catch { note=error.localizedDescription }
                    }
                }
                Button(locale.interfaceText("取消"),role:.cancel) {}
            } message: { item in Text(locale.interfaceText("从当前账号移除「%@」。再次连接时需要重新扫码。", item.displayName)) }
            .task(id: model.computers.map(\.id)) {
                let devices = model.computers
                while !Task.isCancelled {
                    await withTaskGroup(of: (String, String).self) { group in
                        for device in devices {
                            group.addTask {
                                let ok = (try? await CloudTransport.exchange(.status, pairing: device.pair)) != nil
                                return (device.id, ok ? "在线" : "离线")
                            }
                        }
                        for await (id, status) in group where !Task.isCancelled { availability[id] = status }
                    }
                    try? await Task.sleep(for:.seconds(20))
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .accessibilityAction(.escape) { if !working { dismiss() } }
            .interactiveDismissDisabled(working)
            .alert(locale.interfaceText("设备备注"), isPresented: $editPresented, presenting: editingComputer) { computer in
                TextField(locale.interfaceText("例如：家里的 Mac"), text: $alias)
                Button(locale.interfaceText("保存")) {
                    do { try model.rename(computer.id, to: alias) }
                    catch { note = error.localizedDescription }
                }
                Button(locale.interfaceText("取消"), role: .cancel) {}
            } message: { computer in
                Text(computer.name)
            }
    }
    private var scannerPage: some View {
        Group {
            if working || bindError != nil {
                StationLoading(label:"正在验证…")
            } else if cameraReady {
                Scanner(failed: { reason in note = reason; page = .link }) { value in
                    connect(value)
                }.ignoresSafeArea(.container,edges:.bottom)
            } else {
                StationLoading(label:"正在打开相机")
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(Color.black.ignoresSafeArea(edges:.bottom))
        .foregroundStyle(cameraReady ? Color.primary : .white)
        .safeAreaInset(edge:.bottom) {
            if model.computers.isEmpty && !working && bindError == nil {
                CompanionHelp().foregroundStyle(.primary).background(.regularMaterial,in:RoundedRectangle(cornerRadius:16))
                    .padding(.horizontal,18).padding(.bottom,6)
            }
        }
        .navigationTitle(locale.interfaceText("扫描配对码")).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.cancellationAction) { Button(locale.interfaceText("关闭")) { dismiss() }.disabled(working) }
            ToolbarItem(placement:.primaryAction) { Button(locale.interfaceText("使用配对链接")) { page = .link }.disabled(working) }
        }
        .task {
            guard DataScannerViewController.isSupported else {
                note = "此设备无法使用扫码相机，可粘贴电脑上的配对链接。"; page = .link; return
            }
            let granted = await AVCaptureDevice.requestAccess(for:.video)
            guard !Task.isCancelled, page == .scanner else { return }
            guard granted, DataScannerViewController.isAvailable else {
                note = granted ? "相机暂不可用，可使用配对链接。" : "请在系统设置中允许相机，或使用配对链接。"
                page = .link; return
            }
            cameraReady = true
        }
    }
    private var linkPage: some View {
        Form {
            Section {
                SecureField(locale.interfaceText("粘贴电脑上复制的链接"), text:$text).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button(locale.interfaceText(working ? "正在验证…" : "连接电脑")) { connect(text) }.disabled(text.isEmpty || working)
            }
            CompanionHelp()
            if !note.isEmpty { Text(locale.interfaceText(note)) }
        }
        .navigationTitle(locale.interfaceText("使用配对链接")).navigationBarTitleDisplayMode(.inline)
        .toolbar { Button(locale.interfaceText("关闭")) { dismiss() }.disabled(working) }
    }
    func connect(_ link: String) {
        guard !working else { return }
        if let pair = try? Pairing(link: link), pair.device != nil,
           account?.serviceHost.lowercased() != pair.serviceHost.lowercased() || account?.port != pair.port {
            bindError = "此码来自其他服务器，请使用当前账号的电脑绑定码。"; return
        }
        working = true
        Task {
            defer { working = false }
            do { let deviceID = try await model.pair(link); didBind(deviceID) }
            catch { bindError = error.localizedDescription }
        }
    }
}


private enum AccountActionColor {
    static let destructive = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red:0.94,green:0.39,blue:0.36,alpha:1)
            : UIColor(red:0.80,green:0.20,blue:0.18,alpha:1)
    })
}

private struct DeviceActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .medium))
            .opacity(configuration.isPressed ? 0.55 : 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.45)
    }
}

private struct CoreSwitchStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    func makeBody(configuration:Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch)
            .tint(scheme == .dark ? Color(red:0.25,green:0.49,blue:0.86) : .black)
    }
}

private struct SettingsBanner: Decodable {
    let Version: Int
    let End: Int64
    let Position, Kind, Title, Detail, Action, Value, Image: String
    var expired: Bool { End > 0 && Date().timeIntervalSince1970 >= Double(End) }

    static let endpoint = URL(string: "https://gateway.example.invalid/v1/settings-banner")!
    #if SHARKODE_BANNER_PREVIEW
    private static var preview: URL {
        URL.cachesDirectory.appendingPathComponent("settings-banner-preview")
    }
    #endif
    static func load() async throws -> [SettingsBanner] {
        #if SHARKODE_BANNER_PREVIEW
        if let data = try? Data(contentsOf:preview.appendingPathComponent("ads.json")) {
            return try JSONDecoder().decode([Self].self,from:data)
        }
        #endif
        var request = URLRequest(url:endpoint,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:5)
        request.httpShouldHandleCookies = false
        let (data,response) = try await URLSession.shared.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 32768 else { return [] }
        return try JSONDecoder().decode([Self].self,from:data)
    }
    static func prepare(_ ad:Self) async throws -> (SettingsBanner, UIImage?)? {
        guard !ad.expired, ["top","bottom"].contains(ad.Position),
              ["none","copy","web"].contains(ad.Action) else { return nil }
        if ad.Kind == "text" { return (ad,nil) }
        guard ad.Kind == "image", ad.Image.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil else { return nil }
        #if SHARKODE_BANNER_PREVIEW
        if let raw = try? Data(contentsOf:preview.appendingPathComponent(ad.Image)),
           raw.count <= 524288, SHA256.hash(data:raw).map({String(format:"%02x",$0)}).joined() == ad.Image,
           let image = UIImage(data:raw) { return (ad,image) }
        #endif
        var asset = URLRequest(url:endpoint.appendingPathComponent(ad.Image),timeoutInterval:7)
        asset.httpShouldHandleCookies = false
        let (raw,result) = try await URLSession.shared.data(for:asset)
        guard (result as? HTTPURLResponse)?.statusCode == 200, raw.count <= 524288,
              SHA256.hash(data:raw).map({String(format:"%02x",$0)}).joined() == ad.Image,
              let image = UIImage(data:raw), !ad.expired else { return nil }
        return (ad,image)
    }
}

private struct SettingsBannerCard: View {
    let account: CloudAccount
    let ad: SettingsBanner
    let picture: UIImage?
    @Environment(\.openURL) private var openURL
    @State private var details = false
    @State private var report = false
    @State private var copied = false
    @State private var failed = false

    private func activate() {
        guard !ad.expired else { return }
        if ad.Action == "copy" {
            UIPasteboard.general.string = ad.Value
            copied = true
        } else if ad.Action == "web", let url = URL(string:ad.Value),
                  url.scheme?.lowercased() == "https", url.host != nil, url.user == nil {
            openURL(url) { ok in if !ok { failed = true } }
        }
    }
    @ViewBuilder private var creative: some View {
        if let picture {
            Image(uiImage:picture).resizable().scaledToFit().accessibilityLabel(Text(verbatim:ad.Title))
        } else {
            VStack(alignment:.leading,spacing:5) {
                Text(verbatim:ad.Title).font(.headline)
                if !ad.Detail.isEmpty { Text(verbatim:ad.Detail).font(.subheadline).foregroundStyle(.secondary) }
            }.multilineTextAlignment(.leading).frame(maxWidth:.infinity,alignment:.leading)
             .padding(.horizontal,16).padding(.top,15)
        }
    }
    var body: some View {
        VStack(spacing:0) {
            if ad.Action == "none" { creative }
            else { Button(action:activate) { creative.contentShape(Rectangle()) } }
            HStack(spacing:8) {
                Button { details=true } label: {
                    HStack(spacing:5) {
                        Text("广告").font(.caption2).fixedSize().padding(.horizontal,4).padding(.vertical,1)
                            .overlay(RoundedRectangle(cornerRadius:3).stroke(.secondary.opacity(0.36),lineWidth:0.75))
                        Text("为什么看到此广告？").font(.caption)
                    }.frame(maxWidth:.infinity,minHeight:32,alignment:.leading).contentShape(Rectangle())
                }
                if ad.Action != "none" {
                    Button(action:activate) {
                        HStack(spacing:4) {
                            Text(ad.Action == "copy" ? (copied ? "已复制":"复制") : "了解详情")
                                .font(.footnote.weight(.regular))
                            Image(systemName:ad.Action == "copy" ? (copied ? "checkmark":"doc.on.doc") : "arrow.up.right")
                                .font(.caption2).accessibilityHidden(true)
                        }.padding(.leading,6).frame(minHeight:32).contentShape(Rectangle())
                    }.layoutPriority(1)
                }
            }.foregroundStyle(.secondary).padding(.horizontal,14)
        }.buttonStyle(.plain)
        .alert("关于这条广告",isPresented:$details) {
            Button("举报广告") { report=true }
            Button("关闭",role:.cancel) {}
        } message: { Text("这是设置页统一展示的赞助内容，未根据你的个人资料、对话或操作记录定向投放。") }
        .alert("无法打开网页",isPresented:$failed) { Button("好") {} }
        .sheet(isPresented:$report) { PhoneFeedback(account:account,prefill:"设置页广告举报 \(ad.Position) #\(ad.Version) · \(ad.Title)\n") }
    }
}

private struct AccountRemoval: View {
    let account: CloudAccount
    @ObservedObject var model: PhoneModel
    let didRemove: () -> Void
    @Environment(\.locale) private var locale
    @State private var confirmation = false
    @State private var removing = false
    @State private var failure: String?
    @State private var status: MembershipStatus?
    @State private var checked = false
    @State private var storePro = false

    private var membership: String {
        if status?.Lifetime == true { return locale.interfaceText("永久 Pro") }
        if let until = status?.Until, until > Int64(Date().timeIntervalSince1970) {
            let date = Date(timeIntervalSince1970: Double(until))
            return locale.interfaceText("Pro 有效期至 %@", date.formatted(.dateTime.year().month().day().hour().minute().locale(locale)))
        }
        if storePro { return locale.interfaceText("App Store 中仍有有效的 Pro 购买。") }
        if !checked { return locale.interfaceText("正在核对会员权益…") }
        return status == nil ? locale.interfaceText("暂时无法核对权益，请先检查 Apple 订阅。") : ""
    }

    private var warning: String {
        locale.interfaceText("删除账号会移除会员权益，不会退款或取消 Apple 自动续订。")
    }

    var body: some View {
        List {
            Section {
                if !membership.isEmpty {
                    Label(membership, systemImage: "creditcard").font(.headline)
                }
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout.weight(.medium))
                Link(locale.interfaceText("管理 Apple 订阅"), destination: ReviewLinks.subscriptions)
                Link(locale.interfaceText("向 Apple 申请退款"), destination: URL(string:"https://reportaproblem.apple.com/")!)
            }
            Section {
                Text(locale.interfaceText("删除后将清除账号、设备绑定和本机草稿。此操作不可撤销。"))
                Text(locale.interfaceText("为核账和恢复购买，我们会保留与账号分离的订单和核验凭据。"))
                    .font(.footnote).foregroundStyle(.secondary)
                Link(locale.interfaceText("管理 Apple 登录授权"), destination: URL(string:"https://account.apple.com/")!)
            }
            Button(role: .destructive) { confirmation = true } label: {
                Label(locale.interfaceText("删除账号"), systemImage: "person.crop.circle.badge.minus")
            }.disabled(removing || model.sending)
        }
        .navigationTitle(locale.interfaceText("删除账号"))
        .task {
            do {
                let data = try await account.post(await StoreDelivery.statusPath(), timeout: 8)
                status = try JSONDecoder().decode(MembershipStatus.self, from: data)
            } catch { status = nil }
            checked = true
        }
        .task {
            for await result in StoreKit.Transaction.currentEntitlements {
                if case .verified(let tx) = result, ProCatalog.supported.contains(tx.productID) {
                    storePro = true
                    return
                }
            }
        }
        .alert(locale.interfaceText("永久删除当前账号？"), isPresented: $confirmation) {
            Button(locale.interfaceText("取消"), role: .cancel) {}
            Button(locale.interfaceText("删除账号"), role: .destructive) {
                Task {
                    guard model.account?.token == account.token, !removing else { return }
                    removing = true
                    defer { removing = false }
                    do { try await model.deleteCurrentAccount(); didRemove() }
                    catch { failure = error.localizedDescription }
                }
            }
        } message: {
            Text([membership, warning].filter { !$0.isEmpty }.joined(separator: "\n"))
        }
        .alert(locale.interfaceText("未能删除账号"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(locale.interfaceText("好")) {}
        } message: { Text(failure ?? "") }
    }
}

struct PhoneSettings: View {
    @State private var banners: [String:(SettingsBanner,UIImage?)] = [:]
    @ViewBuilder private func bannerSection(_ position:String) -> some View {
        if let (ad,picture)=banners[position], let account=model.account {
            Section {
                SettingsBannerCard(account:account,ad:ad,picture:picture).id(ad.Version)
                    .listRowInsets(EdgeInsets())
            }
        }
    }
    @State private var scrolled=false
    @Environment(\.locale) private var locale
    @ObservedObject var model: PhoneModel
    @Environment(\.dismiss) private var dismiss
    @State private var redeemHint = false
    @State private var redeemCode = false
    @State private var redeemError: String?
    @State private var preparing=false
    private enum Detail {case membership, friends, preferences, connection, notifications}
    @State private var detail:Detail = .membership
    @State private var showingDetail=false
    init(model: PhoneModel, startInMembership: Bool = false) {
        self.model = model
        _showingDetail = State(initialValue: startInMembership)
    }
    @State private var friendSnapshot:FriendPage.Snapshot?
    @State private var confirmLogout = false
    @State private var legacyLink = false
    @State private var signOutError: String?
    @State private var renew = false
    @AppStorage("fullscreen.direct") private var directTouch=false
    @AppStorage("preview.loupe") private var useLoupe=false
    @AppStorage("fullscreenLandscape") private var fullscreenLandscape = true
    @AppStorage("watchIsland") private var watchIsland = true
    @AppStorage("deliveryActivity") private var island = true
    @AppStorage("sendMotion") private var sendMotion = true
    @AppStorage("stationHaptics") private var haptics = true
    @State private var gainSheet=false
    @State private var pointerSheet=false
    @AppStorage("localPointerScale") private var pointerScale = 1.0
    @AppStorage("localPointerStyle") private var pointerStyle = PointerStyle.black
    @AppStorage(CoreAppearance.nightKey) private var night = CoreAppearance.nightDefault
    @AppStorage(CoreAppearance.dayKey) private var day = CoreAppearance.dayDefault
    @AppStorage(CoreAppearance.key) private var appearance = CoreAppearance.system
    @AppStorage("voiceEffect") private var voiceEffect=0
    @AppStorage("preferManualInput") private var preferManualInput=false
    @AppStorage(ConnectionPreference.key) private var connectionPreference = ConnectionPreference.auto
    @AppStorage(BackgroundConnection.key) private var backgroundConnection = BackgroundConnection.minute
    @AppStorage(RemoteQuality.key) private var videoQuality = RemoteQuality.auto
    @AppStorage("pointerGain") private var pointerGain = 0.55
    @AppStorage("sharkAnimationEnabled") private var sharkAnimationEnabled = true
    @AppStorage("voiceLight") private var voiceLight = true
    @AppStorage("screenWaveEnabled") private var screenWaveEnabled = false

    private enum ConnectionDetail { case tailnet, directAddress, privateRelay }
    @State private var connectionDetail: ConnectionDetail = .tailnet
    @State private var showingConnectionDetail = false

    var body: some View {
        #if canImport(SharkPeer)
        let selected = connectionDetail
        MembershipPages(showing:$showingConnectionDetail) {
            primaryPages
        } detail: {
            switch selected {
            case .tailnet: TailnetSettings(model:model)
            case .directAddress: DirectAddressSettings(model:model)
            case .privateRelay: PrivateRelaySettings(model:model)
            }
        }.tint(.primary)
        #else
        primaryPages
        #endif
    }

    private var primaryPages: some View {
        // Read the selection before the conditional detail builder runs.
        // The first push must not capture the initial membership selection.
        let selected = detail
        return MembershipPages(showing:$showingDetail) {
            settingsRoot
        } detail: {
            switch selected {
            case .membership:
                if let account=model.account { MembershipView(account:account) }
            case .friends:
                if let account=model.account { FriendPage(account:account,snapshot:$friendSnapshot) }
            case .preferences:
                settingsForm("用户偏好") {
                    Section("Core") {
                        Picker(selection:$appearance) {
                            ForEach(CoreAppearance.allCases,id:\.self) { option in
                                Text(locale.interfaceText(option.name)).tag(option)
                            }
                        } label: {
                            Label(locale.interfaceText("外观"),systemImage:"circle.lefthalf.filled")
                        }.pickerStyle(.menu).accessibilityIdentifier("core-appearance")
                        if appearance == .scheduled {
                            appearanceTime("深色开始时间",$night)
                            appearanceTime("浅色开始时间",$day)
                            if night == day {
                                Text(locale.interfaceText("两个时间相同时，全天使用深色。"))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section(locale.interfaceText("语言与输入")) {
                        InterfaceLanguagePicker()
                        Picker(selection:$preferManualInput) {
                            Text(locale.interfaceText("按住说话")).tag(false)
                            Text(locale.interfaceText("虚拟键盘与触摸板")).tag(true)
                        } label: {
                            Label(locale.interfaceText("默认输入方式"),systemImage:"keyboard")
                        }.pickerStyle(.menu).accessibilityIdentifier("preferred-input")
                        Picker(selection:$voiceEffect) {
                            Text(locale.interfaceText("冷白字符")).tag(0)
                            Text(locale.interfaceText("琥珀光点")).tag(1)
                            Text(locale.interfaceText("经典语音球")).tag(2)
                        } label: {
                            Label(locale.interfaceText("语音动效"),systemImage:"sparkles")
                        }.pickerStyle(.menu).accessibilityIdentifier("voice-effect")
                        Button {gainSheet=true} label:{
                            HStack{Label("触摸板灵敏度",systemImage:"cursorarrow.rays");Spacer();Text(pointerGain,format:.percent.precision(.fractionLength(0))).foregroundStyle(.secondary);Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary)}
                        }.sheet(isPresented:$gainSheet){PointerGainPreview(gain:$pointerGain).presentationDetents([.height(290)]).presentationDragIndicator(.visible)}
                        Button {pointerSheet=true} label:{
                            HStack {
                                Label("虚拟指针",systemImage:"cursorarrow")
                                Spacer()
                                Text(locale.interfaceText(pointerStyle.name)).foregroundStyle(.secondary)
                                Text(pointerScale,format:.percent.precision(.fractionLength(0))).foregroundStyle(.secondary)
                                Image(systemName:"chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                        }.accessibilityIdentifier("pointer-appearance")
                         .sheet(isPresented:$pointerSheet) {
                             PointerStylePreview(scale:$pointerScale,style:$pointerStyle)
                                .presentationDetents([.height(310),.large])
                                .presentationDragIndicator(.visible)
                         }
                    }
                    Section(locale.interfaceText("全屏")) {
                        Toggle(isOn:$directTouch) { Label(locale.interfaceText("全屏直接触控"),systemImage:"hand.tap") }.accessibilityIdentifier("fullscreen-direct")
                        Toggle(isOn:$useLoupe) { Label(locale.interfaceText("长按局部放大"),systemImage:"plus.magnifyingglass") }.accessibilityIdentifier("preview-loupe")
                        Toggle(isOn:$fullscreenLandscape) { Label(locale.interfaceText("全屏自动横屏"),systemImage:"rectangle.landscape.rotate") }.accessibilityIdentifier("fullscreen-landscape")
                    }
                    Section(locale.interfaceText("动效与反馈")) {
                        Toggle(isOn:$sharkAnimationEnabled) {Label(locale.interfaceText("鲨鱼动画"),systemImage:"fish")}
                        Toggle(isOn:$voiceLight) {Label(locale.interfaceText("录音光晕"),systemImage:"waveform")}
                        Toggle(isOn:$screenWaveEnabled) {Label(locale.interfaceText("全屏光波"),systemImage:"water.waves")}
                        Toggle(isOn:$sendMotion) {Label(locale.interfaceText("发送动效"),systemImage:"paperplane")}
                        Toggle(isOn:$haptics) {Label(locale.interfaceText("触感反馈"),systemImage:"hand.tap")}
                    }
                }
            case .connection:
                settingsForm("连接与画质") {
                    Section(locale.interfaceText("远程连接")) {
                        Picker(selection:$backgroundConnection) {
                            ForEach(BackgroundConnection.allCases,id:\.self) { option in
                                Text(locale.interfaceText(option.title)).tag(option)
                            }
                        } label: {
                            Label(locale.interfaceText("后台断开时间"),systemImage:"timer")
                        }.pickerStyle(.menu).accessibilityIdentifier("background-connection")
                        Picker(selection:$videoQuality) {
                            ForEach(RemoteQuality.allCases,id:\.self) { q in Text(locale.interfaceText(q.title)).tag(q) }
                        } label: {
                            Label("画质偏好",systemImage:"display")
                        }.pickerStyle(.menu).accessibilityIdentifier("video-quality")
                        if videoQuality == .original {
                            Text("优先保留原始分辨率，最长边 4096 像素。弱网时可能延迟或卡顿，流量消耗较高。需电脑端支持。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section(locale.interfaceText("连接线路")) {
                        Picker(selection: $connectionPreference) {
                            ForEach(ConnectionPreference.allCases, id: \.self) { option in
                                Text(locale.interfaceText(option.title)).tag(option)
                            }
                        } label: {
                            Label(locale.interfaceText("连接方式"), systemImage: "network")
                        }.pickerStyle(.menu).accessibilityIdentifier("connection-preference")
                        #if canImport(SharkPeer)
                        Button {
                            connectionDetail = .tailnet
                            showingConnectionDetail = true
                        } label: {
                            HStack {
                                Label("Tailscale 高级设置",systemImage:"slider.horizontal.3")
                                Spacer()
                                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }.settingsRow()
                        }
                        .buttonStyle(SettingsPress()).listRowInsets(EdgeInsets())
                        .accessibilityIdentifier("tailnet-settings")
                        Button {
                            connectionDetail = .directAddress
                            showingConnectionDetail = true
                        } label: {
                            HStack {
                                Label("高级直连设置",systemImage:"link")
                                Spacer()
                                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }.settingsRow()
                        }
                        .buttonStyle(SettingsPress()).listRowInsets(EdgeInsets())
                        .accessibilityIdentifier("direct-address-settings")
                        Button {
                            connectionDetail = .privateRelay
                            showingConnectionDetail = true
                        } label: {
                            HStack {
                                Label("私有中转",systemImage:"server.rack")
                                Spacer()
                                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }.settingsRow()
                        }.buttonStyle(SettingsPress()).listRowInsets(EdgeInsets())
                        #endif
                    }
                }
            case .notifications:
                settingsForm("通知与语音") {
                    if UIDevice.current.userInterfaceIdiom == .phone, let owner = model.historyAccount {
                        WristPreferences(owner: owner).id(owner)
                    }
                    Section(locale.interfaceText("灵动岛")) {
                        Toggle(isOn:$watchIsland) {Label(locale.interfaceText("灵动岛显示关注窗口"),systemImage:"bell.badge")}
                        Toggle(isOn:$island) {Label(locale.interfaceText("灵动岛回执"),systemImage:"capsule")}
                    }
                    Section(locale.interfaceText("语音与通知")) {
                        if let a=model.account {CloudVoiceConsent(account:a); SystemNoticePreference(account:a)}
                    }
                    if let account=model.historyAccount {
                        WatchedWindowsSection(directory:WatchIsland.directory,account:account,computers:model.computers)
                            .id(account)
                    }
                }
            }
        }.tint(.primary).toggleStyle(CoreSwitchStyle())
    }
    // Store wall-clock minutes, independent of today's date or daylight saving gaps.
    private func appearanceTime(_ label:String, _ value:Binding<Int>) -> some View {
        let time = Binding<Date>(get:{
            Date(timeIntervalSinceReferenceDate:TimeInterval(value.wrappedValue * 60))
        },set:{ value.wrappedValue = Int($0.timeIntervalSinceReferenceDate / 60) % 1440 })
        return DatePicker(locale.interfaceText(label),selection:time,displayedComponents:.hourAndMinute)
            .environment(\.timeZone,TimeZone(secondsFromGMT:0)!)
    }
    private func settingsForm<Content:View>(_ title:String, @ViewBuilder content:()->Content)->some View {
        Form { content() }
            .contentMargins(.top,6,for:.scrollContent)
            .stationGlassList()
            .navigationTitle(locale.interfaceText(title))
            .navigationBarTitleDisplayMode(.inline)
    }
    private func settingsButton(_ page:Detail, _ title:String, _ icon:String)->some View {
        Button { detail=page; showingDetail=true } label: {
            HStack {
                Label(locale.interfaceText(title),systemImage:icon)
                Spacer()
                Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }.settingsRow()
        }
    }
    private var settingsRoot:some View {
        NavigationStack {
            Form {
                if model.account != nil {
                    Section {
                        Button { detail = .membership; showingDetail=true } label: {
                            HStack { Label(locale.interfaceText("Pro 会员"),systemImage:"creditcard");Spacer();Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }.settingsRow()
                        }
                        Button {
                            guard !preparing else{return};preparing=true;redeemError=nil
                            Task { @MainActor in
                                do {
                                    guard let account = model.account else { preparing=false; return }
                                    let data = try await account.post(await StoreDelivery.statusPath(),timeout:8)
                                    let status = try JSONDecoder().decode(MembershipStatus.self,from:data)
                                    guard account.token == model.account?.token else { preparing=false; return }
                                    guard status.StoreReady else {
                                        preparing=false
                                        redeemError=locale.interfaceText("礼品码兑换暂未开放，请稍后再来。")
                                        return
                                    }
                                    var active = false
                                    for await item in StoreKit.Transaction.currentEntitlements {
                                        if case .verified(let tx) = item, ProCatalog.ids.contains(tx.productID) { active=true; break }
                                    }
                                    guard account.token == model.account?.token else { preparing=false; return }
                                    if active { preparing=false; redeemHint=true } else { redeemCode=true }
                                } catch {
                                    preparing=false
                                    if !Self.cancelled(error) { redeemError=locale.interfaceText(error.localizedDescription) }
                                }
                            }
                        } label: {
                            HStack {Label(locale.interfaceText("兑换礼品码"),systemImage:"ticket");Spacer();if preparing {ProgressView().controlSize(.small)} }.settingsRow()
                        }
                        if friendSnapshot?.Rules.Enabled == true {
                            Button { detail = .friends; showingDetail=true } label: {
                                HStack { Label("邀请好友",systemImage:"person.2");Spacer();Image(systemName:"chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }.settingsRow()
                            }
                        }
                    }.buttonStyle(SettingsPress()).listRowInsets(EdgeInsets()).alignmentGuide(.listRowSeparatorLeading){_ in 0}
                }
                bannerSection("top")
                Section {
                    settingsButton(.preferences, "用户偏好", "slider.horizontal.3")
                    settingsButton(.connection, "连接与画质", "network")
                    settingsButton(.notifications, "通知与语音", "bell")
                }.buttonStyle(SettingsPress()).listRowInsets(EdgeInsets()).alignmentGuide(.listRowSeparatorLeading){_ in 0}
                bannerSection("bottom")
                Section {
                    LegalLinks()
                }
                Section { ReleaseSettings(account:model.account) }
                Section {
                    if let account = model.account {
                        if account.loginMethod == nil && account.username.range(of:"^apple-[0-9a-f]{30}$",options:.regularExpression) == nil {
                            Button {legacyLink=true} label:{
                                HStack { accountRow(account); Image(systemName:"chevron.right").font(.caption).foregroundStyle(.tertiary) }
                            }.accessibilityHint(locale.interfaceText("关联 Apple 账户"))
                        } else {accountRow(account)}
                    }
                    if model.account != nil && (model.networkNote.contains("登录") || model.error.contains("登录")) {
                        Button {renew=true} label:{Label(locale.interfaceText("重新验证账号"),systemImage:"person.badge.key")}
                    }
                    if model.account != nil {
                        NavigationLink {
                            if let account = model.account {
                                AccountRemoval(account: account, model: model, didRemove: { dismiss() })
                                    .id(account.token)
                            }
                        } label:{Label(locale.interfaceText("删除账号"),systemImage:"person.crop.circle.badge.minus")}
                        Button { confirmLogout=true } label: {
                            Label(locale.interfaceText("退出登录"),systemImage:"rectangle.portrait.and.arrow.right")
                                .foregroundStyle(AccountActionColor.destructive)
                        }
                        .disabled(model.sending)
                        .accessibilityIdentifier("sign-out-current")
                        .alert(locale.interfaceText("退出当前账号？"),isPresented:$confirmLogout) {
                            Button(locale.interfaceText("取消"),role:.cancel){}
                            Button(locale.interfaceText("退出登录"),role:.destructive){
                                guard !model.sending else{return}
                                model.signOut()
                                if model.account == nil {dismiss()} else {signOutError=model.error}
                            }
                        } message:{Text(locale.interfaceText("已绑定的设备会保留。使用同一账号登录即可继续。"))}
                    }
                } footer: {
                    Link(destination: URL(string: "https://beian.miit.gov.cn/")!) {
                        Text(verbatim: "Community")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            }
            .task(id:model.account?.token) {
                banners.removeAll()
                guard model.account != nil, let ads=try? await SettingsBanner.load(), !Task.isCancelled else {return}
                await withTaskGroup(of: Void.self) { group in
                    for ad in ads.prefix(2) {
                        group.addTask { @MainActor in
                            guard let result=try? await SettingsBanner.prepare(ad), !Task.isCancelled else {return}
                            banners[ad.Position]=result
                            if ad.End>0 {
                                try? await Task.sleep(for:.seconds(max(0,Double(ad.End)-Date().timeIntervalSince1970)))
                                if !Task.isCancelled {banners[ad.Position]=nil}
                            }
                        }
                    }
                }
            }
            .task(id:model.account?.token) {
                friendSnapshot=nil
                if let account=model.account, let data=try? await FriendPage.fetch(account), !Task.isCancelled { friendSnapshot=data }
            }
            .alert(locale.interfaceText("未能退出账号"),isPresented:Binding(get:{signOutError != nil},set:{if !$0{signOutError=nil}})) {
                Button(locale.interfaceText("好")){signOutError=nil}
            } message:{Text(locale.interfaceText(signOutError ?? ""))}
                    .alert(locale.interfaceText("兑换礼品码"),isPresented:$redeemHint) {
                        Button(locale.interfaceText("继续")) { redeemCode=true }
                        Button(locale.interfaceText("取消"),role:.cancel) {}
                    } message:{Text(locale.interfaceText("当前 Apple 账户已有订阅。若 Apple 拒绝切换套餐，请使用与当前套餐对应的礼品码，无需取消订阅。"))}
                    .offerCodeRedemption(isPresented:$redeemCode) { result in
                        preparing=false
                        if case .failure(let error)=result,!Self.cancelled(error) {redeemError=error.localizedDescription.contains("DowngradeToOfferNotAllowed") ? locale.interfaceText("当前 Apple 账户已有订阅。若 Apple 拒绝切换套餐，请使用与当前套餐对应的礼品码，无需取消订阅。") : error.localizedDescription}
                    }
                    .onChange(of:redeemCode) { _,shown in if !shown {preparing=false} }
            .alert(locale.interfaceText("兑换礼品码"),isPresented:Binding(get:{redeemError != nil},set:{if !$0 {redeemError=nil}})) {Button(locale.interfaceText("好")){redeemError=nil}} message:{Text(redeemError ?? "")}
            .toolbar(.hidden,for:.navigationBar)
            .padding(.top,16)
            .modifier(SettingsScrollTitle(title:locale.interfaceText("设置"),scrolled:$scrolled))
            .sheet(isPresented:$legacyLink) {
                if let account=model.account {
                    VStack(spacing:12){
                        Text(locale.interfaceText("关联 Apple 账户")).font(.headline)
                        AppleAccountButton(current:account) {user in model.signedIn(user);legacyLink=false}
                    }.padding(24).presentationDetents([.height(140)]).presentationDragIndicator(.visible)
                }
            }
            .sheet(isPresented:$renew) {
                RenewLogin { user in model.signedIn(user); renew = false }
            }
        }.tint(.primary)
    }
    private func accountRow(_ account:CloudAccount)->some View {
        LabeledContent {
            Text(verbatim:account.username).lineLimit(1).truncationMode(.middle)
        } label:{Label(locale.interfaceText("当前账号"),systemImage:"person.crop.circle")}
    }
    static func cancelled(_ e:Error, depth:Int=0)->Bool {
        if e is CancellationError{return true}
        if let e=e as? StoreKitError,case .userCancelled=e{return true}
        let n=e as NSError
        if (n.domain==NSURLErrorDomain && n.code==NSURLErrorCancelled) || (n.domain==SKErrorDomain && n.code==SKError.paymentCancelled.rawValue) || (n.domain==NSCocoaErrorDomain && n.code==NSUserCancelledError){return true}
        if depth<4,let u=n.userInfo[NSUnderlyingErrorKey] as? Error {return cancelled(u,depth:depth+1)}
        return false
    }

}

private extension View {
    func settingsRow()->some View {padding(.horizontal,16).frame(maxWidth:.infinity,minHeight:48,alignment:.leading).contentShape(Rectangle())}
}
private struct SettingsScrollTitle:ViewModifier {
    let title:String
    @Binding var scrolled:Bool
    @ViewBuilder func body(content:Content)->some View {
        if #available(iOS 18.0,*) {
            content.onScrollGeometryChange(for:Bool.self){ $0.contentOffset.y + $0.contentInsets.top > 24 } action: { _,value in
                scrolled=value
            }.overlay(alignment:.top){
                if scrolled {
                    Text(title).font(.headline).frame(maxWidth:.infinity).frame(height:44)
                        .background(.regularMaterial).allowsHitTesting(false).transition(.opacity)
                }
            }.animation(.easeOut(duration:0.16),value:scrolled)
        } else {content}
    }
}

private struct SettingsPress:ButtonStyle {
    func makeBody(configuration:Configuration)->some View {configuration.label.background(configuration.isPressed ? Color.primary.opacity(0.09):Color.clear)}
}

private struct PointerGainPreview:View {
    @Binding var gain:Double
    @State private var pos=CGPoint(x:0.5,y:0.5)
    @State private var start:CGPoint?
    var body:some View{
        VStack(alignment:.leading,spacing:14){
            HStack{Text("触摸板灵敏度").font(.headline);Spacer();Text(gain,format:.percent.precision(.fractionLength(0))).monospacedDigit()}
            Text("在这里滑动试试").font(.subheadline).foregroundStyle(.secondary)
            GeometryReader{g in RoundedRectangle(cornerRadius:16).fill(.primary.opacity(0.06))
                .overlay(alignment:.topLeading){Image(systemName:"cursorarrow").position(x:pos.x*g.size.width,y:pos.y*g.size.height)}
                .contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onChanged{v in
                    if start==nil{start=pos};guard let start else{return}
                    pos=CGPoint(x:min(1,max(0,start.x+v.translation.width*gain/max(1,g.size.width))),y:min(1,max(0,start.y+v.translation.height*gain/max(160,g.size.height))))
                }.onEnded{_ in start=nil})}
            Slider(value:$gain,in:0.25...1.25,step:0.05).accessibilityLabel("触摸板灵敏度")
        }.padding(24)
    }
}

private struct PointerStylePreview: View {
    @Binding var scale:Double
    @Binding var style:PointerStyle
    @Environment(\.locale) private var locale
    var body:some View {
        VStack(spacing:16) {
            HStack {
                Text("虚拟指针").font(.headline)
                Spacer()
                Button("恢复默认") {scale=1;style = .black}.font(.subheadline)
            }
            ZStack {
                RoundedRectangle(cornerRadius:16).fill(.primary.opacity(0.06))
                Image(uiImage:style.icon("arrow",scale:scale)).accessibilityHidden(true)
            }
            HStack {
                Text("大小")
                Slider(value:$scale,in:0.65...2,step:0.05).accessibilityLabel("指针大小")
                Text(scale,format:.percent.precision(.fractionLength(0))).monospacedDigit()
            }
            Picker("指针样式",selection:$style) {
                ForEach(PointerStyle.allCases,id:\.self) { item in Text(locale.interfaceText(item.name)).tag(item) }
            }.pickerStyle(.segmented)
        }.padding(24)
    }
}

struct PhoneFeedback: View {
    init(account:CloudAccount,prefill:String="") {
        self.account=account
        _message=State(initialValue:prefill)
    }
    let account:CloudAccount
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var message=""
    @State private var contact=""
    @State private var note=""
    @State private var selections=[PhotosPickerItem]()
    @State private var images=[Data]()
    @State private var sending=false
    @State private var loading=false
    @State private var photoError=false
    struct Ticket:Decodable {let ID,Message,Reply:String;let Closed:Bool;let At:Double}
    @State private var history=[Ticket]()
    var body:some View { NavigationStack { Form {
        Section(locale.interfaceText("反馈内容")){TextEditor(text:$message).frame(minHeight:90);Text("\(message.count)/2000").font(.caption).foregroundStyle(.secondary)}
        Section {
            PhotosPicker(selection:$selections,maxSelectionCount:3,matching:.images,preferredItemEncoding:.current){Label(locale.interfaceText("添加图片"),systemImage:"photo.on.rectangle")}
            if !images.isEmpty {HStack{ForEach(images.indices,id:\.self){i in if let img=UIImage(data:images[i]){Image(uiImage:img).resizable().scaledToFill().frame(width:55,height:55).clipped().cornerRadius(8)}}}}
            Text(locale.interfaceText("最多 3 张，每张不超过 10 MB")).font(.footnote)
        }
        Section {TextField(locale.interfaceText("邮箱或手机号（选填）"),text:$contact).textInputAutocapitalization(.never).autocorrectionDisabled()}
        Section {Button(locale.interfaceText("提交反馈")){Task{await send()}}.disabled(loading || photoError || sending || message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || message.count>2000);if !note.isEmpty{Text(note).font(.footnote)}}
        Section(locale.interfaceText("我的反馈")){ForEach(history,id:\.ID){t in VStack(alignment:.leading,spacing:5){Text(Date(timeIntervalSince1970:t.At),style:.date).font(.caption).foregroundStyle(.secondary);Text(t.Message);Text(t.Reply.isEmpty ? locale.interfaceText(t.Closed ? "已处理":"待回复") : t.Reply).font(.callout).foregroundStyle(.secondary)}}}
    }.disabled(sending).navigationTitle(locale.interfaceText("提交反馈")).toolbar{Button(locale.interfaceText("完成")){dismiss()}.disabled(sending)}
    .task{await refresh()}.task(id:selections){let items=selections;loading=true;images=[];photoError=false
        do {var out=[Data]();for item in items{guard let raw=try await item.loadTransferable(type:Data.self),raw.count<=10*1024*1024 else{throw LinkError(locale.interfaceText("图片过大或无法读取"))};let jpg=await Task.detached{()->Data? in guard let src=CGImageSourceCreateWithData(raw as CFData,nil),let thumb=CGImageSourceCreateThumbnailAtIndex(src,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:2200] as CFDictionary) else{return nil};return UIImage(cgImage:thumb).jpegData(compressionQuality:0.85)}.value
          guard let jpg,jpg.count<=10*1024*1024 else{throw LinkError(locale.interfaceText("图片过大或无法读取"))};out.append(jpg)}
          if !Task.isCancelled{images=out;loading=false}
        }catch{if !Task.isCancelled{note=error.localizedDescription;photoError=true;loading=false}}
    }}}
    private func refresh()async{do{let d=try await account.post("feedback/history");history=try JSONDecoder().decode([Ticket].self,from:d)}catch{note=error.localizedDescription}}
    private func send()async{guard !sending,!loading,!photoError,selections.count==images.count else{return};sending=true;defer{sending=false}
        let k=UUID().uuidString;var body=Data();func add(_ s:String){body.append(Data(s.utf8))}
        for (n,v) in [("message",message),("contact",contact)]{add("--\(k)\r\nContent-Disposition: form-data; name=\"\(n)\"\r\n\r\n\(v)\r\n")}
        for img in images{add("--\(k)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"image.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n");body.append(img);add("\r\n")};add("--\(k)--\r\n")
        do{_=try await account.post("feedback",data:body,contentType:"multipart/form-data; boundary="+k,timeout:90);message="";contact="";selections=[];images=[];note=locale.interfaceText("已提交，可在此查看回复");await refresh()}catch{note=error.localizedDescription}
    }
}

struct WatchedWindowsSection: View {
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scene
    @ObservedObject var directory: WatchDirectory
    let account: String
    let computers: [PairedComputer]
    @State private var confirmAll=false
    private var rows:[WatchedWindow] {
        directory.owner==account ? Array(directory.items.reversed()) : []
    }
    private func remove(_ targets:[WatchedWindow]) {
        Task {await WatchIsland.reconcile(account,cancel:targets)}
    }
    var body: some View {
        Section {
            if rows.isEmpty {
                Label(locale.interfaceText("暂无关注的窗口"),systemImage:"bell.slash")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rows) { item in
                    row(item)
                }
                if rows.count>1 {
                    Button(role:.destructive) {confirmAll=true} label:{
                        Label(locale.interfaceText("取消全部关注"),systemImage:"bell.slash")
                            .foregroundStyle(AccountActionColor.destructive)
                    }
                    .disabled(!directory.removing.isEmpty)
                    .confirmationDialog(locale.interfaceText("取消所有窗口的任务提醒？"),isPresented:$confirmAll,titleVisibility:.visible) {
                        Button(locale.interfaceText("取消全部关注"),role:.destructive) {remove(rows)}
                        Button(locale.interfaceText("取消"),role:.cancel) {}
                    }
                }
                if let problem=directory.problem {
                    HStack {
                        Text(locale.interfaceText(problem.rawValue)).font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        if problem == .offline {
                            Button(locale.interfaceText("重试")) {Task {await WatchIsland.reconcile(account)}}
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text(locale.interfaceText("当前关注的窗口"))
                Spacer()
                Text(verbatim:String(rows.count)).monospacedDigit()
            }
        } footer: {
            if !rows.isEmpty {
                Text(locale.interfaceText("灵动岛数字代表关注的窗口数。取消关注只会停止提醒，不会关闭窗口。"))
            }
        }
        .task(id:scene == .active) {
            if scene == .active {await WatchIsland.reconcile(account)}
        }
    }

    private func row(_ item:WatchedWindow)->some View {
        let name=computers.first{$0.id.lowercased()==item.device}?.displayName ?? locale.interfaceText("电脑")
        let app=item.source.isEmpty ? locale.interfaceText("任务窗口") : item.source
        return HStack(spacing:12) {
            Image(systemName:"bell.fill").font(.callout).foregroundStyle(.secondary).accessibilityHidden(true)
            WindowRowLabel(app:app,title:item.title,computer:name)
            Spacer(minLength:0)
            if directory.removing.contains(item.id) {
                ProgressView().controlSize(.small)
            } else {
                Button {remove([item])} label:{
                    Text(locale.interfaceText("取消关注")).font(.subheadline).frame(minHeight:44)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(AccountActionColor.destructive)
                .disabled(!directory.removing.isEmpty)
                .accessibilityHint(Text(verbatim:(item.title ?? app)+" · "+name))
            }
        }
    }
}

private struct SystemNoticePreference:View {
    let account:CloudAccount
    @State private var enabled=false
    @State private var ready=false
    @State private var busy=false
    @State private var prompt=false
    @State private var problem=""
    @Environment(\.locale) private var locale
    @AppStorage("Sharkode.systemNotice.install") private var install=""
    private func sync(_ op:String) async {
        busy=true;defer{busy=false}
        if install.isEmpty{install=UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased()}
        var fields=["op":op,"install":install]
        do {
            if op=="enable"{
                fields["token"]=try await WatchNotifications.token()
                fields["environment"]=WatchNotifications.environment
            }
            let data=try await account.post("system-notices/subscription",data:JSONEncoder().encode(fields),timeout:8)
            enabled=try JSONDecoder().decode([String:Bool].self,from:data)["enabled"]==true;ready=true;problem=""
        }catch{if !Task.isCancelled{problem=error.localizedDescription}}
    }
    var body:some View{
        Toggle(isOn:Binding(get:{enabled},set:{on in if on{prompt=true}else{Task{await sync("disable")}}})){
            Label(locale.interfaceText("系统通知"),systemImage:"bell")
        }.disabled(!ready || busy).task(id:account.username){ready=false;await sync("status")}
        .alert(locale.interfaceText("接收系统通知？"),isPresented:$prompt){
            Button(locale.interfaceText("开启")){Task{await sync("enable")}}
            Button(locale.interfaceText("取消"),role:.cancel){}
        }message:{Text(locale.interfaceText("在锁屏接收维护时间、服务调整和新版本功能变动。你可以随时关闭，不影响任务提醒。"))}
        if !problem.isEmpty{Button{Task{await sync("status")}}label:{Text(problem+" · "+locale.interfaceText("重试")).font(.footnote)}.disabled(busy)}
    }
}

@MainActor
struct FriendPage: View {
    let account: CloudAccount
    struct Snapshot: Decodable {
        struct Policy: Decodable { let Enabled:Bool; let Guest,Host,Bonus,Minutes,Hours:Int }
        struct Line: Decodable { let At:Double; let State:String; let Days:Int }
        let Rules:Policy
        let Now,Deadline,Seconds:Double
        let Code,State,Message:String
        let Count,Total:Int
        let History:[Line]
    }
    @Binding var snapshot:Snapshot?
    @State private var input=""
    @State private var message=""
    @State private var loading=false
    @State private var received=Date()
    @State private var poster:UIImage?
    private static func digest(_ value:String)->String {
        SHA256.hash(data:Data(("sharkode.invite."+value).utf8)).map{String(format:"%02x",$0)}.joined()
    }
    static func fetch(_ a:CloudAccount,code:String="") async throws -> Snapshot {
        #if DEBUG && FRIEND_PREVIEW
        let now=Date().timeIntervalSince1970
        return Snapshot(Rules:.init(Enabled:true,Guest:3,Host:3,Bonus:7,Minutes:10,Hours:72),
                        Now:now,Deadline:now+226800,Seconds:0,Code:"SHARKODE",State:"",
                        Message:code.isEmpty ? "" : "活动尚未开放，未提交邀请码。",
                        Count:2,Total:6,History:[.init(At:now-1200,State:"待验证",Days:0),
                            .init(At:now-3600,State:"已生效",Days:3),.init(At:now-7200,State:"已生效",Days:3)])
        #else
        let phone=UIDevice.current.identifierForVendor.map{digest($0.uuidString)} ?? ""
        let payload=try JSONEncoder().encode(["Phone":phone,"Code":code])
        let result=try JSONDecoder().decode(Snapshot.self,from:try await a.post("commerce/friends",data:payload,timeout:7))
        UserDefaults.standard.set(result.Rules.Enabled && result.State=="待验证",forKey:digest(a.username))
        return result
        #endif
    }
    static func pulse(_ a:CloudAccount,device:String) async {
        #if DEBUG && FRIEND_PREVIEW
        return
        #else
        guard UserDefaults.standard.bool(forKey:digest(a.username)) else{return}
        if let data=try? await a.post("commerce/friends",data:JSONEncoder().encode(["Device":device]),timeout:4),
           let state=try? JSONDecoder().decode([String:Bool].self,from:data) {
            UserDefaults.standard.set(state["Pending"]==true,forKey:digest(a.username))
        }
        #endif
    }
    private func refresh(_ code:String="") async {
        guard !loading else{return}
        loading=true;defer{loading=false}
        do {
            let item=try await Self.fetch(account,code:code)
            snapshot=item;received=Date();message=item.Message
            let renderer=ImageRenderer(content:pass(item).frame(width:360).padding(24).background(Color(white:0.96)))
            renderer.scale=3;poster=renderer.uiImage
        } catch {message="未能读取邀请，请稍后刷新。"}
    }
    private func pass(_ item:Snapshot,interactive:Bool=false)->some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Image("SharkodeWordmark").renderingMode(.template).resizable().scaledToFit().frame(width:118)
                Spacer()
                Image(systemName:"sparkle").font(.title2)
            }
            Text(item.Code).font(.system(size:40,weight:.medium,design:.monospaced)).tracking(4).minimumScaleFactor(0.55).lineLimit(1)
            HStack {Text("好友邀请码");Spacer();Text("gateway.example.invalid")}.font(.caption).opacity(0.85)
            if interactive {
                Divider().overlay(.white.opacity(0.24))
                HStack(spacing:0) {
                    Button {
                        UIPasteboard.general.string=item.Code
                        copied=true
                    } label:{
                        Label(copied ? "已复制":"复制邀请码",systemImage:copied ? "checkmark":"doc.on.doc")
                            .frame(maxWidth:.infinity,minHeight:46).contentShape(Rectangle())
                    }.task(id:copied) {
                        guard copied else{return}
                        try? await Task.sleep(for:.seconds(2))
                        if !Task.isCancelled {copied=false}
                    }
                    Rectangle().fill(.white.opacity(0.3)).frame(width:1,height:20)
                    if let poster {
                        let image=Image(uiImage:poster)
                        ShareLink(item:image,message:Text(shareText(item.Code)),preview:SharePreview("Sharkode 好友邀请",image:image)){
                            shareLabel
                        }
                    } else {
                        ShareLink(item:shareText(item.Code)){shareLabel}
                    }
                }.font(.subheadline.weight(.medium)).buttonStyle(.plain)
                .padding(.vertical,-10)
            }
        }.padding(22).foregroundStyle(.white)
        .background {
            ZStack {
                Color(white:0.065)
                EllipticalGradient(colors:[.white,.cyan.opacity(0.55),.indigo.opacity(0.38),.clear],center:.bottomTrailing,startRadiusFraction:0,endRadiusFraction:0.8)
                ForEach(0..<18,id:\.self){i in
                    Ellipse().stroke(.white.opacity(0.18),lineWidth:0.6).rotationEffect(.degrees(-31)).offset(x:CGFloat(100+i*4),y:50)
                }
                if interactive {LinearGradient(colors:[.clear,.black.opacity(0.68)],startPoint:UnitPoint(x:0.5,y:0.58),endPoint:.bottom)}
            }
        }.clipShape(RoundedRectangle(cornerRadius:25,style:.continuous))
    }
    @State private var copied=false
    @State private var showRules=false
    @State private var confirm=false
    @FocusState private var editing:Bool
    private var shareLabel:some View {
        Label("分享",systemImage:"square.and.arrow.up").frame(maxWidth:.infinity,minHeight:46).contentShape(Rectangle())
    }
    private func shareText(_ code:String)->String {
        #if DEBUG && FRIEND_PREVIEW
        return "Sharkode 好友邀请 · 示例码 "+code
        #else
        return "一起用 Sharkode 远程操作电脑。邀请码 "+code+"  https://gateway.example.invalid/invite/#"+code
        #endif
    }
    private func metric(_ title:String,_ value:Int,_ unit:String)->some View {
        VStack(spacing:4){
            HStack(alignment:.firstTextBaseline,spacing:4){
                Text("\(value)").font(.system(size:25,weight:.semibold,design:.rounded))
                Text(unit).font(.caption)
            }
            Text(title).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity)
    }
    private func entry(_ d:Snapshot)->some View {
        TimelineView(.periodic(from:received,by:1)){tick in
            let left=Int(d.Deadline-d.Now-tick.date.timeIntervalSince(received))
            if left>0 {
                VStack(alignment:.leading,spacing:14){
                    ViewThatFits(in:.horizontal){
                        HStack {Text("填写邀请码").font(.headline);Spacer();timer(left)}
                        VStack(alignment:.leading){Text("填写邀请码").font(.headline);timer(left)}
                    }
                    Text("输入好友的 8 位邀请码，完成验证后可获 \(d.Rules.Guest) 天 Pro。").font(.footnote).foregroundStyle(.secondary)
                    TextField("",text:$input,prompt:Text("请输入邀请码").font(.body))
                        .keyboardType(.asciiCapable).textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .focused($editing).multilineTextAlignment(.center).font(.system(size:23,weight:.medium,design:.monospaced)).tracking(3)
                        .frame(height:54).background(.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:15))
                        .overlay(RoundedRectangle(cornerRadius:15).stroke(.primary.opacity(editing ? 0.42:0.07),lineWidth:1))
                        .onChange(of:input){_,v in
                            input=String(v.uppercased().filter{$0.isASCII && ($0.isLetter || $0.isNumber)}.prefix(8))
                            message=""
                        }
                        .submitLabel(.done).onSubmit{editing=false}
                    if !message.isEmpty {Text(message).font(.footnote).foregroundStyle(.secondary)}
                    Button {editing=false;confirm=true} label:{
                        Text("确认填写").font(.body.weight(.semibold)).frame(maxWidth:.infinity,minHeight:46)
                            .foregroundStyle(.white).background(.black,in:Capsule())
                    }.buttonStyle(.plain).disabled(input.count != 8 || loading).opacity(input.count==8 && !loading ? 1:0.35)
                    .animation(.easeOut(duration:0.2),value:input.count==8)
                }.padding(18).background(.thinMaterial,in:RoundedRectangle(cornerRadius:24,style:.continuous))
            }
        }
        .alert("确认使用 \(input)？",isPresented:$confirm){
            Button("取消",role:.cancel){}
            Button("确认填写"){Task{await refresh(input)}}
        } message:{Text("每个账号只能填写一次，确认后无法更换。")}
    }
    private func timer(_ left:Int)->some View{
        Label(String(format:"剩余 %02d:%02d:%02d",left/3600,left/60%60,left%60),systemImage:"timer")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .padding(.horizontal,10).padding(.vertical,6).background(.primary.opacity(0.05),in:Capsule())
    }
    private func rules(_ p:Snapshot.Policy)->some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:16){
                    Text("如何参与").font(.headline)
                    Text("注册后 \(p.Hours) 小时内，在邀请好友页面填写好友的邀请码。每个账号只能填写一次，每台手机只能领取一次新人奖励。")
                    Text("何时生效").font(.headline)
                    Text("绑定电脑，在这台电脑上成功发送一条指令，再累计观看 \(p.Minutes) 分钟。若这台电脑已参与过其他新人的邀请，或邀请人也绑定过它，管理员会先核实邀请。日常重复连接不受影响。")
                    Text("会员奖励").font(.headline)
                    Text("验证通过后，新人获得 \(p.Guest) 天 Pro，邀请人获得 \(p.Host) 天 Pro。好友首次付费后，邀请人再获得 \(p.Bonus) 天 Pro。退款会扣回对应的额外奖励。")
                    Text("邀请人数和累计奖励天数不限。已有会员的奖励天数会顺延，永久会员不累加天数。")
                }.lineSpacing(5).frame(maxWidth:.infinity,alignment:.leading).padding(24)
            }.navigationTitle("活动规则").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.confirmationAction){Button("完成"){showRules=false}}}
        }.presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
    }
    @ViewBuilder private func details(_ d:Snapshot)->some View {
        pass(d,interactive:true)
        HStack {
            metric("有效邀请",d.Count,"人")
            Divider().frame(height:32)
            metric("累计获得",d.Total,"天")
        }.padding(.vertical,4)
        if !d.State.isEmpty {
            VStack(alignment:.leading,spacing:12){
                Text(d.State).font(.headline)
                if d.State=="待复核" {
                    Text("这台电脑有其他邀请或绑定记录。管理员核实后可继续累计观看时间，正常远控不受影响。").font(.footnote)
                } else if d.State=="待验证"{
                    ProgressView(value:min(d.Seconds,Double(d.Rules.Minutes*60)),total:Double(d.Rules.Minutes*60))
                    Text("在绑定的电脑上成功发送一条指令，再累计观看 \(d.Rules.Minutes) 分钟。已记录 \(Int(d.Seconds)/60) 分钟。").font(.footnote)
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(18).background(.thinMaterial,in:RoundedRectangle(cornerRadius:24))
        } else if d.Deadline>d.Now {entry(d)}
        VStack(alignment:.leading,spacing:16){
            Text("邀请记录").font(.headline)
            if d.History.isEmpty {Text("还没有邀请记录").foregroundStyle(.secondary)}
            ForEach(d.History.indices,id:\.self){ i in
                let item=d.History[i]
                if i>0 {Divider()}
                HStack {
                    Text(Date(timeIntervalSince1970:item.At),style:.date)
                    Spacer()
                    Text(item.State).foregroundStyle(.secondary)
                    Text(item.Days>0 ? "+\(item.Days) 天":"—").fontWeight(.medium).frame(minWidth:52,alignment:.trailing)
                }.font(.subheadline)
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(18).background(.thinMaterial,in:RoundedRectangle(cornerRadius:24))
        Button("活动规则"){editing=false;showRules=true}
            .font(.footnote).foregroundStyle(.secondary).frame(minHeight:44)
            .sheet(isPresented:$showRules){rules(d.Rules)}
    }
    var body:some View {
        ScrollView {
            VStack(spacing:18){
                if let d=snapshot,d.Rules.Enabled {details(d)}
                else if loading {ProgressView()}
                else {Text(message);Button("重新加载"){Task{await refresh()}}}
            }.padding(.horizontal,18).padding(.bottom,12)
        }
        .contentMargins(.top,6,for:.scrollContent)
        .stationGlassList()
        .scrollDismissesKeyboard(.interactively).navigationTitle("邀请好友").navigationBarTitleDisplayMode(.inline)
        .task{await refresh()}.refreshable{await refresh()}
    }
}
