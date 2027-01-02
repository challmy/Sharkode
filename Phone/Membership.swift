import SwiftUI
import StoreKit

struct MembershipStatus: Decodable {
    struct Limits: Decodable { let Daily, Devices: Int }
    let AppAccountToken: UUID
    let Until: Int64
    let Enforced, StoreReady: Bool
    let QuotaEnforced, TaskRemindersProOnly, FileUploadProOnly: Bool?
    var FullscreenProOnly, SkydiveProOnly: Bool?
    var FileUploadDaily, FileUploadRemaining: Int?
    enum Feature { case reminders, files, fullscreen, skydive }
    var uploadAllowance: String {
        if requiresPro(.files) {return "Pro 专享"}
        if let daily=FileUploadDaily, daily>0, let left=FileUploadRemaining {
            return "今日剩余 \(left)/\(daily) 次"
        }
        return "不限次数"
    }
    func requiresPro(_ feature: Feature) -> Bool {
        if feature == .skydive {return SkydiveProOnly == true && Until <= Int64(Date().timeIntervalSince1970)}
        if feature == .fullscreen {return FullscreenProOnly == true && Until <= Int64(Date().timeIntervalSince1970)}
        let restricted = feature == .reminders ? TaskRemindersProOnly : FileUploadProOnly
        return (restricted ?? Enforced) && Until <= Int64(Date().timeIntervalSince1970)
    }
    let Limits: Limits
    let Products: [String]
    var CNYFen: [String:Int]? = nil
    func matchesPrice(_ item: Product) -> Bool {
        guard item.priceFormatStyle.currencyCode == "CNY", let prices=CNYFen else { return true }
        guard let fen=prices[item.id] else {return false}
        return item.price == Decimal(fen)/100
    }
    var GroupAvailable, SupportAvailable: Bool?
    var Lifetime: Bool? = nil
    var LifetimeNumber: UInt64? = nil
    var LifetimeProduct: String? = nil
    var LifetimeEnd: Int64? = nil
    var TaskDaily: [String:Int]? = nil
    var TaskRemaining: [String:Int]? = nil
}

enum ProCatalog {
    static let lifetime = "org.example.communityapp.pro.lifetime"
    static let permanent = [lifetime,lifetime+".launch",lifetime+".returning",lifetime+".annual"]
    static var supported: [String] { ids + permanent }
    static func badge(_ id:String)->String? {
        [ids[0]:"每月续订",ids[1]:"每季续订",ids[2]:"每年续订",lifetime:"一次买断",lifetime+".launch":"首发优惠",lifetime+".returning":"老用户专享",lifetime+".annual":"年卡用户专享"][id]
    }
    static let ids = ["org.example.communityapp.pro.monthly","org.example.communityapp.pro.quarterly","org.example.communityapp.pro.yearly"]
}
@MainActor
enum StoreDelivery {
    // Debug runs and TestFlight use the isolated ledger. The server independently verifies Apple's signed environment.
    static func statusPath() async -> String {
        #if DEBUG
        return "commerce/sandbox-status"
        #else
        if case .verified(let app) = try? await AppTransaction.shared {
            return app.environment == .sandbox ? "commerce/sandbox-status" : "commerce/status"
        }
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? "commerce/sandbox-status" : "commerce/status"
        #endif
    }
    static func receive(_ result: VerificationResult<StoreKit.Transaction>, account: CloudAccount, restoring: Bool = false) async throws {
        guard case .verified(let transaction) = result else { throw LinkError("Apple 交易校验未通过。") }
        guard ProCatalog.supported.contains(transaction.productID) else { return }; guard transaction.environment != .xcode else { throw LinkError("Local StoreKit transaction") }
        let prefix = transaction.environment == .sandbox ? "commerce/sandbox-" : "commerce/"
        _ = try await account.post(prefix + (restoring ? "restore" : "verify"), data: JSONEncoder().encode(["JWS": result.jwsRepresentation]))
        await transaction.finish()
    }
    // Only a user-initiated restore may ask the server to check a detached order.
    // A token mismatch by itself is never proof that the current account owns it.
    static func restorePurchases(account: CloudAccount, afterCheckout: (token: UUID, product: String)? = nil) async throws -> Bool {
        var restored = false
        var failed = false
        for await result in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let tx) = result else { failed = true; continue }
            guard ProCatalog.supported.contains(tx.productID), tx.environment != .xcode else { continue }
            if let afterCheckout {
                guard tx.productID == afterCheckout.product,
                      tx.appAccountToken == nil || tx.appAccountToken == afterCheckout.token else { continue }
            }
            try Task.checkCancellation()
            do {
                try await receive(result, account: account, restoring: afterCheckout == nil)
                restored = true
            } catch { failed = true }
        }
        if failed { throw LinkError("未能核验全部购买，请用原 Apple 登录方式重试，或在「提交反馈」附上订单。请勿重复付款。") }
        return restored
    }
    static func observe(account:CloudAccount) async {
        for await item in StoreKit.Transaction.unfinished {
            guard !Task.isCancelled else { return }
            try? await receive(item,account:account)
        }
        for await item in StoreKit.Transaction.updates {
            guard !Task.isCancelled else { return }
            try? await receive(item,account:account)
        }
    }
}

