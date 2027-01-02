import Foundation
import CryptoKit
import Security

struct InvalidHostCredential: LocalizedError {
    var errorDescription: String? { "这台 Mac 的绑定凭证未通过验证。请先在手机设备列表删除旧记录，再退出本机并重新扫码。" }
}

enum SecureStore {
    static func read<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        var q = query(key)
        q[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "PulseLink.Account", kSecAttrAccount as String: key]
    }
    static func save<T: Encodable>(_ value: T, _ key: String) throws {
        let q = query(key)
        let v: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(value), kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(q as CFDictionary, v as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(q.merging(v) { _, b in b } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw LinkError("钥匙串写入失败。") }
    }
    #if os(iOS)
    static func removeLibrary(_ root:String) throws {
        let q:[String:Any]=[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:"PulseLink.Account",kSecMatchLimit as String:kSecMatchLimitAll,kSecReturnAttributes as String:true]
        var output:CFTypeRef?
        let status=SecItemCopyMatching(q as CFDictionary,&output)
        guard status != errSecItemNotFound else{return}
        guard status == errSecSuccess,let items=output as? [[String:Any]] else{throw LinkError("无法清理本机凭据。")}
        for item in items {if let key=item[kSecAttrAccount as String] as? String,key==root || key.hasPrefix(root+"/"){try remove(key)}}
    }
    #endif
    static func remove(_ key: String) throws {
        #if os(macOS)
        // Look up the exact stored item before deleting. An absent legacy login
        // must not trigger a broad delete across the two macOS keychain stores.
        var lookup = query(key)
        lookup[kSecReturnPersistentRef as String] = true
        var reference: CFTypeRef?
        let found = SecItemCopyMatching(lookup as CFDictionary, &reference)
        if found == errSecItemNotFound { return }
        guard found == errSecSuccess, let reference else { throw LinkError("无法定位本机凭据（\(found)）。") }
        var deletion = query(key)
        deletion[kSecMatchItemList as String] = [reference]
        let status = SecItemDelete(deletion as CFDictionary)
        #else
        let status = SecItemDelete(query(key) as CFDictionary)
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LinkError("无法清理本机凭据（\(status)）。") }
    }
}
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
// Use the HTTPS origin's clock, never change the system clock.
actor SignalTime {
    static let shared = SignalTime()
    private var samples = [String:(Double,ContinuousClock.Instant)]()
    private let parser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier:"en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT:0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
    func observe(_ key:String, _ header:String) {
        guard let date = parser.date(from:header) else {return}
        samples[key] = (date.timeIntervalSince1970,.now)
    }
    func now(_ key:String) -> Double? {
        guard let (epoch,start) = samples[key] else {return nil}
        let age = start.duration(to:.now)
        guard age < .seconds(300) else {return nil}
        return epoch + Double(age.components.seconds) + Double(age.components.attoseconds)/1e18
    }
}

final class SignalGate {
    private var seen = [UUID:Double]()
    func accept(_ id:UUID, expires:Double, now:Double) -> Bool {
        guard expires.isFinite, now.isFinite, (now...now+60).contains(expires) else {return false}
        if seen.count >= 512 {seen = seen.filter { $0.value >= now }}
        guard seen.count < 8192, seen[id] == nil else {return false}
        seen[id] = expires
        return true
    }
}

