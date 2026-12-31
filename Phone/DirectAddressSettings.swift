#if canImport(SharkPeer)
import SwiftUI
import SharkPeer

struct DirectAddressHint: Codable, Equatable {
    let address: String
    let port: Int

    static func key(_ account: String, _ device: String) -> String {
        account + "/direct/" + device.lowercased()
    }

    @MainActor static func read(device: UUID) -> Self? {
        guard let account = SecureStore.read(CloudAccount.self, CloudAccount.storage) else { return nil }
        return SecureStore.read(Self.self, key(PhoneModel.library(account), device.uuidString))
    }
}

struct DirectAddressSettings: View {
    @ObservedObject var model: PhoneModel
    @State private var selection: String?

    private var selected: PairedComputer? {
        model.computers.first { $0.id == selection } ?? model.computers.first
    }

    var body: some View {
        Form {
            if let account = model.historyAccount, let computer = selected {
                Section {
                    if model.computers.count > 1 {
                        Picker("被控电脑", selection: Binding(get: { computer.id }, set: { selection = $0 })) {
                            ForEach(model.computers) { item in
                                Text(verbatim: item.displayName).tag(item.id)
                            }
                        }.accessibilityIdentifier("direct-target-device")
                    } else {
                        LabeledContent("被控电脑", value: computer.displayName)
                    }
                }
                let key = DirectAddressHint.key(account, computer.id)
                DirectAddressEditor(key: key) {
                    if model.historyAccount == account, model.computers.first?.id == computer.id {
                        TailnetSession.reconnect()
                    }
                }.id(key)
            } else {
                Section {
                    Text("绑定电脑后可设置直连地址。")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contentMargins(.top, 6, for: .scrollContent)
        .scrollDismissesKeyboard(.interactively)
        .stationGlassList()
        .navigationTitle("直连设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DirectAddressEditor: View {
    let key: String
    let onSaved: () -> Void
    @State private var saved: DirectAddressHint?
    @State private var address = ""
    @State private var port = ""
    @State private var saveFailed = false
    @State private var result = ""
    @State private var checking = false
    @FocusState private var focused: Field?

    private enum Field: Hashable { case address, port }

    private var typedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var typedPort: String { port.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validAddress: Bool { PeerValidDirectTarget(typedAddress, 0) }
    private var validPort: Int? {
        if typedPort.isEmpty { return 0 }
        guard typedPort.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(typedPort), (1...65535).contains(value) else { return nil }
        return value
    }
    private var hint: DirectAddressHint? {
        guard validAddress, let validPort else { return nil }
        return DirectAddressHint(address: typedAddress, port: validPort)
    }

    private func load(_ hint: DirectAddressHint?) {
        saved = hint
        address = hint?.address ?? ""
        port = hint.map { $0.port == 0 ? "" : String($0.port) } ?? ""
    }

    private func save(_ hint: DirectAddressHint?) {
        do {
            if let hint { try SecureStore.save(hint, key) }
            else { try SecureStore.remove(key) }
            focused = nil
            load(hint)
            onSaved()
        } catch {
            saveFailed = true
        }
    }

    var body: some View {
        Section {
            LabeledContent("IP / 域名") {
                TextField("自动发现", text: $address)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.next)
                    .onSubmit { focused = .port }
                    .focused($focused, equals: .address)
                    .privacySensitive()
                    .accessibilityIdentifier("direct-target-address")
            }
            LabeledContent("UDP 端口") {
                TextField("自动", text: $port)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .focused($focused, equals: .port)
                    .privacySensitive()
                    .accessibilityIdentifier("direct-target-port")
            }
            if !validAddress && (!typedAddress.isEmpty || !typedPort.isEmpty) {
                Text("请输入有效的 IP 地址或域名。")
                    .font(.footnote).foregroundStyle(.orange)
            } else if validPort == nil {
                Text("UDP 端口可留空，或填写 1–65535。")
                    .font(.footnote).foregroundStyle(.orange)
            }
            Button(checking ? "正在检查…" : "检查地址解析") {
                guard let target = hint else { return }
                focused = nil
                checking = true
                result = ""
                Task {
                    let value = await Task.detached { PeerCheckDirectTarget(target.address, target.port) }.value
                    checking = false
                    guard target == hint else { return }
                    result = ["invalid", "unresolved"].contains(value) ? "未找到可用地址，请检查网络或域名。" : "地址可用（\(value)）。端口与电脑连通性将在连接时验证。"
                }
            }
            .disabled(hint == nil || checking)
            .onChange(of: hint) { result = "" }
            if !result.isEmpty { Text(result).font(.footnote).foregroundStyle(.secondary) }
            Button("保存并应用") { if let hint { save(hint) } }
                .disabled(hint == nil || hint == saved)
                .accessibilityIdentifier("direct-target-save")
            if saved != nil {
                Button("恢复自动发现", role: .destructive) { save(nil) }
                    .accessibilityIdentifier("direct-target-reset")
            }
        } header: {
            Text("直连地址")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("例如 203.0.113.10 或 mac.example.com。")
                Text("端口留空时尝试使用协商结果。使用公网端口映射时，请更新电脑端 Sharkode，将外部 UDP 端口转发到电脑的 UDP 52918，然后在此填写外部端口。直连失败后仍可尝试其他线路。")
            }
        }
        .onAppear { load(SecureStore.read(DirectAddressHint.self, key)) }
        .alert("无法保存设置", isPresented: $saveFailed) { Button("好") {} }
    }
}
#endif

#if canImport(SharkPeer)
import VisionKit
import AVFoundation

struct PrivateRelaySettings: View {
    struct Node:Decodable,Identifiable {
        let id,name,address:String
        let port:Int
    }
    struct Settings:Decodable {
        let nodes:[Node]
        var selected,mode:String
        var official:Bool
        let revision:Int
    }
    struct Result:Decodable {let settings:Settings;let limit:Int}
    @ObservedObject var model:PhoneModel
    @State private var config:Settings?
    @State private var limit=0
    @State private var code=""
    @State private var name=""
    @State private var note=""
    @State private var busy=false
    @State private var scanning=false
    @State private var removing:Node?
    @State private var selectionFailed=false
    private var computer:PairedComputer? {model.computers.first{$0.pair.device != nil}}
    var body:some View {
        Form {
            if computer == nil {Text("绑定电脑后可添加节点。")}
            else {
                if let s=config {
                    Section {
                        if s.nodes.isEmpty {Text("还没有私有节点").foregroundStyle(.secondary)}
                        ForEach(Array(s.nodes.enumerated()),id:\.element.id) { i,node in
                            HStack {
                                Button {
                                    select(s,id:s.selected == node.id ? "" : node.id)
                                } label: {
                                    HStack {
                                        Image(systemName:s.selected == node.id ? "checkmark.circle.fill":"circle")
                                        VStack(alignment:.leading) {
                                            Text(verbatim:node.name)
                                            if i >= limit {Text("已超出当前额度").font(.caption).foregroundStyle(.secondary)}
                                            Text(verbatim:"\(node.address):\(node.port)").font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }.disabled(i >= limit && s.selected != node.id)
                                Spacer()
                                Button(role:.destructive){removing=node} label:{Image(systemName:"trash")}.accessibilityLabel("移除节点")
                            }.buttonStyle(.borderless)
                        }
                    } header:{ Text("我的节点 · 已绑定 \(s.nodes.count) 台，上限 \(limit) 台") }
                    footer:{Text("点选即切换，再点一次可取消。设置同步到此账号的已配对设备。")}
                    if !s.nodes.isEmpty {
                        let available = s.nodes.prefix(limit).contains{$0.id == s.selected}
                        Section("连接策略") {
                            ForEach(["auto","first","only"], id: \.self) { mode in
                                Button {
                                    select(s,mode:mode)
                                } label: {
                                    HStack {
                                        Text(mode=="auto" ? "优先直连" : mode=="first" ? "优先私有中转" : "仅私有中转")
                                        Spacer()
                                        if s.mode==mode && available {
                                            Image(systemName:"checkmark").fontWeight(.semibold)
                                        }
                                    }.contentShape(Rectangle())
                                }.disabled(!available)
                                 .accessibilityAddTraits(s.mode==mode && available ? .isSelected:[])
                            }
                            if s.mode != "only" && available {
                                Toggle("允许官方画面中转兜底",isOn:Binding(get:{s.official},set:{select(s,official:$0)}))
                            }
                        }
                    }
                    if s.nodes.count < limit {
                        Section {
                            Button {
                                UIPasteboard.general.string="curl -fsSL https://gateway.example.invalid/relay.sh | sh"
                                note="已复制。请以管理员身份在服务器终端粘贴并回车。"
                            } label:{Label("复制服务器安装命令",systemImage:"doc.on.doc")}
                            Text("用 root 在公网 Linux 服务器运行。安装程序会按需安装 Docker。请在云防火墙放行 TCP 和 UDP 3478、UDP 49160–49260。").font(.footnote).foregroundStyle(.secondary)
                        } header:{Text("1 · 在服务器上运行一次")}
                        Section {
                            TextField("节点名称（选填）",text:$name)
                            TextField("24 位绑定码",text:$code).autocorrectionDisabled().textInputAutocapitalization(.never)
                            Button {
                                Task {
                                    guard DataScannerViewController.isSupported,await AVCaptureDevice.requestAccess(for:.video),DataScannerViewController.isAvailable else {note="无法使用相机，请粘贴节点绑定码。";return}
                                    scanning=true
                                }
                            } label:{Label("扫描节点二维码",systemImage:"qrcode.viewfinder")}
                            Button("绑定节点"){Task{await update("claim")}}.disabled(cleanCode.count != 24)
                        } header:{Text("2 · 扫码或输入绑定码")}
                        footer:{Text("仅绑定自己信任的服务器。节点可见连接 IP 和流量大小。首个节点绑定后启用优先直连，默认不回退官方画面中转。")}
                    } else if limit==0 {Text("当前账号暂不可使用私有中转。")}
                }
                if busy {ProgressView()}
                if !note.isEmpty {Text(note).font(.footnote)}
                Button("刷新节点列表"){Task{await update("list")}}
            }
        }.disabled(busy).stationGlassList().navigationTitle("私有中转").navigationBarTitleDisplayMode(.inline)
        .task(id:model.historyAccount){config=nil;await update("list")}
        .sheet(isPresented:$scanning) {
            NavigationStack {
                Scanner(relayCode:true,failed:{note=$0;scanning=false}) { raw in
                    scanning=false
                    if raw.hasPrefix("sharkode-relay:"){ code=String(raw.dropFirst("sharkode-relay:".count)) }
                    else {note="无效的节点二维码。"}
                }.toolbar{Button("取消"){scanning=false}}
            }
        }
        .alert("连接策略未同步",isPresented:$selectionFailed) {
            Button("刷新设置"){Task{await update("list")}}
            Button("关闭",role:.cancel){}
        } message:{Text("已恢复上次的选择，请检查网络或刷新节点列表。")}
        .alert("从账号移除节点？",isPresented:Binding(get:{removing != nil},set:{if !$0{removing=nil}}),presenting:removing){ node in
            Button("移除",role:.destructive){Task{await update("remove",id:node.id)}}
            Button("取消",role:.cancel){}
        } message:{node in Text("移除「\(node.name)」后不再签发新凭证。移除当前节点会恢复默认连接策略。")}
    }
    private var cleanCode:String { code.trimmingCharacters(in:.whitespacesAndNewlines) }
    @MainActor private func select(_ previous:Settings,id:String?=nil,mode:String?=nil,official:Bool?=nil) {
        guard !busy,config?.revision==previous.revision,let device=computer?.id else{return}
        var next=previous
        next.selected=id ?? previous.selected
        next.mode=next.selected.isEmpty ? "auto" : mode ?? previous.mode
        next.official=next.mode != "only" && !next.selected.isEmpty && (official ?? previous.official)
        guard next.mode != previous.mode || next.selected != previous.selected || next.official != previous.official else{return}
        busy=true
        config=next
        note=""
        Task {
            guard device==computer?.id else {busy=false;return}
            await update("select",id:next.selected,rollback:previous)
        }
    }
    @MainActor private func update(_ op:String,id:String="",rollback:Settings?=nil) async {
        guard (!busy || rollback != nil),let pc=computer else{return}
        busy=true;defer{busy=false}
        do {
            let user=try CloudTransport.account(pc.pair)
            let data:[String:Any]=["id":id,"code":op=="claim" ? cleanCode:"","name":name,"revision":config?.revision ?? 0,"mode":config?.mode ?? "auto","official":config?.official ?? false]
            let raw=try await user.post("private-relay/"+pc.id.lowercased()+"/"+op,data:JSONSerialization.data(withJSONObject:data),timeout:7)
            let result=try JSONDecoder().decode(Result.self,from:raw)
            guard !Task.isCancelled,computer?.id==pc.id else{return}
            let s=result.settings
            config=s;limit=result.limit
            user.rememberRoute(s.selected.isEmpty ? "off":s.mode+(s.official ? "+official":""))
            note=""
            if op != "list" {
                if op=="claim" {name="";code=""}
                TailnetSession.reconnect()
            }
        } catch {
            guard !Task.isCancelled,computer?.id==pc.id else{return}
            if let rollback {config=rollback;selectionFailed=true;return}
            note=op=="claim" ? "绑定失败，请检查绑定码是否过期或已被使用，并刷新列表。":"节点设置未同步，请检查网络、更新电脑端后刷新。"}
    }
}
#endif
