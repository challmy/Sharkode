import SwiftUI
import AuthenticationServices
import CryptoKit
import OSLog

@MainActor
private final class AppleAuthorization: NSObject, ObservableObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    enum Phase { case idle, challenge, system, exchange }
    @Published var phase: Phase = .idle
    @Published var note = ""
    private let log = Logger(subsystem:"org.example.community.mobile",category:"AppleLogin")
    private var task: Task<Void,Never>?
    private var controller: ASAuthorizationController?
    private var window: UIWindow?
    private var complete: ((String,String) -> Void)?

    func start(account:CloudAccount, done:@escaping (CloudAccount)->Void) {
        guard phase == .idle else { return }
        guard let anchor = UIApplication.shared.connectedScenes.compactMap({$0 as? UIWindowScene})
            .first(where:{$0.activationState == .foregroundActive})?.keyWindow else { note = "请返回 Sharkode 再试一次。"; return }
        window = anchor
        phase = .challenge; note = ""
        task = Task {
            do {
                let bytes = try await account.post("apple/challenge",timeout:8)
                try Task.checkCancellation()
                guard let nonce = try JSONDecoder().decode([String:String].self,from:bytes)["nonce"], !nonce.isEmpty else { throw LinkError("登录响应无效。") }
                let request = ASAuthorizationAppleIDProvider().createRequest()
                request.nonce = SHA256.hash(data:Data(nonce.utf8)).map{String(format:"%02x",$0)}.joined()
                let c = ASAuthorizationController(authorizationRequests:[request])
                controller=c; c.delegate=self; c.presentationContextProvider=self
                complete = { [weak self] token,code in self?.exchange(nonce:nonce,token:token,code:code,account:account,done:done) }
                phase = .system; c.performRequests()
            } catch { if !Task.isCancelled { failure(error,"无法连接 Sharkode。请检查网络后重试。") } }
        }
    }
    func presentationAnchor(for controller:ASAuthorizationController)->ASPresentationAnchor { window ?? UIWindow() }
    func authorizationController(controller:ASAuthorizationController,didCompleteWithAuthorization auth:ASAuthorization) {
        guard self.controller === controller else { return }
        guard let cred=auth.credential as? ASAuthorizationAppleIDCredential, let data=cred.identityToken,
              let token=String(data:data,encoding:.utf8), !token.isEmpty else {
            failure(LinkError("Apple 未返回身份凭证。"),"Apple 未返回身份凭证。");return
        }
        let callback = complete; complete = nil
        guard let bytes=cred.authorizationCode, let code=String(data:bytes,encoding:.utf8),!code.isEmpty else {failure(LinkError("Apple 未返回身份凭证。"),"Apple 未返回身份凭证。");return};callback?(token,code)
    }
    func authorizationController(controller:ASAuthorizationController,didCompleteWithError error:Error) {
        guard self.controller === controller else { return }
        if (error as? ASAuthorizationError)?.code == .canceled { reset();return }
        failure(error,"Apple 未完成授权。请检查系统 Apple 账户或网络后重试。")
    }
    private func exchange(nonce:String,token:String,code:String,account:CloudAccount,done:@escaping (CloudAccount)->Void) {
        phase = .exchange
        task = Task {
            do {
                let data = try await account.post("apple/finish",data:JSONEncoder().encode(["nonce":nonce,"identityToken":token,"authorizationCode":code]),timeout:15)
                try Task.checkCancellation()
                let reply = try JSONDecoder().decode([String:String].self,from:data)
                guard let name=reply["username"], let key=reply["token"], !key.isEmpty else { throw LinkError("登录响应无效。") }
                let user=CloudAccount(host:account.host,port:account.port,username:name,token:key,loginMethod:"apple")
                do { try SecureStore.save(user,CloudAccount.storage) }
                catch { failure(error,"钥匙串写入失败。");return }
                reset(); done(user)
            } catch {
                if !Task.isCancelled { failure(error, error is URLError ? "Apple 已授权，未连上 Sharkode。请重试。" : ((error as? LocalizedError)?.errorDescription ?? "登录响应无效。")) }
            }
        }
    }
    private func failure(_ error:Error,_ message:String) {
        let e = error as NSError
        log.error("Stage \(String(describing:self.phase),privacy:.public) failed: \(e.domain,privacy:.public) \(e.code,privacy:.public)")
        note=message; reset()
    }
    private func reset(){phase = .idle; complete=nil;controller=nil;window=nil;task=nil}
    func stop(){task?.cancel();let c=controller;reset();c?.cancel()}
}