struct CloudAccount: Codable {
    let host: String
    let port: UInt16
    let username: String
    let token: String
    var loginMethod: String? = nil
    static let routeClient: String = {
        #if os(macOS)
        let system = "macOS"
        #else
        let system = "iOS"
        #endif
        let info = Bundle.main.infoDictionary
        return [system,info?["CFBundleShortVersionString"] as? String ?? "0",info?["CFBundleVersion"] as? String ?? "0"].joined(separator:"/")
    }()
    static let storage = "login"
    static let service = SharkodeService.activeHost
    private var privateRouteKey:String {
        "relay.route." + Data(SHA256.hash(data:Data((serviceHost+"/"+username).utf8))).base64EncodedString()
    }
    var privateRoute:String { UserDefaults.standard.string(forKey:privateRouteKey) ?? "off" }
    var allowsOfficialVideo:Bool { privateRoute == "off" || privateRoute.hasSuffix("+official") }
    func rememberRoute(_ value:String) {
        guard ["off","auto","first","only","auto+official","first+official"].contains(value),value != privateRoute else {return}
        UserDefaults.standard.set(value,forKey:privateRouteKey)
    }
    var serviceHost: String { SharkodeService.host(host, port: port) }
    static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 24
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private var clockKey:String { "\(serviceHost):\(port)" }
    func signalNow() async -> Double {
        if let now = await SignalTime.shared.now(clockKey) {return now}
        var parts = URLComponents()
        parts.scheme="https"; parts.host=serviceHost; parts.port=Int(port); parts.path="/health"
        if let url=parts.url,
           let (_,response) = try? await Self.client.data(for:URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:2)),
           let http=response as? HTTPURLResponse, http.statusCode==204,
           let date=http.value(forHTTPHeaderField:"Date") {
            await SignalTime.shared.observe(clockKey,date)
        }
        return await SignalTime.shared.now(clockKey) ?? Date().timeIntervalSince1970
    }

    func post(_ path: String, data: Data? = nil, contentType:String = "application/json", timeout:TimeInterval = 18, attachment:Bool = false, privacy:Bool = false, videoRoute:String? = nil, pictureKind:String? = nil, visiblePreview: UUID? = nil) async throws -> Data {
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = serviceHost; parts.port = Int(port); parts.path = "/v1/" + path
        guard let url = parts.url else { throw LinkError("服务器地址无效。") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"; request.httpBody = data
        if path.hasSuffix("/pull") { request.setValue("1", forHTTPHeaderField:"X-Sharkode-Upload-Meter"); request.setValue("1", forHTTPHeaderField:"X-Sharkode-Join") }
        if path.hasPrefix("private-relay/") || path.hasSuffix("/pull") || path.hasSuffix("/call") || path.hasSuffix("/join") || videoRoute != nil {
            request.setValue(Self.routeClient, forHTTPHeaderField:"X-Sharkode-Client")
            #if os(macOS) && canImport(SharkPeer)
            request.setValue("yes", forHTTPHeaderField:"X-Sharkode-Peer")
            #endif
        }
        if let videoRoute {request.setValue(videoRoute,forHTTPHeaderField:"X-Sharkode-Video")}
        if let pictureKind {request.setValue(pictureKind, forHTTPHeaderField:"X-Sharkode-Picture")}
        if let visiblePreview, path.hasPrefix("routes/"), path.hasSuffix("/experience") {
            request.setValue(visiblePreview.uuidString.lowercased(), forHTTPHeaderField:"X-Sharkode-Visible-Preview")
        }
        if privacy { request.setValue("privacy",forHTTPHeaderField:"X-Sharkode-Traffic") }
        if attachment { request.setValue("attachment",forHTTPHeaderField:"X-Sharkode-Traffic") }
        request.setValue("1",forHTTPHeaderField:"X-Sharkode-Meter")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (body, response) = try await Self.client.data(for: request)
        if path.hasSuffix("/call"),let response=response as? HTTPURLResponse,
           let hint=response.value(forHTTPHeaderField:"X-Sharkode-Private") { rememberRoute(hint) }
        if let http=response as? HTTPURLResponse, (200...299).contains(http.statusCode),
           let date=http.value(forHTTPHeaderField:"Date") {
            await SignalTime.shared.observe(clockKey,date)
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200, 202, 204: return body
        case 403 where (try? JSONDecoder().decode([String:String].self, from:body))?["state"] == "account_disabled":
            throw LinkError("账号已停用。如有疑问，请访问 gateway.example.invalid/support/ 联系支持。")
        case 503 where String(decoding: body, as: UTF8.self).contains("email_login_disabled"): throw LinkError("邮箱注册与登录当前不可用，请使用 Apple 继续。")
        case 503 where String(decoding: body, as: UTF8.self).contains("mail_unavailable"): throw LinkError("邮箱验证码暂时无法发送，请稍后再试或使用 Apple 继续。")
        case 422: throw LinkError("验证码无效或已过期，请重新获取。")
        case 402 where path == "enroll/claim": throw LinkError("已达到当前套餐的设备数量上限。请移除一台设备后再绑定。")
        case 409 where path == "enroll/claim": throw LinkError("此配对码已被其他账号领取。请在电脑上重新生成绑定码。")
        case 401 where path == "enroll/claim": throw LinkError("当前账号无法验证，请重新登录后再绑定。")
        case 403 where path == "enroll/claim": throw LinkError("无法授权此绑定请求，请检查账号状态并扫描新的绑定码。")
        case 402 where videoRoute=="relay":
            if let reason=RelayRestriction(rawValue:String(decoding:body,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)){throw reason}
            throw LinkError("暂时无法使用画面中转。")
        case 412: throw LinkError("请更新 Sharkode 后再连接。")
        case 426 where path.hasSuffix("/join"): throw LinkError("请先更新电脑端 Sharkode，即可直接连接。")
        case 426 where attachment: throw LinkError("请更新电脑端后再上传文件。")
        case 402 where path=="commerce/meter": throw RemoteRejection(reason:"Core 和 Canvas 共用的发送次数已用完，请在设置中查看会员与次数。")
        case 402 where path=="commerce/upload-meter": throw RemoteRejection(reason:"今日免费文件上传次数已用完，明天再试或开通 Pro。")
        case 402 where privacy || path=="commerce/privacy-access": throw RemoteRejection(reason:"隐私屏仅限 Pro 会员使用。")
        case 402 where String(decoding: body, as: UTF8.self).contains("pro_feature_required"): throw RemoteRejection(reason: "AI 任务提醒和文件上传为 Pro 会员功能。可在设置中查看 Pro 会员。")
        case 402: throw RemoteRejection(reason:"当前套餐的发送或设备额度已用完。可在设置中查看 Pro 会员。")
        case 403: throw RemoteRejection(reason:"当前账号或电脑没有这项权限，请检查设备绑定和权益。")
        case 409: throw LinkError("用户名已被使用，或配对码已被领取。")
        case 410: throw LinkError("二维码已过期，请扫描电脑上的新码。")
        case 400 where path.hasPrefix("email/") && path != "email/finish": throw LinkError("请检查邮箱地址。")
        case 400 where path.hasPrefix("email/"): throw LinkError("请输入正确的邮箱、六位验证码和至少八位的密码。")
        case 400 where path=="feedback": throw LinkError("请检查反馈内容、图片和联系方式")
        case 413 where path=="feedback": throw LinkError("图片过大或无法读取")
        case 503 where path.hasPrefix("watch/"): throw LinkError("任务推送暂不可用")
        case 400: throw LinkError("用户名需为 3–48 位字母、数字或 . _ @ -，密码至少 8 位。")
        case 401 where path == "apple/finish": throw LinkError("Apple 登录凭证未通过验证，请重新授权。")
        #if os(macOS)
        case 401 where path == "commerce/binding-state" || path == "commerce/unlink" || (path.hasPrefix("devices/") && path.hasSuffix("/pull")): throw InvalidHostCredential()
        #endif
        case 401: throw LinkError("账号或密码无效，或登录已过期。请重新登录。")
        case 504: throw HostDidNotAnswer()
        case 429: throw LinkError("登录过于频繁，请稍后再试。")
        default: throw LinkError("服务器暂时无法处理请求。")
        }
    }
    static func authenticate(server: String, username: String, password: String) async throws -> Self {
        let raw = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URLComponents(string: raw.contains("://") ? raw : "https://" + raw),
              url.scheme == "https", let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.path.isEmpty || url.path == "/", url.query == nil, url.fragment == nil, let port = UInt16(exactly: url.port ?? 443), port > 0 else { throw LinkError("请输入服务器的 HTTPS 域名或 IP 地址。") }
        let session = Self(host: host, port: port, username: username, token: "")
        let body = try await session.post("login", data: JSONEncoder().encode(["username": username, "password": password]))
        guard let token = try JSONDecoder().decode([String:String].self, from: body)["token"], !token.isEmpty else { throw LinkError("登录响应无效。") }
        let canonical = (try? JSONDecoder().decode([String:String].self, from: body))?["username"] ?? username
        return Self(host: host, port: port, username: canonical, token: token)
    }
}