/// Owns the in-flight system request even if the user leaves and reopens Settings.
@MainActor final class ProCheckout: ObservableObject {
    static let shared = ProCheckout()
    enum Stage: Equatable { case confirm(String), verify(String), restore }
    @Published private(set) var stage: Stage?
    @Published private(set) var slow = false
    @Published private(set) var message: String?
    @Published private(set) var revision = 0
    private(set) var owner: UUID?
    private var hint: Task<Void,Never>?
    func begin(_ action:Stage, owner:UUID) -> Bool {
        guard stage == nil else { return false }
        self.owner=owner; message=nil; stage=action; slow=false
        hint=Task { [weak self] in
            do { try await Task.sleep(for:.seconds(12)) } catch { return }
            self?.slow=true
        }
        return true
    }
    func dismissMessage() { message=nil }
    func verifying(_ product:String) { stage = .verify(product) }
    func finish(_ text:String?, refresh:Bool = false) {
        hint?.cancel(); hint=nil; slow=false; message=text; stage=nil
        if refresh { revision += 1 }
    }
}

// Slide two pages on the same sheet material. Each navigation bar keeps
// its own safe area; neither page is dimmed during the return transition.
struct MembershipPages<Root:View,Detail:View>:View {
    @Binding var showing:Bool
    @ViewBuilder let root:()->Root
    @ViewBuilder let detail:()->Detail
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.layoutDirection) private var direction
    @GestureState private var swipe:CGFloat=0

    var body:some View {
        GeometryReader { bounds in
            let width=max(1,bounds.size.width)
            let sign:CGFloat=direction == .rightToLeft ? -1:1
            let distance=showing ? max(0,width-swipe):0
            ZStack {
                root()
                    .allowsHitTesting(!showing).accessibilityHidden(showing)
                    .offset(x:reduce ? 0 : -sign*distance)
                    .opacity(reduce && showing ? 0:1)
                if showing {
                    NavigationStack {
                        detail().toolbar {
                            ToolbarItem(placement:.topBarLeading) {
                                Button {showing=false} label: {
                                    Image(systemName:"chevron.backward").fontWeight(.semibold)
                                }.accessibilityLabel("返回")
                            }
                        }
                    }
                    .accessibilityAction(.escape){showing=false}
                    .offset(x:reduce ? 0:sign*swipe)
                    .simultaneousGesture(DragGesture(minimumDistance:8,coordinateSpace:.global)
                        .updating($swipe) { value,state,_ in
                            state=min(width,backDistance(value,in:bounds.frame(in:.global),sign:sign))
                        }.onEnded { value in
                            // GestureState may already have reset when the drag ends.
                            let travel=backDistance(value,in:bounds.frame(in:.global),sign:sign)
                            if travel>0 && (travel>width*0.32 || sign*value.predictedEndTranslation.width>width*0.55) {showing=false}
                        })
                    .transition(reduce ? .opacity : .move(edge:.trailing))
                    .zIndex(1)
                }
            }
            .animation(reduce ? .easeOut(duration:0.14):.smooth(duration:0.32),value:showing)
            .animation(.smooth(duration:0.2),value:swipe==0)
            // The sheet clips transitions. Clipping here cuts off the bottom safe area.
        }
    }

    private func backDistance(_ value:DragGesture.Value,in frame:CGRect,sign:CGFloat)->CGFloat {
        let start=sign>0 ? value.startLocation.x-frame.minX : frame.maxX-value.startLocation.x
        guard start>=0, start<32, abs(value.translation.width)>abs(value.translation.height) else{return 0}
        return max(0,sign*value.translation.width)
    }
}

/// Keep arbitrary support instructions intact. Only extract an isolated ID or one marked as WeChat.
private struct SupportDetails {
    let title:String
    let handle:String?
    let note:String

