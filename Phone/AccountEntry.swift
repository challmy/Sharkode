import SwiftUI

struct AccountEntry: View {
    @Environment(\.locale) private var locale
    let signedIn: (CloudAccount) -> Void
    @State private var authenticated: CloudAccount?
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var arrived = false
    @State private var leaving = false
    @State private var email = false
    var body: some View {
        GeometryReader { bounds in
            VStack(alignment: .leading, spacing: 0) {
                StationWordmark().padding(.horizontal, 24).padding(.top, 10)
                    .offset(x: reduce || arrived ? 0 : -150)
                    .offset(y: reduce || !leaving ? 0 : -85)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .trailing) {
                        InterfaceLanguagePicker(compact:true).tint(.blue).padding(.trailing,16)
                    }
                Spacer()
                HomeFocusTitle().padding(.horizontal,24).padding(.bottom,18)
                    .offset(x: leaving && !reduce ? -bounds.size.width : 0)
                LoginOptions(apple:finishSignIn,email:{email = true})
                    .padding(.horizontal,24).padding(.bottom,4)
                    .offset(x: leaving && !reduce ? -bounds.size.width : 0)
                    .offset(y: reduce || arrived ? 0 : 135)
                LegalLinks(compact:true).frame(maxWidth:.infinity).padding(.bottom,6)
            }.frame(maxWidth:UIDevice.current.userInterfaceIdiom == .pad ? 520:.infinity,maxHeight:.infinity).frame(maxWidth:.infinity)
        }
        .allowsHitTesting(!leaving)
        .task {
            guard !arrived else { return }
            try? await Task.sleep(for:.milliseconds(30))
            withAnimation(reduce ? nil : .spring(duration:0.52,bounce:0.08)) { arrived = true }
        }
        .sheet(isPresented: $email, onDismiss: {
            guard let authenticated else { return }
            self.authenticated = nil
            finishSignIn(authenticated)
        }) {
            EmailCredentials { user in authenticated = user; email = false }
        }
    }
    private func finishSignIn(_ account: CloudAccount) {
        guard !leaving else { return }
        withAnimation(reduce ? nil : .easeIn(duration:0.28), completionCriteria:.logicallyComplete) {
            leaving = true
        } completion: { signedIn(account) }
    }
}

struct LoginOptions:View {
    @Environment(\.locale) private var locale
    let apple:(CloudAccount)->Void
    let email:()->Void
    @State private var lookup:Task<Void,Never>?
    @State private var note=""
    private func checkEmail() {
        guard lookup == nil else{return}
        lookup=Task { @MainActor in
            defer { lookup=nil }
            do {
                let account=CloudAccount(host:CloudAccount.service,port:443,username:"",token:"")
                _ = try await account.post("email/availability", data: JSONEncoder().encode(["method": "password"]), timeout:5)
                try Task.checkCancellation()
                email()
            }catch{if !Task.isCancelled{note=error.localizedDescription}}
        }
    }
    var body:some View {
        VStack(spacing:12) {
            AppleAccountButton(done:apple).allowsHitTesting(lookup == nil).disabled(lookup != nil)
            Button(action:checkEmail){
                LoginMethodLabel(method:.email)
                    .background(Color(uiColor:.secondarySystemFill),in:RoundedRectangle(cornerRadius:12,style:.continuous))
                    .overlay(alignment:.trailing){if lookup != nil{ProgressView().controlSize(.small).padding(.trailing,14).accessibilityHidden(true)}}
            }.buttonStyle(LoginMethodPress(method:.email)).loginError($note).accessibilityLabel(locale.interfaceText("使用邮箱继续")).accessibilityIdentifier("continue-with-email")
        }.onDisappear{lookup?.cancel()}
    }
}

struct RenewLogin:View {
    @State private var showEmail=false
    var done:(CloudAccount)->Void
    var body:some View {
        if showEmail { EmailCredentials(done:done) }
        else { LoginOptions(apple:done,email:{showEmail=true})
                .padding(24).presentationDetents([.height(196)]).presentationDragIndicator(.visible) }
    }
}

struct EmailCredentials: View {
    @Environment(\.locale) private var locale
    var done:(CloudAccount)->Void
    private enum Mode: String {
        case login, register, reset