enum RelayRestriction: String, LocalizedError, Identifiable {
    case pro = "relay_pro_required"
    case unavailable = "relay_disabled"
    var id:String { rawValue }
    var errorDescription:String? { "暂时无法直连电脑，请切换网络后重试。" }
}

// The authenticated server marks account joins only on the host pull lane.
// RSA keys are per attempt, in memory. The directory never contains key material.
enum AccountJoin {
    static let invalid = LinkError("无法同步电脑连接信息，请重新选择电脑。")
    static func prefix(_ device:UUID,_ id:UUID)->Data {
        Data((device.uuidString+"/"+id.uuidString+"/").lowercased().utf8)
    }
    static func makeKey() throws -> SecKey {
        let attrs:[CFString:Any] = [kSecAttrKeyType:kSecAttrKeyTypeRSA,kSecAttrKeySizeInBits:2048]
        guard let key=SecKeyCreateRandomKey(attrs as CFDictionary,nil) else {throw invalid}
        return key
    }
    static func request(_ key:SecKey,id:UUID)throws->CloudPacket {
        guard let pub=SecKeyCopyPublicKey(key),let data=SecKeyCopyExternalRepresentation(pub,nil) as Data?,data.count==270 else {throw invalid}
        return CloudPacket(id:id,data:data)
    }
    static func answer(_ request:CloudPacket,device:UUID,secret:Data)throws->CloudPacket {
        let attrs:[CFString:Any] = [kSecAttrKeyType:kSecAttrKeyTypeRSA,kSecAttrKeyClass:kSecAttrKeyClassPublic,kSecAttrKeySizeInBits:2048]
        guard request.accountJoin==true,request.data.count==270,secret.count==32,
              let pub=SecKeyCreateWithData(request.data as CFData,attrs as CFDictionary,nil),SecKeyGetBlockSize(pub)==256,
              let data=SecKeyCreateEncryptedData(pub,.rsaEncryptionOAEPSHA256,(prefix(device,request.id)+secret) as CFData,nil) as Data? else {throw invalid}
        return CloudPacket(id:request.id,data:data)
    }
    static func recover(_ reply:CloudPacket,key:SecKey,device:UUID,id:UUID)throws->Data {
        let start=prefix(device,id)
        guard reply.id==id,reply.data.count==256,
              let plain=SecKeyCreateDecryptedData(key,.rsaEncryptionOAEPSHA256,reply.data as CFData,nil) as Data?,
              plain.count==start.count+32,plain.starts(with:start) else {throw invalid}
        return Data(plain.suffix(32))
    }
    static func connect(_ account:CloudAccount,device:UUID) async throws -> Pairing {
        let id=UUID(),key=try makeKey()
        let req=try request(key,id:id)
        let raw=try await account.post("devices/"+device.uuidString.lowercased()+"/join",data:JSONEncoder().encode(req))
        let secret=try recover(JSONDecoder().decode(CloudPacket.self,from:raw),key:key,device:device,id:id)
        var pair=Pairing(host:account.serviceHost,port:account.port,secret:secret)
        pair.device=device
        return pair
    }
}