    init(_ raw:String, title:String?=nil, value:String?=nil, note:String?=nil, legacy:Bool=true) {
        if !legacy {
            self.title=title ?? ""
            self.handle=value?.isEmpty == false ? value : nil
            self.note=note ?? raw
            return
        }
        if let title, let value, !title.isEmpty, !value.isEmpty {
            self.title=title
            self.handle=value
            self.note=note ?? ""
            return
        }
        self.title="微信号"
        let text=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        let token=#"[a-zA-Z][a-zA-Z0-9_-]{5,19}|[0-9]{11}"#
        let prefix=#"(?i)(?:专属客服微信号?|客服微信号?|微信号?)\s*[:：•·]?\s*|(?i:\b(?:WeChat(?:[ ]*ID)?|VX|WX)(?:\s*[:：]\s*|\s+))"#
        if let pattern=try? Regex("(?:"+prefix+")("+token+")"+#"(?![a-zA-Z0-9_-])"#), let match=text.firstMatch(of:pattern),
           let range=match[1].range {
            handle=String(text[range])
            let separators=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，。；,;：:·|"))
            self.note=[text[..<match.range.lowerBound],text[match.range.upperBound...]]
                .map{$0.trimmingCharacters(in:separators)}.filter{!$0.isEmpty}.joined(separator:"\n")
        } else if let pattern=try? Regex(token), text.wholeMatch(of:pattern) != nil {
            handle=text
            self.note=""
        } else {
            handle=nil
            self.note=text
        }
    }
}

private struct MemberSupport: View {
    let lifetime:Bool
    private var heading:String { lifetime ? "专属客服" : "Pro 会员群" }
    let details:SupportDetails
    let image:UIImage?
    @State private var copied=false
    @State private var enlarged=false
    @Environment(\.dynamicTypeSize) private var type

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:8) {
                Image(systemName:lifetime ? "headphones" : "person.2").accessibilityHidden(true)
                Text(heading)
            }.font(.headline)
            if let id=details.handle {
                let layout=type.isAccessibilitySize || id.utf8.count > 14 || details.title.count > 10 ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)) : AnyLayout(HStackLayout(spacing:10))
                layout {
                    VStack(alignment:.leading,spacing:4) {
                        Text(verbatim:details.title).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim:id)
                            .font(.system(.title3,design:.rounded,weight:.semibold))
                            .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    }.frame(maxWidth:.infinity,alignment:.leading)
                    Button {
                        UIPasteboard.general.string=id
                        copied=true
                    } label: {
                        HStack(spacing:5) {
                            Image(systemName:copied ? "checkmark":"doc.on.doc")
                            Text(copied ? "已复制" : "复制")
                        }.font(.subheadline.weight(.medium)).fixedSize()
                            .foregroundStyle(.tint)
                            .padding(.horizontal,8)
                            .frame(minHeight:44).contentShape(Rectangle())
                    }.buttonStyle(.plain).sensoryFeedback(.success,trigger:copied){ _,new in new }
                    .task(id:copied) {
                        guard copied else {return}
                        try? await Task.sleep(for:.seconds(2))
                        if !Task.isCancelled {copied=false}
                    }
                }
                .padding(.horizontal,14).padding(.vertical,10)
                .background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:15,style:.continuous))
                .overlay { RoundedRectangle(cornerRadius:15,style:.continuous).strokeBorder(.primary.opacity(0.12),lineWidth:0.7) }
            }
            if !details.note.isEmpty {
                Text(verbatim:details.note).font(.subheadline).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }
            if let image {
                Divider()
                Button { enlarged=true } label: {
                    HStack(spacing:12) {
                        Image(uiImage:image).resizable().interpolation(.none).scaledToFit().frame(width:52,height:52)
                        Text(lifetime ? "查看客服图片":"查看会员群图片").font(.subheadline.weight(.medium))
                        Spacer()
                        Image(systemName:"arrow.up.left.and.arrow.down.right").font(.footnote).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                .sheet(isPresented:$enlarged) {
                    VStack(spacing:24) {
                        Image(uiImage:image).resizable().interpolation(.none).scaledToFit().accessibilityLabel(heading+"图片")
                        ShareLink(item:Image(uiImage:image),preview:SharePreview(heading, image:Image(uiImage:image))) { Text("分享或保存图片") }
                    }.padding(28).presentationDragIndicator(.visible)
                }
            }
        }
        .padding(.vertical,5)
        .frame(maxWidth:.infinity,alignment:.leading)
    }
}