        var title: String {
            switch self {
            case .login: "登录"
            case .register: "使用邮箱注册"
            case .reset: "找回密码"
            }
        }
    }
    @State private var mode: Mode = .login
    @State private var password = ""
    @State private var status = ""
    @State private var address=""
    @State private var sentTo:String?
    @State private var code=""
    @State private var note=""
    @State private var busy=false
    @State private var cooldown=Date.distantPast
    @State private var job:Task<Void,Never>?
    @FocusState private var focused:Field?
    private enum Field {case email,password,code}
    private var clean:String {address.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()}
    private var validAddress:Bool {clean.range(of:#"^[^@\s]+@[^@\s]+\.[^@\s]+$"#,options:.regularExpression) != nil}
    @State private var measured:CGFloat = 176
    @State private var sendingCode = false
    @ScaledMetric(relativeTo:.body) private var rowHeight:CGFloat = 44
    private var height:CGFloat { min(70,max(44,rowHeight)) }
    var body:some View {
        ScrollView {
            VStack(spacing:10) {
                Text(locale.interfaceText(mode == .login ? "使用邮箱继续" : mode.title)).font(.headline)
                    .padding(.bottom,3)
                TextField(locale.interfaceText("邮箱地址"),text:$address)
                    .keyboardType(.emailAddress).textContentType(.emailAddress).focused($focused,equals:.email)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.next)
                    .onSubmit{if validAddress {focused = .password}}
                    .onChange(of:clean){_,_ in code=""}
                    .textFieldStyle(.plain).multilineTextAlignment(.center)
                    .frame(maxWidth:.infinity).frame(height:height)
                    .background { StationSheetSurface.row.clipShape(Capsule()) }
                    .overlay { Capsule().strokeBorder(.secondary.opacity(0.3),lineWidth:0.5).allowsHitTesting(false) }
                SecureField(locale.interfaceText(mode == .login ? "密码" : "新密码"), text: $password)
                    .textContentType(mode == .login ? .password : .newPassword)
                    .focused($focused, equals: .password)
                    .submitLabel(mode == .login ? .go : .next)
                    .onSubmit { if mode == .login {request(finish:true)} else {focused = .code} }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth:.infinity).frame(height:height)
                    .background { StationSheetSurface.row.clipShape(Capsule()) }
                    .overlay { Capsule().strokeBorder(.secondary.opacity(0.3),lineWidth:0.5) }
                if mode != .login {
                    Text(locale.interfaceText("密码长度为 8–256 字节。")).font(.footnote).foregroundStyle(.secondary)
                    codeRow
                }
                if !status.isEmpty {
                    Text(locale.interfaceText(status)).font(.footnote).foregroundStyle(.secondary)
                }
                Button { request(finish:true) } label: {
                    Text(locale.interfaceText(mode == .register ? "注册并继续" : mode.title))
                        .frame(maxWidth:.infinity)
                }.buttonStyle(StationKey(primary:true)).disabled(!canSubmit)
                HStack(spacing:24) {
                    if mode == .login {
                        Button(locale.interfaceText("找回密码")) { select(.reset) }
                        Button(locale.interfaceText("使用邮箱注册")) { select(.register) }
                    } else {
                        Button(locale.interfaceText("返回登录")) { select(.login) }
                    }
                }.font(.subheadline)
            }.padding(.horizontal,20).padding(.top,20).padding(.bottom,12)
             .frame(maxWidth:440).frame(maxWidth:.infinity)
             .onGeometryChange(for:CGFloat.self){ceil($0.size.height)} action:{value in if value>0 {measured=value}}
             .disabled(busy)
        }.scrollBounceBehavior(.basedOnSize)
         .presentationDetents([.height(measured)])
         .presentationBackground{StationSheetSurface()}.presentationDragIndicator(.visible)
         .loginError($note)
         .onDisappear {job?.cancel()}
    }
    private var canSubmit: Bool {
        guard validAddress, !password.isEmpty else { return false }
        return mode == .login || (code.count == 6 && (8...256).contains(password.utf8.count))
    }
    private func select(_ next: Mode) {
        mode = next
        password = ""; code = ""; status = ""; sentTo = nil
        focused = nil
    }
    private var codeRow: some View {
        HStack(spacing:8) {
            ZStack {
                HStack(spacing:4) {
                    ForEach(0..<6,id:\.self){ i in
                        let digits=Array(code)
                        let active=focused == .code && i == min(code.count,5)
                        ZStack {
                            RoundedRectangle(cornerRadius:9,style:.continuous).fill(.background.opacity(0.68))
                            RoundedRectangle(cornerRadius:9,style:.continuous).strokeBorder(
                                active ? Color.primary.opacity(0.68) : Color.secondary.opacity(0.32),lineWidth:active ? 1:0.5)
                            Text(verbatim:i < digits.count ? String(digits[i]) : "")
                                .font(.title3.monospacedDigit().weight(.medium))
                        }.frame(maxWidth:.infinity)
                    }
                }.accessibilityHidden(true).allowsHitTesting(false)
                TextField("",text:$code)
                    .textFieldStyle(.plain).keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .autocorrectionDisabled().foregroundStyle(.clear).tint(.clear)
                    .frame(maxWidth:.infinity,maxHeight:.infinity).contentShape(Rectangle())
                    .focused($focused,equals:.code)
                    .accessibilityLabel(locale.interfaceText("验证码")).accessibilityIdentifier("email-code")
                    .onChange(of:code){_,new in
                        let digits=String(new.filter{"0123456789".contains($0)}.prefix(6))
                        if new != digits {code=digits;return}
                    }
            }.frame(maxWidth:.infinity).frame(height:height)
            TimelineView(.periodic(from:.now,by:1)){clock in
                let left=sentTo == clean ? max(0,Int(ceil(cooldown.timeIntervalSince(clock.date)))) : 0
                Button {request(finish:false)} label:{
                    ZStack {
                        Text(locale.interfaceText("获取验证码")).hidden()
                        if busy && sendingCode {ProgressView().controlSize(.small)}
                        else if left > 0 {Text(verbatim:"\(left)s").monospacedDigit()}
                        else {Text(locale.interfaceText("获取验证码"))}
                    }.font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        .padding(.horizontal,12).frame(minWidth:74,maxWidth:118).frame(height:height)
                        .background(Color.primary.opacity(0.075),in:Capsule())
                }.buttonStyle(LoginButtonPress()).disabled(!validAddress || busy || left>0)
                 .foregroundStyle(validAddress && left==0 ? Color.primary : Color.secondary)
                 .accessibilityLabel(left>0 ? locale.interfaceText("%@ 秒后可重发",String(left)) : locale.interfaceText("获取验证码"))
            }.fixedSize(horizontal:true,vertical:false)
        }
    }
    private func request(finish:Bool) {
        guard !busy, validAddress, !finish || canSubmit else{return}
        let target=clean
        if !finish && target == sentTo && cooldown > .now {return}
        sendingCode = !finish
        busy=true;note=""
        let account=CloudAccount(host:CloudAccount.service,port:443,username:"",token:"")
        job=Task {
            defer{busy=false}
            do {
                var user: CloudAccount
                if mode == .login {
                    user = try await CloudAccount.authenticate(server: account.host, username: target, password: password)
                    user.loginMethod = "email"
                } else {
                    var payload=["email":target,"purpose":mode.rawValue,"language":locale.identifier]
                    if finish {
                        payload["code"] = code
                        payload["password"] = password
                    }
                    let bytes=try await account.post(finish ? "email/finish":"email/code",data:JSONEncoder().encode(payload))
                    try Task.checkCancellation()
                    if !finish {
                        sentTo=target; cooldown=Date.now.addingTimeInterval(60); code=""; focused = .code
                        return
                    }
                    if mode == .reset {
                        select(.login)
                        status = "密码已重设，请重新登录。"
                        focused = .password
                        return
                    }
                    let result=try JSONDecoder().decode([String:String].self,from:bytes)
                    guard let name=result["username"],let token=result["token"],!token.isEmpty else{throw LinkError("登录响应无效。")}
                    user=CloudAccount(host:account.host,port:account.port,username:name,token:token,loginMethod:"email")
                }
                try Task.checkCancellation()
                try SecureStore.save(user,CloudAccount.storage); done(user)
            }catch{if !Task.isCancelled{if finish{code=""};note=error.localizedDescription}}
        }
    }
}