struct CloudPacket: Codable {
    var accountJoin:Bool? = nil
    var relayDenied: String?
    let id: UUID
    let data: Data
    static func seal<T: Encodable>(_ value: T, id: UUID, pairing: Pairing, direction: String) throws -> Self {
        return try sealBytes(JSONEncoder().encode(value), id: id, pairing: pairing, direction: direction)
    }
    static func sealBytes(_ bytes: Data, id: UUID, pairing: Pairing, direction: String) throws -> Self {
        guard let device = pairing.device else { throw LinkError("需要使用账号设备绑定码。") }
        let aad = Data("\(device.uuidString.lowercased())/\(id.uuidString.lowercased())/\(direction)".utf8)
        let sealed = try AES.GCM.seal(bytes, using: SymmetricKey(data: pairing.secret), authenticating: aad)
        return Self(id: id, data: sealed.combined!)
    }
    func open<T: Decodable>(_ type: T.Type, pairing: Pairing, direction: String) throws -> T {
        try JSONDecoder().decode(type, from: openBytes(pairing: pairing, direction: direction))
    }
    func openBytes(pairing: Pairing, direction: String) throws -> Data {
        guard let device = pairing.device else { throw LinkError("需要使用账号设备绑定码。") }
        let aad = Data("\(device.uuidString.lowercased())/\(id.uuidString.lowercased())/\(direction)".utf8)
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: pairing.secret), authenticating: aad)
    }
}
struct CloudCall: Codable {
    let request: Request
    let expires: Double
    var relayAfter: UUID?
    var relayQuality: String?
    var stillDigest: Data?

    func compactStill(_ reply:Reply)->Reply {
        guard let digest=stillDigest, digest.count==32 else{return reply}
        switch request {
        case .screen, .window: break
        default: return reply
        }
        guard case .state(var state)=reply, let jpeg=state.frame?.jpeg, !jpeg.isEmpty,
              Data(SHA256.hash(data:jpeg))==digest else{return reply}
        state.frame?.jpeg=Data()
        return .state(state)
    }
}

// A pull client can acknowledge the exact frame queued to its decoder.
// If the encoder restarted or the GOP changed, keep the full prefix.
func relayDelta(_ reply: Reply, after id: UUID?) -> Reply {
    guard let id, case .state(var state) = reply, state.frame?.avcPayload != nil,
          let prefix = state.motionFrames,
          let index = prefix.lastIndex(where: { $0.id == id && $0.avcPayload != nil }) else {return reply}
    state.motionFrames = Array(prefix.dropFirst(index + 1))
    state.deltaVideo = true
    return .state(state)
}

struct VoiceReceiptMissing:Error {}

enum RelayIdlePolicy {
    static func seconds(idle: Double, still: Bool) -> Double? {
        if idle >= 900 { return nil }
        if idle >= 300 && still { return 4 }
        return idle >= 120 ? 2 : 0
    }
}

#if os(iOS)
import Combine