struct MembershipView: View {
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @State private var refreshOnReturn = false
    @State private var foregroundRevision = 0
    @Environment(\.purchase) private var storePurchase
    let account: CloudAccount
    @State private var status: MembershipStatus?
    @State private var products: [Product] = []
    @ObservedObject private var checkout = ProCheckout.shared
    private var busy:Bool { checkout.stage != nil }
    @State private var loading = true
    @State private var issue: String?
    @State private var region: String?
    @State private var generation = UUID()
    private struct Contact: Decodable { let Text:String; let Image:Data?; let ContactTitle,ContactValue,Note:String? }
    @State private var contact: Contact?
    @State private var contactRequest: UUID?
    @State private var purchaseTurn=0
    @ViewBuilder private var retry: some View {
        Button(locale.interfaceText("重试")) { Task { await load() } }
            .disabled(loading || busy)
    }
    var body: some View {
        Form {
            ProPassCard(status:status)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            if let status {
                if let contact, status.Until > Int64(Date().timeIntervalSince1970) {
                    let details=SupportDetails(contact.Text,title:contact.ContactTitle,value:contact.ContactValue,note:contact.Note,legacy:status.Lifetime == true)
                    let image=contact.Image.flatMap { UIImage(data:$0) }
                    if details.handle != nil || !details.note.isEmpty || image != nil {
                        Section {
                            MemberSupport(lifetime:status.Lifetime == true,details:details,image:image)
                        }
                    }
                }
                Section {
                    if status.Lifetime != true, let end=status.LifetimeEnd,end>0, products.contains(where:{$0.type == .nonConsumable}) {
                        let now=Date.now, deadline=Date(timeIntervalSince1970:Double(end))
                        HStack { Text("买断活动剩余时间");Spacer();Text(timerInterval:now...max(now,deadline),countsDown:true).monospacedDigit().multilineTextAlignment(.trailing) }
                            .font(.footnote).task(id:end) {
                                while !Task.isCancelled && deadline.timeIntervalSinceNow>0 {
                                    do { try await Task.sleep(for:.seconds(min(3600,max(0.1,deadline.timeIntervalSinceNow)))) } catch { return }
                                }
                                if !Task.isCancelled { await load() }
                            }
                    }
                    if status.Lifetime != true && products.contains(where: { $0.type == .nonConsumable }) {
                        VStack(alignment:.leading,spacing:6) {
                            if status.Products.contains(where: ProCatalog.permanent.contains) {
                                Text("沙盒测试 · 可分别验证四档买断。正式销售仅展示符合条件的价格。")
                            } else if status.LifetimeProduct != ProCatalog.lifetime {
                                Text(locale.interfaceText("活动开始前付费购买过年卡、季卡或月卡的用户，可享对应买断优惠。"))
                            }
                            Text(locale.interfaceText("买断不会自动取消已有订阅。请在购买后前往「管理 Apple 订阅」关闭续费。"))
                        }.font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(products,id:\.id) { product in
                        Button {
                            guard checkout.begin(.confirm(product.id),owner:status.AppAccountToken) else { return }
                            Task { await purchase(product,token:status.AppAccountToken) }
                        } label: {
                            SubscriptionRow(title:product.type == .nonConsumable ? "Pro Lifetime" : product.displayName, detail:product.description, badge:ProCatalog.badge(product.id)) {
                                if checkout.owner == status.AppAccountToken && (checkout.stage == .confirm(product.id) || checkout.stage == .verify(product.id)) {
                                    ProgressView().controlSize(.small)
                                }
                                Text(product.displayPrice).font(.subheadline.weight(.semibold)).monospacedDigit()
                            }
                        }.disabled(busy || loading || !status.StoreReady)
                    }
                    if checkout.owner == status.AppAccountToken {
                        if let stage=checkout.stage {
                            let title = switch stage {
                            case .confirm: "正在等待 App Store 确认…"
                            case .verify: "正在同步会员权益…"
                            case .restore: "正在恢复购买…"
                            }
                            VStack(alignment:.leading,spacing:5) {
                                Text(locale.interfaceText(title))
                                if checkout.slow {
                                    Text(locale.interfaceText("可以先返回。请勿重复购买，稍后可用「恢复购买」核对结果。")).font(.caption)
                                }
                            }.font(.subheadline).foregroundStyle(.secondary).accessibilityElement(children:.combine)
                        }
                    }
                    if status.Lifetime != true {
                        if loading && products.isEmpty {
                            SubscriptionLoadingRows(ids:ProCatalog.ids.filter(status.Products.contains))
                        } else if let issue {
                            Text(locale.interfaceText(issue)).foregroundStyle(.secondary)
                            if let region {
                                Text(locale.interfaceText("App Store 地区：%@",region)).font(.caption).foregroundStyle(.secondary)
                            }
                            retry
                        } else if !status.StoreReady {
                            Text(locale.interfaceText("订阅暂未开售，已有会员不受影响。")).foregroundStyle(.secondary)
                        }
                    }
                    Button(locale.interfaceText("恢复购买")) {
                        guard checkout.begin(.restore,owner:status.AppAccountToken) else { return }
                        Task {
                            do {
                                if try await StoreDelivery.restorePurchases(account:account) {
                                    checkout.finish("购买记录已同步",refresh:true)
                                    return
                                }
                                try await AppStore.sync()
                                let found = try await StoreDelivery.restorePurchases(account:account)
                                checkout.finish(found ? "购买记录已同步" : "没有找到可恢复的购买记录。",refresh:true)
                            } catch StoreKitError.userCancelled { checkout.finish("操作已取消。") }
                            catch { checkout.finish("未能核验全部购买，请用原 Apple 登录方式重试，或在「提交反馈」附上订单。请勿重复付款。", refresh:true) }
                        }
                    }.disabled(busy || loading)
                }
            } else if loading {
                StationLoading(label:"正在读取权益",inline:true)
            } else if let issue {
                Text(locale.interfaceText(issue)).foregroundStyle(.secondary)
                retry
            }
            Section {
                Link(locale.interfaceText("管理 Apple 订阅"),destination:ReviewLinks.subscriptions)
                LegalLinks()
            } footer:{
                Text(locale.interfaceText(status?.Lifetime == true
                    ? "永久 Pro 无需续费。如有其他自动续订，请前往「管理 Apple 订阅」查看。"
                    : "订阅按所选周期自动续订。你可以在 Apple 账户中管理或取消订阅。"))
            }
        }
        .contentMargins(.top,6,for:.scrollContent)
        .stationGlassList()
        .task(id:contactRequest) {
            guard let id=contactRequest, id==generation, let status else {return}
            let path=status.Lifetime == true ? "commerce/permanent-contact" : "commerce/member-group"
            if let raw=try? await account.post(path), !Task.isCancelled, id==generation {
                contact=try? JSONDecoder().decode(Contact.self,from:raw)
            }
        }
        .modifier(SharkSweep(turn:purchaseTurn))
        .navigationTitle(locale.interfaceText("Pro 会员")).navigationBarTitleDisplayMode(.inline)
        .alert("App Store", isPresented:Binding(get:{ checkout.message != nil && checkout.owner == status?.AppAccountToken },set:{ if !$0 { checkout.dismissMessage() } })) {
            Button(locale.interfaceText("好")) { checkout.dismissMessage() }
        } message: { Text(locale.interfaceText(checkout.message ?? "")) }
        .task(id:[checkout.revision, foregroundRevision]) { await load() }
        .onChange(of:phase) { _, next in
            if next == .background { refreshOnReturn = true }
            if next == .active && refreshOnReturn && !busy {
                refreshOnReturn = false
                foregroundRevision += 1
            }
        }
    }

    private func load() async {
        let request = UUID()
        generation=request; products=[]; loading=true; issue=nil; region=nil
        defer { if generation==request { loading=false } }
        do {
            let path=await StoreDelivery.statusPath()
            let value=try JSONDecoder().decode(MembershipStatus.self,from:try await account.post(path))
            try Task.checkCancellation(); guard generation==request else { return }
            status=value;contact=nil
            let available=value.Lifetime == true ? value.SupportAvailable != false : value.GroupAvailable == true
            contactRequest = available && value.Until > Int64(Date().timeIntervalSince1970) ? request : nil
            if value.Lifetime == true { products=[];return }
            guard value.StoreReady else { products=[]; return }
            var ids=ProCatalog.ids.filter(value.Products.contains)
            if path == "commerce/sandbox-status" {
                ids.insert(contentsOf:value.Products.filter(ProCatalog.permanent.contains),at:0)
            } else if let sku=value.LifetimeProduct,ProCatalog.permanent.contains(sku) { ids.insert(sku,at:0) }
            guard !ids.isEmpty else { products=[]; issue="未取得订阅配置，请重试。"; return }
            var fetched=try await Product.products(for:ids)
            if fetched.isEmpty {
                try await Task.sleep(for:.milliseconds(700))
                fetched=try await Product.products(for:ids)
            }
            try Task.checkCancellation(); guard generation==request else { return }
            products=ids.compactMap { id in fetched.first { $0.id == id && $0.type == (ProCatalog.permanent.contains(id) ? .nonConsumable : .autoRenewable) } }
            let count=products.count
            products.removeAll { !value.matchesPrice($0) }
            if count != products.count {
                issue="部分 App Store 价格正在更新，已暂停对应购买。请稍后刷新。"
            } else if products.isEmpty {
                let country=await Storefront.current?.countryCode
                try Task.checkCancellation(); guard generation==request else { return }
                region=country
                issue="App Store 暂未返回订阅，请稍后重试。"
            }
        } catch {
            guard !Task.isCancelled, generation==request else { return }
            products=[]
            issue="无法读取订阅信息，请检查连接后重试。"
        }
    }
    private func purchase(_ shown:Product,token:UUID) async {
        let product:Product
        do {
            let endpoint=await StoreDelivery.statusPath()
            async let items=Product.products(for:[shown.id])
            let current=try JSONDecoder().decode(MembershipStatus.self,from:try await account.post(endpoint))
            guard current.AppAccountToken==token, current.StoreReady, current.Lifetime != true,
                  current.Products.contains(shown.id) || current.LifetimeProduct==shown.id,
                  let latest=try await items.first(where: { $0.id==shown.id }),
                  latest.price==shown.price, latest.displayPrice==shown.displayPrice,
                  latest.priceFormatStyle.currencyCode==shown.priceFormatStyle.currencyCode,
                  current.matchesPrice(latest) else {
                checkout.finish("价格或购买资格已更新，请核对新价格后重新选择。未发起付款。",refresh:true)
                return
            }
            product=latest
        } catch {
            checkout.finish("暂时无法核对价格，未发起付款。请稍后重试。",refresh:true)
            return
        }
        let lifetime=ProCatalog.permanent.contains(product.id)
        let path=await StoreDelivery.statusPath() == "commerce/sandbox-status" ? "commerce/sandbox-lifetime-checkout" : "commerce/lifetime-checkout"
        func reserve(cancel:Bool) async throws {
            guard lifetime else {return}
            let body=try JSONSerialization.data(withJSONObject:["Token":token.uuidString,"SKU":product.id,"Cancel":cancel])
            _ = try await account.post(path,data:body)
        }
        if lifetime {
            do {
                for await entitlement in StoreKit.Transaction.currentEntitlements {
                    guard case .verified(let owned)=entitlement, ProCatalog.permanent.contains(owned.productID) else {continue}
                    if owned.appAccountToken == token {
                        try await StoreDelivery.receive(entitlement,account:account)
                        checkout.finish("购买记录已同步",refresh:true)
                    } else { checkout.finish("此 Apple 账户已买断，请使用原登录方式并点「恢复购买」。") }
                    return
                }
                try await reserve(cancel:false)
            } catch {
                checkout.finish("活动已结束或暂时无法确认买断资格，请刷新后重试。未发起新付款。",refresh:true)
                return
            }
        }
        do {
            switch try await storePurchase(product,options:[.appAccountToken(token)]) {
            case .success(let result):
                checkout.verifying(product.id)
                do {
                    try await StoreDelivery.receive(result,account:account)
                    purchaseTurn += 1
                    checkout.finish(lifetime ? "永久 Pro 已开通。如有自动续订，请前往「管理 Apple 订阅」关闭续费。" : "权益已到账",refresh:true)
                } catch {
                    checkout.finish("交易尚未确认到账，请稍后恢复购买。请勿重复付款。")
                }
            case .pending: checkout.finish("购买等待 Apple 确认")
            case .userCancelled: try? await reserve(cancel:true); checkout.finish("操作已取消。")
            @unknown default: checkout.finish("请稍后查看购买状态")
            }
        } catch StoreKitError.userCancelled { try? await reserve(cancel:true);checkout.finish("操作已取消。") }
        catch {
            if (try? await StoreDelivery.restorePurchases(account: account, afterCheckout: (token, product.id))) == true {
                purchaseTurn += 1
                    checkout.finish(lifetime ? "永久 Pro 已开通。如有自动续订，请前往「管理 Apple 订阅」关闭续费。" : "权益已到账",refresh:true)
            } else { checkout.finish("未能确认购买结果。请稍后恢复购买，无需重复付款。") }
        }
    }
}

/// Loading and live prices share a baseline, minimum height and Dynamic Type layout.
private struct SubscriptionRow<Price: View>: View {
    @Environment(\.dynamicTypeSize) private var type
    let title: String
    var detail: String?
    var badge: String?
    @ViewBuilder let price: () -> Price
    private var planTitle: some View { Text(title).font(.body.weight(.medium)).foregroundStyle(.primary) }
    @ViewBuilder private var planBadge: some View {
        if let badge { Text(LocalizedStringKey(badge)).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal,7).padding(.vertical,3).background(.secondary.opacity(0.09),in:Capsule()) }
    }
    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:6)) : AnyLayout(HStackLayout(spacing:12))
        layout {
            VStack(alignment:.leading,spacing:5) {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:6) { planTitle; planBadge }.fixedSize()
                    VStack(alignment:.leading,spacing:4) { planTitle; planBadge }
                }
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                } else {
                    Capsule().fill(.primary.opacity(0.07)).frame(width:94,height:4).frame(minHeight:13)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            price()
        }.frame(minHeight:46).padding(.vertical,3)
    }
}