struct AppleAccountButton: View {
    @Environment(\.locale) private var locale
    @StateObject private var flow = AppleAuthorization()
    var current: CloudAccount? = nil
    var done:(CloudAccount)->Void
    private var status:String {
        switch flow.phase {
        case .idle: return flow.note
        case .challenge: return "正在连接 Sharkode…"
        case .system: return "正在等待 Apple 授权…"
        case .exchange: return "Apple 已授权，正在登录 Sharkode…"
        }
    }
    var body:some View {
        Button {
            flow.start(account:current ?? CloudAccount(host:CloudAccount.service,port:443,username:"",token:""),done:done)
        } label:{
            LoginMethodLabel(method:.apple)
                .background(Color.primary)
                .overlay(alignment:.trailing) {
                    if flow.phase == .challenge || flow.phase == .exchange {
                        ProgressView().controlSize(.small).tint(Station.onInk).padding(.trailing,14).accessibilityHidden(true)
                    }
                }.clipShape(RoundedRectangle(cornerRadius:12,style:.continuous))
                .contentShape(Rectangle())
        }.buttonStyle(LoginMethodPress(method:.apple)).disabled(flow.phase != .idle)
         .accessibilityLabel(locale.interfaceText("使用 Apple 继续")).accessibilityIdentifier("continue-with-apple")
         .accessibilityValue(flow.phase == .idle ? "" : locale.interfaceText(status))
         .loginError($flow.note)
         .onDisappear{flow.stop()}
    }
}

// The two labels measure the same translated strings so their columns stay aligned
// even when one language has a much longer title for only one of the methods.
struct LoginMethodLabel:View {
    enum Method {case apple,email}
    let method:Method
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo:.body) private var scaledSize:CGFloat = 17
    private var title:String {locale.interfaceText(method == .apple ? "使用 Apple 继续" : "使用邮箱继续")}
    var body:some View {
        let unit = min(scaledSize / 17,1.8)
        HStack(spacing:10*unit) {
            Color.clear.frame(width:22*unit,height:24*unit).overlay {
                if method == .apple {
                    // Keep the complete Apple-supplied image. Its mark sits slightly above the center of the file.
                    // The source is white on opaque black. Mask by brightness, not its solid alpha channel.
                    Station.onInk
                        .frame(width:48*unit,height:48*unit)
                        .mask {
                            Image("AppleLoginMark").renderingMode(.original).resizable().scaledToFit()
                                .luminanceToAlpha()
                        }
                        .offset(y:2.4*unit)
                } else {
                    RoundedEnvelopeMark().frame(width:18*unit,height:14*unit)
                }
            }
            ZStack(alignment:.center) {
                Text(locale.interfaceText("使用 Apple 继续")).hidden()
                Text(locale.interfaceText("使用邮箱继续")).hidden()
                Text(title)
            }.font(.system(size:17*unit,weight:.medium)).lineLimit(1).minimumScaleFactor(0.82)
        }.foregroundStyle(method == .apple ? Station.onInk : Color.primary)
         .frame(maxWidth:.infinity,minHeight:max(44,30*unit))
         .accessibilityHidden(true)
    }
}
private struct RoundedEnvelopeMark:View {
    var body:some View {
        GeometryReader { proxy in
            let w=proxy.size.width,h=proxy.size.height
            ZStack {
                RoundedRectangle(cornerRadius:h*0.26,style:.continuous)
                Path { p in
                    p.move(to:CGPoint(x:w*0.12,y:h*0.25))
                    p.addLine(to:CGPoint(x:w*0.43,y:h*0.55))
                    p.addQuadCurve(to:CGPoint(x:w*0.57,y:h*0.55),control:CGPoint(x:w*0.5,y:h*0.63))
                    p.addLine(to:CGPoint(x:w*0.88,y:h*0.25))
                }.stroke(style:StrokeStyle(lineWidth:h*0.10,lineCap:.round,lineJoin:.round)).blendMode(.destinationOut)
            }.compositingGroup()
        }
    }
}

// Keep the hit area and both text centers fixed. Paint the entire surface, including the Apple artwork.
struct LoginMethodPress:ButtonStyle {
    let method: LoginMethodLabel.Method
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage("stationHaptics") private var haptics = true

    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius:12, style:.continuous)
        let wash = method == .apple ? Color.white : Color.black
        configuration.label
            .overlay { shape.fill(wash.opacity(down ? (method == .apple ? 0.21 : 0.13) : 0)).allowsHitTesting(false) }
            .scaleEffect(down && !reduced ? 0.975 : 1)
            .animation(down || reduced ? nil : .easeOut(duration:0.16),value:down)
            .contentShape(Rectangle())
            .sensoryFeedback(.impact(weight:.light),trigger:down){ _,pressed in pressed && haptics }
    }
}

// Compact secondary actions retain their quieter feedback.
struct LoginButtonPress:ButtonStyle {
    func makeBody(configuration:Configuration)->some View {
        configuration.label.compositingGroup().opacity(configuration.isPressed ? 0.94 : 1)
    }
}

private struct LoginErrorAlert:ViewModifier {
    @Environment(\.locale) private var locale
    @Binding var message:String
    func body(content:Content)->some View {
        content.alert(locale.interfaceText("未能完成登录"),isPresented:Binding(
            get:{!message.isEmpty},set:{if !$0 {message=""}})) {
                Button(locale.interfaceText("知道了"),role:.cancel){message=""}
            } message:{Text(locale.interfaceText(message))}
    }
}
extension View {
    func loginError(_ message:Binding<String>)->some View {modifier(LoginErrorAlert(message:message))}
}