// Scoped to the foreground viewer. Only a relay producer can enter standby.
@MainActor final class RelayIdle: ObservableObject {
    static let shared = RelayIdle()
    struct Slow: Error {}
    @Published private(set) var paused = false
    private var last = ProcessInfo.processInfo.systemUptime
    private var reported = -Double.infinity
    private var delivered = -Double.infinity
    private var stream: UUID?
    private var target: Pairing?
    var age: Double { ProcessInfo.processInfo.systemUptime - last }
    func reset() {
        stream=nil; target=nil; paused=false
        last=ProcessInfo.processInfo.systemUptime
        delivered = -Double.infinity
        reported = -Double.infinity
    }
    func touch() {
        last=ProcessInfo.processInfo.systemUptime
        if paused {paused=false}
        guard last-delivered < 16, last-reported >= 5, let p=target, let id=p.device,
              let account=try? CloudTransport.account(p) else {return}
        reported=last
        let path="routes/"+id.uuidString.lowercased()+"/"+UUID().uuidString.lowercased()+"/interaction"
        Task { _ = try? await account.post(path,timeout:3) }
    }
    func begin(_ p:Pairing)->UUID {
        let token=UUID()
        stream=token; target=p
        return token
    }
    func end(_ token:UUID) {
        guard stream==token else{return}
        stream=nil;target=nil;paused=false
    }
    func frame() throws {
        try Task.checkCancellation()
        delivered=ProcessInfo.processInfo.systemUptime
        if age >= 120 {throw Slow()}
    }
    func conserve(_ p:Pairing,window:String?,token:UUID,yield:(Snapshot)->Void) async throws {
        var previous:Data?
        while age>=120 {
            try Task.checkCancellation()
            guard stream==token else {throw CancellationError()}
            if age>=900 {
                if !paused {paused=true}
                try await Task.sleep(for:.milliseconds(150))
                continue
            }
            var state=try await CloudTransport.exchange(window.map(Request.window) ?? .screen,pairing:p,using:CloudTransport.account(p),previousStill:previous)
            if let previous,state.frame?.jpeg.isEmpty==true,state.frame?.avcPayload==nil {state.frame?.jpeg=previous}
            try Task.checkCancellation()
            guard stream==token else {throw CancellationError()}
            guard let image=state.frame?.jpeg,!image.isEmpty else {throw LinkError("电脑暂未返回画面。")}
            delivered=ProcessInfo.processInfo.systemUptime
            yield(state)
            let interval=RelayIdlePolicy.seconds(idle:age,still:previous==image) ?? 0
            previous=image
            let until=delivered+interval
            while age>=120 && age<900 && ProcessInfo.processInfo.systemUptime<until {
                try await Task.sleep(for:.milliseconds(100))
            }
        }
    }
}
#endif