struct SubscriptionLoadingRows: View {
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) private var scene
    let ids: [String]
    private let names = ["月付","季付","年付"]
    var body: some View {
        ForEach(Array(ProCatalog.ids.enumerated()),id:\.element) { index,id in
            if ids.contains(id) {
                SubscriptionRow(title:locale.interfaceText(names[index])) {
                    if reduce || scene != .active { marker(0) }
                    else {
                        marker(0).phaseAnimator([false,true]) { _, bright in marker(bright ? 1 : 0) }
                            animation: { _ in .easeInOut(duration:1.05).delay(Double(index)*0.10) }
                    }
                }
                .accessibilityElement(children:.ignore)
                .accessibilityLabel(Text(locale.interfaceText("正在从 App Store 获取订阅…")))
                .accessibilityHidden(id != ids.first)
                .allowsHitTesting(false)
            }
        }
    }
    private func marker(_ phase:Double)->some View {
        Capsule().fill(.primary.opacity(0.07 + 0.06*phase)).frame(width:43,height:10)
    }
}

private struct DiamondPassRelief:ViewModifier {
    let permanent: Bool
    func body(content:Content)->some View {
        if permanent {
            content
                .foregroundStyle(LinearGradient(colors:[.white,Color(red:0.78,green:0.86,blue:1),.white],startPoint:.top,endPoint:.bottom))
                .shadow(color:.white.opacity(0.65),radius:0.35,y:-0.6)
                .shadow(color:.black,radius:0.55,y:1.6)
                .shadow(color:.black.opacity(0.95),radius:3,y:4)
                .shadow(color:.blue.opacity(0.55),radius:9)
        } else {
            content.foregroundStyle(.white)
        }
    }
}

private struct ProPassCard: View {
    let status: MembershipStatus?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    private func limit(_ n:Int)->String { n < 0 ? locale.interfaceText("无限") : n.formatted(.number.locale(locale)) }
    @Environment(\.dynamicTypeSize) private var type
    @GestureState private var drag = CGSize.zero
    private var permanent: Bool { status?.Lifetime == true }
    private var tiltX:Double { reduceMotion ? 0 : min(1,max(-1,drag.width / 80)) }
    private var tiltY:Double { reduceMotion ? 0 : min(1,max(-1,drag.height / 65)) }

    var body: some View {
        ZStack(alignment:.leading) {
            Color.clear.aspectRatio(1.586,contentMode:.fit)
            cardFace
        }
        .background {
            TimelineView(.animation(minimumInterval:1/30,paused:reduceMotion || phase != .active)) { clock in
                let angle = reduceMotion ? 0 : (clock.date.timeIntervalSinceReferenceDate * 0.30).truncatingRemainder(dividingBy:2 * .pi)
                let seconds = reduceMotion ? 0 : clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:120)
                let tilt = Shader.Argument.float2(Float(tiltX),Float(tiltY))
                let finish = permanent
                    ? ShaderLibrary.membershipDiamond(.boundingRect,.float(Float(seconds)),tilt)
                    : ShaderLibrary.membershipChrome(.boundingRect,.float(Float(angle)),tilt)
                Rectangle().fill(.white).colorEffect(finish)
                    // From Uiverse.io by ElSombrero2 — MIT, Copyright (c) Rakotondrasoa Nirilala.
                    .overlay {
                        GeometryReader { geo in
                            let span = hypot(geo.size.width,geo.size.height)
                            let rotation = reduceMotion ? 0 : clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:5) * 72
                            let gold = Color(red:1,green:0.68,blue:0.16)
                            let glint = Color(red:1,green:0.92,blue:0.62)
                            let colors:[Color] = permanent ? [.clear,gold,glint,gold,.clear] : [.clear,Color(red:1,green:0.6,blue:0.4),.clear]
                            LinearGradient(colors:colors,startPoint:.leading,endPoint:.trailing)
                                .frame(width:span*(permanent ? 0.62 : 0.49),height:span)
                                .rotationEffect(.degrees(rotation))
                                .position(x:geo.size.width/2,y:geo.size.height/2)
                        }.mask { RoundedRectangle(cornerRadius:17).strokeBorder(lineWidth:permanent ? 1.25 : 1.7) }
                    }
            }.accessibilityHidden(true)
        }
        .clipShape(RoundedRectangle(cornerRadius:17,style:.continuous))
        .overlay { RoundedRectangle(cornerRadius:17,style:.continuous).strokeBorder(.white.opacity(0.20),lineWidth:0.7) }
        // Project the shadow and the face in one coordinate space.
        .background(alignment:.bottom) {
            ZStack(alignment:.bottom) {
                Capsule().fill(.black.opacity(0.34))
                    .frame(height:22).padding(.horizontal,20).blur(radius:5)
                    .offset(y:3)
                Capsule().fill(.black.opacity(0.28))
                    .frame(height:13).padding(.horizontal,10).blur(radius:3)
                    .offset(y:1)
            }
        }
        .rotation3DEffect(.degrees(-tiltY * 9),axis:(x:1,y:0,z:0),perspective:0.55)
        .rotation3DEffect(.degrees(tiltX * 12),axis:(x:0,y:1,z:0),perspective:0.55)
        .scaleEffect(1 - 0.055 * max(abs(tiltX),abs(tiltY)))
        .padding(.top,7)
        .padding(.bottom,10)
        .simultaneousGesture(DragGesture(minimumDistance:1).updating($drag) { value,state,_ in
            state = value.translation
        })
        .animation(reduceMotion ? nil : .interactiveSpring(response:0.24,dampingFraction:0.82),value:drag)
        .environment(\.colorScheme,.dark)
    }

    private var cardFace:some View {
        VStack(alignment:.leading,spacing:12) {
            Image("SharkodeWordmark").renderingMode(.template).resizable().scaledToFit()
                .frame(height:22).accessibilityLabel("Sharkode").modifier(DiamondPassRelief(permanent: permanent))
            if status != nil {
                // Reserve the former brand row so the entitlement grid keeps its baseline.
                Color.clear.frame(height:status?.Lifetime == true ? 12 : 22).accessibilityHidden(true)
            }
            if let status {
                let active=status.Until > Int64(Date().timeIntervalSince1970)
                let quotaEnforced = status.QuotaEnforced ?? status.Enforced
                if status.Lifetime == true && active {
                    HStack(spacing:8) {
                        HStack(alignment:.firstTextBaseline,spacing:0) {
                            Text(verbatim:"N").font(.system(size:11,design:.serif).italic().weight(.bold))
                            Text(verbatim:"o").font(.system(size:8,design:.serif).italic().weight(.bold)).baselineOffset(-1.5)
                        }.accessibilityElement(children:.ignore).accessibilityLabel("会员编号")
                        Rectangle().fill(.white.opacity(0.48)).frame(width:0.6,height:11)
                        Text(verbatim:String(format:"%06llu",status.LifetimeNumber ?? 0))
                            .font(.system(size:11,weight:.semibold,design:.monospaced)).tracking(2)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal,10).padding(.vertical,5)
                    .background(.black.opacity(0.45),in:RoundedRectangle(cornerRadius:6))
                    .overlay { RoundedRectangle(cornerRadius:6).strokeBorder(LinearGradient(colors:[.white,.white.opacity(0.12),.white.opacity(0.64)],startPoint:.topLeading,endPoint:.bottomTrailing),lineWidth:0.75) }
                    .shadow(color:.black.opacity(0.65),radius:3,y:2)
                } else {
                    Text(active ? locale.interfaceText("会员到期时间") + " · " + Date(timeIntervalSince1970:Double(status.Until)).formatted(.dateTime.year().month().day().locale(locale)) : " ")
                        .font(.caption).foregroundStyle(.white.opacity(0.78)).accessibilityHidden(!active)
                }
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:type.isAccessibilitySize ? 1 : 2),alignment:.leading,spacing:8) {
                    benefit("每日发送",limit(quotaEnforced ? status.Limits.Daily : -1))
                    benefit("绑定设备",limit(quotaEnforced ? status.Limits.Devices : -1))
                    benefit("AI 任务提醒",locale.interfaceText(!status.requiresPro(.reminders) ? "不限窗口":"Pro 专享"))
                    benefit("文件上传",locale.interfaceText(status.uploadAllowance))
                }
            }
            HStack(alignment:.firstTextBaseline) {
                if let status, status.Until <= Int64(Date().timeIntervalSince1970) {
                    Text(locale.interfaceText("当前为免费版")).font(.caption).foregroundStyle(.white.opacity(0.78))
                }
                Spacer()
                Text(verbatim:permanent ? "Pro Lifetime":"Pro").font(.system(.title2,design:.serif).italic().weight(.semibold)).modifier(DiamondPassRelief(permanent: permanent))
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading).padding(18).foregroundStyle(.white).shadow(color:.black.opacity(0.85),radius:2,y:1)
    }
    private func benefit(_ title:String,_ value:String)->some View {
        HStack(spacing:5) {
            Text(locale.interfaceText(title)).foregroundStyle(.white.opacity(0.72))
            Text(value).fontWeight(.semibold)
        }.font(.caption).accessibilityElement(children:.combine)
    }

}