enum CloudTransport {
    static func account(_ pairing: Pairing) throws -> CloudAccount {
        guard let account = SecureStore.read(CloudAccount.self, CloudAccount.storage), account.serviceHost.lowercased() == pairing.serviceHost.lowercased(), account.port == pairing.port else { throw LinkError("请先登录配对码对应的服务器。") }
        return account
    }
    static func exchange(_ request: Request, pairing: Pairing) async throws -> Snapshot {
        return try await exchange(request, pairing: pairing, using: account(pairing))
    }
    static func exchange(_ request: Request, pairing: Pairing, using account: CloudAccount, timeout: TimeInterval? = nil, previousStill:Data?=nil) async throws -> Snapshot {
        guard let device = pairing.device else { throw LinkError("旧局域网绑定已停用，请扫描电脑上的账号绑定码。") }
        let videoRoute:String?
        var pictureKind:String?
        switch request {
        case .peerLease:videoRoute="direct"
        case .openPreview:videoRoute="relay";pictureKind="open"
        case .screen,.window,.readingWindow:videoRoute="relay";pictureKind="still"
        case .videoWindow,.detailedWindow:videoRoute="relay";pictureKind="pull"
        default:videoRoute=nil
        }
        if videoRoute == "relay" && !account.allowsOfficialVideo {throw LinkError("私有节点未连通，已关闭官方画面中转。")}
        let call = CloudCall(request: request, expires: (await account.signalNow()) + 15, stillDigest:previousStill.map{Data(SHA256.hash(data:$0))})
        let packet = try CloudPacket.seal(call, id: UUID(), pairing: pairing, direction: "call")
        let privacy:Bool
        if case .privacyScreen(_, _, let mode) = request {privacy = mode != "off"} else {privacy=false}
        let isAttachment:Bool
        if case .attachment = request {isAttachment=true} else {isAttachment=false}
        let isText:Bool
        if case .control(let action)=request, case .type=action.gesture {isText=true} else {isText=false}
        #if canImport(SharkPeer)
        if (isText || isAttachment || request.isDirectRead),
           let value=try await DirectRequests.exchange(request,pairing:pairing,device:device) {return value}
        #endif
        let data:Data
        do { data = try await account.post("devices/\(device.uuidString.lowercased())/call", data: JSONEncoder().encode(packet),timeout:timeout ?? (isText ? 9 : 18),attachment:isAttachment,privacy:privacy,videoRoute:videoRoute,pictureKind:pictureKind) }
        catch let e as URLError where isText && [.timedOut,.networkConnectionLost,.notConnectedToInternet].contains(e.code) {throw VoiceReceiptMissing()}
        catch is HostDidNotAnswer where isText {throw VoiceReceiptMissing()}
        let answer = try JSONDecoder().decode(CloudPacket.self, from: data)
        guard answer.id == packet.id else { throw LinkError("回执与请求不匹配。") }
        switch try answer.open(Reply.self, pairing: pairing, direction: "reply") {
        case .state(let state): return state
        case .rejected(let message): throw RemoteRejection(reason: message)
        }
    }
    static func frames(_ pairing: Pairing, window: String?, knownHost:Snapshot?=nil, reading: @escaping @MainActor @Sendable () -> (active: Bool, burst: Bool, video: Bool) = { (false, false, false) }) -> AsyncThrowingStream<Snapshot, Error> {
        #if canImport(SharkPeer)
        return RoutedPreview.frames(pairing,window:window,knownHost:knownHost,reading:reading)
        #else
        return relayFrames(pairing,window:window,reading:reading)
        #endif
    }
    private static func previewRead(_ request:Request,pairing:Pairing) async throws -> Snapshot {
        for retry in 0..<5 {
            try Task.checkCancellation()
            do { return try await exchange(request,pairing:pairing) }
            catch let problem as RemoteRejection where problem.isPreviewTransient && retry<4 {
                try await Task.sleep(for:.milliseconds(30*(retry+1)))
            }
        }
        throw LinkError("正在刷新画面。")
    }
    static func relayFrames(_ pairing:Pairing, window:String?, reading:@escaping @MainActor @Sendable () -> (active:Bool,burst:Bool,video:Bool)) -> AsyncThrowingStream<Snapshot,Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            let task = Task {
                do {
                    var cursor = 0.0
                    var lastSharp = Date()
                    var retryMotionAfter = Date.distantPast
                    var displayVideo=false
                    var hasInitialFrame = false
                    var liveCapable = false
                    var retryLiveAfter = Date.distantPast
                    while !Task.isCancelled {
                        let videoTarget=window ?? (displayVideo ? "$main-display":nil)
                        if let window=videoTarget, liveCapable, Date() >= retryLiveAfter, await reading().video {
                            do {
                                let session = UUID()
                                _ = try await exchange(.openPreview(window, session, quality: RemoteQuality.selected.wire, localPointer:true), pairing: pairing)
                                let viewer = try await PreviewViewer(account: account(pairing), pairing: pairing, session: session)
                                try await viewer.consume { state in
                                    stream.yield(state)
                                    if state.frame?.avcPayload != nil, await !reading().video { throw LinkError("正在恢复图片预览。") }
                                }
                            } catch { try Task.checkCancellation() }
                            retryLiveAfter = Date().addingTimeInterval(20)
                            cursor = 0
                        }
                        let moving = await reading()
                        if hasInitialFrame, moving.video || (moving.active && moving.burst), let window, Date() >= retryMotionAfter {
                            do {
                                let request: Request = moving.video ? .videoWindow(window, cursor) : .readingWindow(window, cursor)
                                let state = try await previewRead(request,pairing:pairing)
                                if state.unchanged == true {
                                    if !moving.active && Date().timeIntervalSince(lastSharp) >= 2.8 {
                                        let still = try await previewRead(.window(window),pairing:pairing)
                                        cursor = max(cursor, still.frame?.sampledAt ?? 0)
                                        stream.yield(still)
                                        lastSharp = Date()
                                    }
                                    continue
                                }
                                lastSharp = .distantPast
                                cursor = state.frame?.sampledAt ?? 0
                                stream.yield(state)
                                continue
                            } catch {
                                try Task.checkCancellation()
                                retryMotionAfter = Date().addingTimeInterval(2)
                            }
                        }
                        let state = try await previewRead(window.map(Request.window) ?? .screen,pairing:pairing)
                        hasInitialFrame = state.frame != nil
                        displayVideo=state.displayVideo==true
                        liveCapable = state.supportsLivePreview == true
                        cursor = 0
                        stream.yield(state)
                        if !moving.active && !(liveCapable && moving.video && Date() >= retryLiveAfter && (window != nil || displayVideo)) { try await Task.sleep(for: .milliseconds(65)) }
                    }
                    stream.finish()
                } catch { stream.finish(throwing: error) }
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor enum HostVideoPath {
    static var last = ""
    static var seen = Date.distantPast
    static func record(_ path:String) { last=path; seen=Date() }
    static var recent:String { Date().timeIntervalSince(seen)<15 ? last : "尚未观察到画面传输" }
}

// Both cloud listeners and direct RPC share one in-flight gate per pairing.
// Only original Canvas messages consume the same send allowance as Core.
@MainActor
final class CanvasSendMeter {
    private var busy = Set<UUID>()
    func run(_ call: ChatCall, measure: (UUID,String) async throws -> Void,
             handle: (Request) async -> Reply) async -> Reply {
        guard call.op == .send else { return await handle(.chat(call)) }
        guard busy.insert(call.id).inserted else { return .rejected("正在发送这条消息，请稍候。") }
        defer { busy.remove(call.id) }
        let lookup = ChatCall(op: .receipt, thread: call.thread, session: call.session, id: call.id)
        let prior = await handle(.chat(lookup))
        switch prior {
        case .rejected: return prior
        case .state(let state):
            if let r = state.agentPage?.receipt, r != "unknown" { return prior }
        }
        // Never accept a phone-provided Core meter key for a new Canvas send.
        let action = UUID()
        do {
            try await measure(action,"reserve")
        } catch let rejection as RemoteRejection {
            return .rejected(rejection.reason)
        } catch {
            // The reservation might have reached the gateway before the response was lost.
            try? await measure(action,"release")
            return .rejected("暂时无法核实发送次数，消息未发送。")
        }
        guard !Task.isCancelled else {
            try? await measure(action,"release")
            return .rejected("共享已结束，消息未发送。")
        }
        let result = await handle(.chat(call))
        let accepted: Bool
        if case .state(let state) = result { accepted = state.agentPage?.receipt == "accepted" }
        else { accepted = false }
        // A failed accounting response must never trigger another desktop send.
        for _ in 0..<2 {
            do { try await measure(action,accepted ? "commit" : "release"); break }
            catch { continue }
        }
        return result
    }
}

@MainActor
enum CloudDevice {
    static func serve(pairing: Pairing, device: UUID, account: CloudAccount, releaseInput:@escaping @MainActor ()->Void = {},
                      pauseVideo: @escaping @MainActor () -> Void = {},
                      prepareDisplays: @escaping @MainActor () -> Void = {},
                      expired: @MainActor () -> Void, handle: @escaping @MainActor (Request) async -> Reply, status: (String) -> Void) async {
        let publisher = PreviewPublisher()
        let peer = HostPeerSession()
        peer.releaseInput=releaseInput
        #if canImport(SharkPeer) && os(macOS)
        peer.prepareDisplays=prepareDisplays
        peer.pauseVideo=pauseVideo
        #endif
        defer { publisher.stop(); peer.stop() }
        let gate = SignalGate()
        let canvasMeter = CanvasSendMeter()
        async let frames: Void = listen(pairing: pairing, device: device, account: account, publisher: publisher, peer:peer, gate:gate, canvasMeter:canvasMeter, expired:expired, handle: handle, status: status)
        await listen(pairing: pairing, device: device, account: account, publisher: publisher, peer:peer, gate:gate, canvasMeter:canvasMeter, expired:expired, handle: handle, status: status)
        await frames
    }
    private static func listen(pairing: Pairing, device: UUID, account: CloudAccount, publisher: PreviewPublisher, peer:HostPeerSession, gate:SignalGate, canvasMeter:CanvasSendMeter,
                               expired: @MainActor () -> Void, handle: @escaping @MainActor (Request) async -> Reply, status: (String) -> Void) async {
        @MainActor func execute(_ req:Request) async throws -> Reply {
            if case .chat(let call) = req, call.op == .send {
                return await canvasMeter.run(call, measure: { id, phase in
                    let data = try JSONEncoder().encode(["Device":device.uuidString,"Action":id.uuidString,"Phase":phase])
                    // Keep settlement independent of a viewer disconnecting during delivery.
                    try await Task {
                        _ = try await account.post("commerce/meter",data:data,timeout:4)
                    }.value
                }, handle:handle)
            }
            if case .control(let action) = req, case .type = action.gesture,
               account.token.split(separator:":").dropFirst(2).first?.hasPrefix("dev.") == true {
                func measure(_ phase:String) async throws {
                    _ = try await account.post("commerce/meter",data:JSONEncoder().encode(["Device":device.uuidString,"Action":action.id.uuidString,"Phase":phase]))
                }
                let refusal: RemoteRejection?
                do {
                    try await measure("reserve")
                    refusal = nil
                } catch let error as RemoteRejection {
                    refusal = error
                }
                if let refusal {
                    return .rejected(refusal.localizedDescription)
                } else {
                    let outcome = await handle(req)
                    switch outcome {
                    case .state: try await measure("commit")
                    case .rejected: try await measure("release")
                    }
                    return outcome
                }
            } else { return await handle(req) }
        }
        let path = "devices/" + device.uuidString.lowercased()
        var pullFailures=0
        while !Task.isCancelled {
            do {
                let raw:Data
                do {
                    raw = try await account.post(path + "/pull")
                    pullFailures=0
                } catch let error as URLError where [.networkConnectionLost,.timedOut,.cannotConnectToHost,.notConnectedToInternet].contains(error.code) {
                    guard !Task.isCancelled else {return}
                    status(error.localizedDescription)
                    let delay=[250,1000,2000][pullFailures]
                    pullFailures=min(2,pullFailures+1)
                    try await Task.sleep(for:.milliseconds(delay))
                    continue
                }
                try Task.checkCancellation()
                status("手机可连接")
                guard !raw.isEmpty else { continue }
                let packet = try JSONDecoder().decode(CloudPacket.self, from: raw)
                if packet.accountJoin == true {
                    let wrapped=try AccountJoin.answer(packet,device:device,secret:pairing.secret)
                    try Task.checkCancellation()
                    _ = try await account.post(path+"/reply",data:JSONEncoder().encode(wrapped))
                    continue
                }
                let call = try packet.open(CloudCall.self, pairing: pairing, direction: "call")
                let now = await account.signalNow()
                let reply: Reply
                if !gate.accept(packet.id,expires:call.expires,now:now) {
                    reply = .rejected("请求已过期或重复，请检查手机和电脑的自动时间设置后重试。")
                } else if let denied=packet.relayDenied, RelayRestriction(rawValue:denied) != nil, call.request.isRelayPicture {
                    reply = .rejected("当前无法使用画面中转，请切换网络后重试直连。")
                } else if case .peerOffer(let id,let offer) = call.request, case .state(var s) = await handle(.status) {
                    do {
                        #if os(macOS)
                        s.systemAudio=true
                        s.remoteMicrophone=true // Capability only. Each press requires live host consent.
                        #endif
                        s.backgroundHold=true
                        s.independentInput=true;s.peerPointer=true;s.deltaVideo=true; s.directRPC=true;s.companionPreview=true
                        s.peerAnswer = try await peer.answer(id,offer,server:account.serviceHost,account:account,device:device) { req in
                            do { return try await execute(req) }
                            catch { return .rejected("未能确认执行结果，请查看电脑后再试。") }
                        };reply = .state(s) }
                    catch {reply = .rejected("直连暂不可用。")}
                 } else if case .peerCandidates(let id,let update) = call.request {
                    if let batch=peer.candidates(id,update), case .state(var s)=await handle(.status) {
                        s.peerUpdates=batch
                        reply = .state(s)
                    } else { reply = .rejected("直连协商已结束。") }
                } else if case .peerLease(let id) = call.request {
                    let status=await handle(.status)
                    if case .state=status, peer.renew(id) {reply=status}
                    else {reply = .rejected("直连已结束。")}
                } else if case .openPreview(let window, let session, let quality, let localPointer) = call.request {
                    let ready = await handle(.status)
                    if case .state = ready {
                        try publisher.start(window: window, localPointer:localPointer == true, quality:RemoteQuality(rawValue:quality ?? "") ?? .auto, session: session, pairing: pairing, account: account, handle: handle)
                    }
                    reply = ready
                } else if case .videoWindow = call.request {
                    // Only requests from the cloud pull queue are relayed. Peer RPC also uses execute().
                    let mode = call.relayQuality.flatMap(RemoteQuality.init(rawValue:))
                    let captured = await PeerCapture.$quality.withValue(mode ?? .auto) {
                        await PeerCapture.$compactVideo.withValue(mode?.compact(metered:true) ?? false) {
                            await PeerCapture.$relayBitrate.withValue(mode == .auto ? 1_050_000 : 1_200_000) {
                                await handle(call.request)
                            }
                        }
                    }
                    reply = relayDelta(captured, after:call.relayAfter)
                } else { reply = try await execute(call.request) }
                try Task.checkCancellation()
                let answer = try CloudPacket.seal(call.compactStill(reply), id: packet.id, pairing: pairing, direction: "reply")
                _ = try await account.post(path + "/reply", data: JSONEncoder().encode(answer))
                switch call.request {
                case .videoWindow, .screen, .window, .detailedWindow:
                    if case .state(let state)=reply, state.frame != nil { HostVideoPath.record("服务器中继") }
                default: break
                }
            } catch is InvalidHostCredential {
                if !Task.isCancelled { expired() }
                return
            } catch {
                guard !Task.isCancelled else { return }
                status(error.localizedDescription)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

struct RemoteRejection: LocalizedError {
    var isPreviewTransient: Bool {
        ["正在刷新画面。", "窗口发生变化，请等待下一帧。", "窗口暂未响应，可选择整屏视图。", "窗口绘制超时，可选择整屏视图。"].contains(reason)
    }
    let reason: String
    var errorDescription: String? { reason }
}


struct HostDidNotAnswer: LocalizedError {
    var errorDescription: String? { "电脑未接听。请确认双方使用同一个账号，且电脑已开启共享。" }
}

private extension Request {
    var isRelayPicture:Bool {
        switch self {
        case .screen,.window,.readingWindow,.detailedWindow,.videoWindow,.openPreview:return true
        default:return false
        }
    }
}