struct ProBenefitsSheet: View {
    let skydiveRestricted:Bool
    let fullscreenRestricted:Bool
    let groupAvailable:Bool
    let supportAvailable:Bool
    let account:CloudAccount
    @State private var details=false
    @State private var rowsHeight:CGFloat = 0
    @State private var buttonHeight:CGFloat = 0
    private var fittedDetent:PresentationDetent {
        rowsHeight > 0 && buttonHeight > 0 ? .height(rowsHeight + buttonHeight) : .medium
    }

    private func benefit(_ icon:String,_ title:LocalizedStringKey,_ detail:LocalizedStringKey) -> some View {
        HStack(spacing:18) {
            Image(systemName:icon).frame(width:28,height:28).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }.accessibilityElement(children:.combine)
    }

    var body: some View {
        MembershipPages(showing:$details) {
            ScrollView {
                    VStack(alignment:.leading,spacing:18) {
                        if skydiveRestricted {
                            benefit("sparkles","Skydive 实时传音","按住说话，将手机麦克风的声音实时传到 Mac。")
                        }
                        if fullscreenRestricted {
                            benefit("arrow.up.left.and.arrow.down.right","全屏模式","全屏查看电脑画面，使用触摸板手势和悬浮键盘。")
                        }
                        benefit("bell","AI 任务提醒","关注不限数量的窗口，在锁屏查看提问、审批和回复完成提醒。")
                        benefit("paperclip","文件上传","把手机里的文件发到电脑上的对话，不限次数。")
                        benefit("waveform","语音指令","按住说话，确认后发送，不限每日次数。")
                        benefit("desktopcomputer","绑定设备","连接多台 Mac 或 Windows 电脑，不限绑定数量。")
                        if groupAvailable && supportAvailable {
                            benefit("person.2","会员服务","普通 Pro 可加入会员群，永久 Pro 可联系专属客服。")
                        } else if groupAvailable {
                            benefit("person.2","Pro 会员群","普通 Pro 可在会员页查看入群方式。")
                        } else if supportAvailable {
                            benefit("headphones","永久 Pro 专属客服","仅永久 Pro 可在会员页查看专属客服联系方式。")
                        }
                    }.padding(.horizontal,24).padding(.top,44).padding(.bottom,24)
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .onGeometryChange(for:CGFloat.self) { ceil($0.size.height) } action: { rowsHeight=$0 }
            }
            .safeAreaInset(edge:.bottom,spacing:0) {
                Button { details=true } label:{
                    Text("查看 Pro 会员").font(.headline).frame(maxWidth:.infinity).padding(.vertical,14)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.primary)
                .foregroundStyle(Color(uiColor:.systemBackground)).padding(.horizontal,24).padding(.bottom,6)
                .onGeometryChange(for:CGFloat.self) { ceil($0.size.height) } action: { buttonHeight=$0 }
            }
        } detail: { MembershipView(account:account) }
        .presentationDetents(details ? [.fraction(0.93)] : [fittedDetent]).presentationDragIndicator(.visible)
    }
}
