import UIKit
import AVFoundation
import SwiftUI
import Accelerate

/// Converts each microphone buffer for live transmission without storing a recording.
private final class PhraseAudio: @unchecked Sendable {
    private let lock = NSLock()

    let push:(Data)->Void

    private let output = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:16000, channels:1, interleaved:false)!
    private let converter: AVAudioConverter?
    init(input:AVAudioFormat,push:@escaping(Data)->Void) { self.push=push; converter = AVAudioConverter(from:input,to:output) }
    func append(_ input: AVAudioPCMBuffer) -> Float {
        var rms:Float = 0
        if let channel=input.floatChannelData?.pointee { vDSP_rmsqv(channel,1,&rms,vDSP_Length(input.frameLength)) }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength)*16000/input.format.sampleRate))+32
        if let converter, let buffer=AVAudioPCMBuffer(pcmFormat:output,frameCapacity:capacity) {
            var fed=false
            var error:NSError?
            let status=converter.convert(to:buffer,error:&error) { _, flag in
                if fed { flag.pointee = .noDataNow; return nil }
                fed=true; flag.pointee = .haveData; return input
            }
            if status != .error, let pcm=buffer.int16ChannelData?.pointee {
                lock.lock()
                let length=Int(buffer.frameLength)*2
                if length>0 {push(Data(bytes:pcm,count:length))}
                lock.unlock()
            }
        }
        return min(1,max(0,(20*log10(max(rms,0.0001))+57)/47))
    }

}

enum SpeechLimit {
    static let seconds = 80
    static let frames = UInt32(seconds * 50) // 20 ms PCM
    static let warningStart = seconds - 10

    @MainActor static func timer(_ update: @escaping @MainActor (Int) -> Void) -> Task<Void,Never> {
        let start = ContinuousClock.now
        return Task {
            var next = warningStart
            while next <= seconds {
                do { try await Task.sleep(until:start.advanced(by:.seconds(next)), clock:.continuous) }
                catch { return }
                guard !Task.isCancelled else { return }
                let elapsed = max(next, Int(start.duration(to:.now).components.seconds))
                let left = max(0, seconds - elapsed)
                update(left)
                if left > 0, UserDefaults.standard.object(forKey:"stationHaptics") as? Bool ?? true {
                    UIImpactFeedbackGenerator(style:.heavy).impactOccurred()
                }
                next = elapsed + 1
            }
        }
    }
}

@MainActor final class Voice:ObservableObject {
    @Published private(set) var remaining = 0
    @Published var recording=false
    @Published var preparing=false
    @Published var finalizing=false
    @Published var note=""
    @Published var levels=[Float](repeating:0,count:7)
    private let engine=AVAudioEngine()
    private var tapped=false
    private var generation=UUID()
    private var socket:URLSessionWebSocketTask?
    private var chunks:AsyncThrowingStream<Data,Error>.Continuation?
    private var sender:Task<Void,Never>?, receiver:Task<Void,Never>?, timeout:Task<Void,Never>?
    private var lastMeter=Date.distantPast
    func start(account:CloudAccount?,update:@escaping(String)->Void) async {
        if finalizing {stop()}
        guard !recording && !preparing, let account,UserDefaults.standard.bool(forKey:CloudVoiceConsent.key(account)) else{return}
        let id=generation
        preparing=true;note=""
        let mic=AVAudioApplication.shared.recordPermission == .granted ? true : await AVAudioApplication.requestRecordPermission()
        guard id==generation,!Task.isCancelled else{return}
        guard mic else{stop();note="请在系统设置中允许麦克风。";return}
        do{
            var parts=URLComponents();parts.scheme="wss";parts.host=account.serviceHost;parts.port=Int(account.port);parts.path="/v1/speech/live"
            guard let url=parts.url else{throw LinkError("服务器地址无效。")}
            var request=URLRequest(url:url);request.setValue("Bearer "+account.token,forHTTPHeaderField:"Authorization")
            let session=AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord,mode:.measurement,options:[.mixWithOthers,.defaultToSpeaker]);try? session.setAllowHapticsAndSystemSoundsDuringRecording(true);try session.setActive(true)
            let node=engine.inputNode,format=node.outputFormat(forBus:0)
            guard format.sampleRate>0,format.channelCount>0 else{throw LinkError("当前没有可用麦克风。")}
            let (audio,pipe)=AsyncThrowingStream<Data,Error>.makeStream(bufferingPolicy:.bufferingOldest(200))
            chunks=pipe
            let convert=PhraseAudio(input:format){ b in if case .dropped=pipe.yield(b){pipe.finish(throwing:LinkError("网络连接较慢，请重试。"))} }
            let ws=CloudAccount.client.webSocketTask(with:request);socket=ws;ws.resume()
            node.installTap(onBus:0,bufferSize:1024,format:format){buffer,_ in
                let power=convert.append(buffer)
                Task{@MainActor in guard self.generation==id,self.recording,Date().timeIntervalSince(self.lastMeter)>0.065 else{return};self.lastMeter=Date();self.levels=Array(self.levels.dropFirst())+[power]}
            }
            tapped=true;try engine.start();preparing=false;recording=true
            sender=Task{
                do{var batch=Data();for try await piece in audio {try Task.checkCancellation();batch.append(piece)
                    while batch.count>=3200 {try await ws.send(.data(Data(batch.prefix(3200))));batch.removeFirst(3200)}}
                    try Task.checkCancellation();if !batch.isEmpty {try await ws.send(.data(batch))};try await ws.send(.string("finish"))
                }catch{failed(id)}
            }
            receiver=Task{
                struct Result:Decodable{let text:String;let done:Bool;let error:String?}
                do{while !Task.isCancelled{
                    let m=try await ws.receive();guard generation==id else{return}
                    guard case let .string(s)=m else{throw LinkError("语音服务响应异常。")}
                    let r=try JSONDecoder().decode(Result.self,from:Data(s.utf8))
                    if let error=r.error {stop();note=error;return}
                    if !r.text.isEmpty {update(r.text)}
                    if r.done{stop();if r.text.isEmpty{note="未识别到语音，请再试一次。"};return}
                }}catch{failed(id)}
            }
            timeout=SpeechLimit.timer { [weak self] left in
                guard let self, self.generation == id, self.recording else { return }
                self.remaining = left
                if left == 0 {
                    self.finishPhrase()
                    self.note = "已录满 80 秒，松手后可继续按住补充。"
                }
            }
        }catch{failed(id)}
    }
    func finishPhrase(){
        guard recording else{return};remaining=0;endMic();recording=false;preparing=true;finalizing=true;chunks?.finish()
        let id=generation;timeout?.cancel();timeout=Task{do{try await Task.sleep(for:.seconds(10));failed(id)}catch{}}
    }
    private func failed(_ id:UUID){guard generation==id else{return};stop();note="实时语音识别未完成，已保留现有文字。"}
    private func endMic(){if engine.isRunning{engine.stop()};if tapped{engine.inputNode.removeTap(onBus:0);tapped=false};try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)}
    func stop(){remaining=0;generation=UUID();endMic();sender?.cancel();receiver?.cancel();timeout?.cancel();chunks?.finish();socket?.cancel(with:.goingAway,reason:nil);socket=nil;chunks=nil;sender=nil;receiver=nil;timeout=nil;preparing=false;recording=false;finalizing=false;levels=Array(repeating:0,count:7)}
}

#if canImport(SharkPeer)
import SharkPeer
import CryptoKit
// Audio belongs to the negotiated peer, independently of the input channel.
// A retiring peer must never clear its replacement during a network handoff.
@MainActor final class SkyRoute {
    private static var routes=[UUID:SkyRoute]()
    static var relay=[UUID:UUID]()
    private let device:UUID
    let link:PeerLink
    private let supported:Bool
    private var opened=false
    let output:Bool
    static func outputRoute(_ device:UUID)->SkyRoute? {routes[device]}
    init(_ device:UUID,link:PeerLink,supported:Bool,output:Bool=false) {
        self.output=output
        self.device=device;self.link=link;self.supported=supported
        Self.routes[device]=self
        open()
    }
    private func open() {
        guard supported,!opened else {return}
        do {try link.openVoiceMic();opened=true} catch { /* Retry once on user demand. */ }
    }
    func detach() {
        if Self.routes[device] === self {Self.routes[device]=nil}
    }
    static func current(_ device:UUID, _ link:PeerLink)->Bool {
        routes[device]?.link === link && link.micReady()
    }

    // Only interrupt the delay between attempts. Keep any live video, ICE
    // negotiation and the server's relay policy intact.
    private static var backoff=[UUID:Task<Void,Never>]()
    static func retryOnNewPath() -> Bool {
        var woke = false
        for (device, timer) in backoff where relay[device] != nil {
            timer.cancel()
            woke = true
        }
        return woke
    }
    static func pause(_ device:UUID,for delay:Duration) async throws {
        let timer=Task {try? await Task.sleep(for:delay);return ()}
        backoff[device]=timer
        await withTaskCancellationHandler {await timer.value} onCancel:{timer.cancel()}
        if backoff[device]==timer {backoff[device]=nil}
        try Task.checkCancellation()
    }

    static func wait(_ device:UUID,timeout:Duration = .seconds(13),status:(String)->Void) async throws -> PeerLink {
        let deadline=ContinuousClock.now.advanced(by:timeout)
        var retried:SkyRoute?
        var nudged=false
        var last=""
        while true {
            try Task.checkCancellation()
            let message:String
            if let route=routes[device] {
                guard route.supported else {throw LinkError("请更新电脑端以使用传音")}
                if !route.opened, retried !== route {retried=route;route.open()}
                if route.link.micReady() {return route.link}
                if ContinuousClock.now>=deadline {throw LinkError("传音通道未就绪，请重新连接电脑")}
                message="已直连，正在连接传音通道"
            } else {
                if !nudged,let timer=backoff[device] {nudged=true;timer.cancel()}
                let relayed=relay[device] != nil
                if ContinuousClock.now>=deadline {
                    throw LinkError(relayed ? "画面正在中转，传音需直连，请切换网络" : "未能直连电脑，请检查网络后重试")
                }
                message=relayed ? "画面正在中转，正在尝试直连" : "正在直连电脑"
            }
            if last != message {status(message);last=message}
            try await Task.sleep(for:.milliseconds(80))
        }
    }
}

// A tap can deliver several 20 ms frames at once. Pace bursts without building
// an unbounded backlog. A busy data channel may drop sound, never the whole call.
@MainActor private struct SkySender {
    private var next=ContinuousClock.now
    // Retry only a refused enqueue. Keep the sequence number and PCM together.
    mutating func send(_ packet:Data, on link:PeerLink, retryBusy:Bool=false) async throws -> Bool {
        let deadline=ContinuousClock.now.advanced(by:.milliseconds(1100))
        repeat {
            if try await enqueue(packet,on:link) {return true}
        } while retryBusy && ContinuousClock.now < deadline
        return false
    }
    private mutating func enqueue(_ packet:Data,on link:PeerLink) async throws ->Bool {
        if next > .now {try await Task.sleep(until:next,clock:.continuous)}
        try Task.checkCancellation()
        guard link.micReady() else {throw LinkError("音频直连已断开")}
        next=ContinuousClock.now.advanced(by:.milliseconds(14))
        do {
            try link.sendMic(packet)
            return true
        } catch {
            // Only the remote acknowledgement watchdog can infer a stalled
            // stream. Drop stale PCM and resume with fresh sound at real time.
            guard link.micReady() else {throw LinkError("音频直连已断开")}
            next=ContinuousClock.now.advanced(by:.milliseconds(20))
            return false
        }
    }
}

private struct SkyReceipt {
    var last=ContinuousClock.now
    var granted=false
    var heard=false
    var interruption:String {
        if heard {return "传音中断，电脑已收到部分语音，请核对结果"}
        return granted ? "未收到音频回执，请先核对结果":"电脑未响应传音请求"
    }
    mutating func confirm(audio:Bool,at now:ContinuousClock.Instant = .now) {
        last=now
        granted=true
        heard = heard || audio
    }
    func expired(at now:ContinuousClock.Instant = .now, pilot:Bool=false,continuous:Bool=false)->Bool {
        if continuous && granted {return last.duration(to:now) > (pilot ? .seconds(4) : .seconds(2))}
        // Numbered Pilot frames can be retransmitted for up to 850 ms.
        // Allow the Mac time to drain its queue and acknowledge after that.
        return last.duration(to:now) > (granted ? (pilot ? .milliseconds(1750):.milliseconds(850)):.seconds(2))
    }
}

@MainActor final class SkyTalk:ObservableObject {
    var usageAccount:CloudAccount?
    private var actionID="", pendingID=""
    private var pressedAt=ContinuousClock.now, submittedAt=ContinuousClock.now
    private func usage(_ stage:String,_ id:String,since:ContinuousClock.Instant?=nil) {
        guard let account=usageAccount,!id.isEmpty else{return}
        let elapsed=since.map { $0.duration(to:.now).components }
        let ms=elapsed.map { min(600000,max(1,$0.seconds*1000+$0.attoseconds/1_000_000_000_000_000)) } ?? 0
        let mode=pilot ? "pilot":"skydive"
        Task(priority:.utility) {
            guard let data=try? JSONSerialization.data(withJSONObject:["mode":mode,"stage":stage,"id":id,"ms":ms]) else{return}
            _=try? await account.post("voice-usage",data:data,timeout:4)
        }
    }
    private func outcome(_ stage:String){
        usage(stage,pendingID,since:submittedAt)
        pendingID=""
    }
    var windowsHost=false
    @Published var setup:String?
    @Published private(set) var pilot=false
    @Published private(set) var pilotReply = ""
    private var lastPilotReply = ""
    private func presentPilot(_ text:String) {
        guard !text.isEmpty, lastPilotReply != text else { return }
        lastPilotReply = text
        pilotReply = text
    }
    @Published private(set) var handsFree=false
    @Published var confirmHandsFree=false
    private var liveConsentKey:String {"pilot.live.microphone.v2."+(routeDevice?.uuidString ?? "")}
    func acceptHandsFree(){
        guard handsFree,enabled,ready,let device=routeDevice,UIApplication.shared.applicationState == .active else{exitMode();return}
        confirmHandsFree=false
        UserDefaults.standard.set(true,forKey:liveConsentKey)
        begin(device)
    }
    private func startLive(_ device:UUID){
        handsFree=true
        if pilot && !UserDefaults.standard.bool(forKey:liveConsentKey){
            confirmHandsFree=true;status="等待确认";watch()
        } else {begin(device)}
    }
    var prompt:String {handsFree ? "免提连接中" : pilot ? "按住 · Pilot":"正在连接 SkyDive"}
    var actionTitle:String {enabled ? (pilot ? "退出 Pilot":"退出实时传音"):"语音控制"}
    private var ready=false
    private var retry=false
    private var frames:UInt32=0
    private var keepErrorUntil=ContinuousClock.now
    private var routeDevice:UUID?
    private var idle:Task<Void,Never>?
    private static func index(_ n:UInt32)->Data {withUnsafeBytes(of:n.bigEndian){Data($0)}}
    func detach(){
        if pilot || handsFree {exitMode()} else {stop();enabled=false}
    }
    private func watch(){
        guard pilot,ready,enabled,let device=routeDevice,let link=modeLink,let id=modeID else{return}
        idle?.cancel()
        idle=Task { [weak self] in
            var last=ContinuousClock.now
            var next=last
            var pages = PilotReplyPages.Reader()
            var extended = true
            var unanswered = 0
            var completedPages = false
            while !Task.isCancelled {
                guard self?.modeID==id,self?.session==nil else{return}
                guard SkyRoute.current(device,link),last.duration(to:.now) < .seconds(5) else {break}
                if ContinuousClock.now >= next {
                    var poll = Data([31])+id
                    if extended { poll.append(pages.next) }
                    try? link.sendMic(poll)
                    unanswered += 1
                    if unanswered >= 2 && pages.next == 0 { extended = false }
                    next=ContinuousClock.now.advanced(by:.milliseconds(650))
                }
                guard let d=try? await Task.detached(operation:{try link.readMic(80)}).value else {break}
                guard !Task.isCancelled,let self,self.modeID==id else{return}
                guard d.count>=17,Data(d[1..<17])==id else {continue}
                last = .now
                unanswered = 0
                var kind = d[0]
                var message = String(decoding:d.dropFirst(17),as:UTF8.self)
                if kind == 37 {
                    extended = true
                    if completedPages { continue }
                    let packet = Data([kind]) + d.dropFirst(17)
                    next = .now
                    guard let result = pages.read(packet) else { continue }
                    (kind,message) = result
                    completedPages = true
                    next = ContinuousClock.now.advanced(by:.milliseconds(650))
                }
                switch kind {
                case 32:
                    if self.windowsHost && !self.pendingID.isEmpty && self.submittedAt.duration(to:.now) > .seconds(4) {
                        self.outcome("failed")
                        self.presentPilot("未收到电脑的执行确认，请先核对电脑画面。")
                    }
                    if ContinuousClock.now >= self.keepErrorUntil {self.status=self.prompt}
                case 33:
                    self.status=self.windowsHost && !message.isEmpty ? String(message.prefix(24)) : "Pilot 正在处理"
                case 34,35,36:
                    self.status=self.prompt
                    guard !self.pendingID.isEmpty else {continue}
                    self.outcome(kind == 34 ? "done" : kind == 35 ? "failed":"input")
                    self.presentPilot(message.isEmpty ? (kind == 34 ? "已完成":"请按住重说") : message)
                case 30,4:
                    let interrupted=self.windowsHost && !self.pendingID.isEmpty
                    self.exitMode()
                    if interrupted {self.presentPilot("电脑端 Pilot 已退出，请先核对执行结果。")}
                    return
                default:continue
                }
            }
            if !Task.isCancelled,let self,self.modeID==id {
                let interrupted=self.windowsHost && !self.pendingID.isEmpty
                if self.handsFree {self.exitMode();return}
                if interrupted {self.outcome("failed")}
                self.ready=false;self.retry=true;self.status=self.prompt
                if interrupted {self.presentPilot("直连中断，未收到执行结果，请先核对电脑画面。")}
            }
        }
    }
    static func identity(_ device:UUID)->Data? {
        let name="sky.phone.v1."+device.uuidString
        if let stored=SecureStore.read(Data.self,name),stored.count==32 {return stored}
        let data=SymmetricKey(size:.bits256).withUnsafeBytes{Data($0)}
        do {try SecureStore.save(data,name);return data} catch {return nil}
    }
    private func pilotUnavailable(_ reason:String) {
        retry=true
        ready=false
        setup=nil
        status=prompt
        pilotReply="";lastPilotReply=""
        presentPilot(reason)
    }
    // No configuration dialog for a capture failure. 469 used 7 for
    // both missing drivers and temporary protection failures.
    private func skyAudioIssue(_ code:UInt8) {
        exitMode()
        let text:String
        switch code {
        case 50: text="电脑无法启动麦克风保护，请检查是否被系统拦截。"
        case 51: text="请在 Windows 声音设置中启用 CABLE Output 录音设备。"
        case 52: text="请取消 CABLE Output 静音并调高录音音量。"
        case 53: text="无法确认麦克风已隔离，请关闭占用麦克风的程序后重试。"
        case 54: text="请将 Windows 默认输入和默认通信输入设为 CABLE Output。"
        case 55: text="电脑启动麦克风保护超时，请稍后再试。"
        default: text="请检查 Windows 上的 VB-CABLE 和 Sharkode 设置里的 SkyDive 麦克风状态。"
        }
        presentPilot(text)
    }
    func guide(_ reason:String,_ device:UUID?) {
        let wasPilot=pilot
        stop("请检查电脑配置")
        if wasPilot {
            if !pilot {presentPilot(reason);return}
            retry=true
            setup=reason+"\n\n"+(windowsHost ? "在电脑打开「设置 → 语音控制 → Sharkode Pilot」，确认模型和手机操作权限。" : "在 Mac 打开「设置 → 连接与隐私 → Sharkode Pilot」，确认模型和手机操作权限。")
            return
        }
        setup=reason+"\n\n在电脑上完成首次配置后，保持本页打开即可继续。"+(windowsHost ? "" : (device.flatMap{Self.identity($0)}.map{"\n手机识别码 · "+SHA256.hash(data:$0).prefix(4).map{String(format:"%02X",$0)}.joined()} ?? ""))
    }

    func requestSkySetup(_ device:UUID?) {
        guard !pilot,let device,routeDevice==nil || device==routeDevice else{return}
        setup=nil
        stop()
        enabled=true;routeDevice=device;status="正在打开电脑配置…"
        let previous=preparation
        preparation=Task {
            await previous?.value
            guard !Task.isCancelled else{return}
            do {
                let link=try await SkyRoute.wait(device){status=$0}
                var uuid=UUID().uuid
                let id=withUnsafeBytes(of:&uuid){Data($0)}
                var received=false
                for step in 0..<120 {
                    guard !Task.isCancelled,enabled,!pilot,SkyRoute.current(device,link) else {break}
                    if !received && step>=4 {break}
                    try link.sendMic(Data([received ? 15:14])+id)
                    let until=ContinuousClock.now.advanced(by:.seconds(1))
                    while ContinuousClock.now<until {
                        let packet=try await Task.detached {try link.readMic(100)}.value
                        guard !Task.isCancelled,enabled,!pilot,SkyRoute.current(device,link) else {return}
                        guard packet.count==17,packet.dropFirst()==id else {continue}
                        if let code=packet.first,(50...55).contains(code){skyAudioIssue(code);return}
                        if packet.first==16 && UIApplication.shared.applicationState == .active {
                            preparation=nil
                            prepare(device,pilot:false)
                            return
                        }
                        if packet.first==17 {received=true;status="请在电脑完成配置"}
                    }
                }
            } catch {}
            guard !Task.isCancelled,enabled,!pilot else{return}
            setup="未确认配置完成。请在电脑的 Sharkode 设置中打开 SkyDive，配置后重新检测。"
        }
    }
    @Published var enabled=false
    @Published var status=""
    @Published private(set) var remaining = 0
    private var limitTimer:Task<Void,Never>?
    @Published var active=false
    @Published var power:Float=0
    private var session:Task<Void,Never>?
    private var engine:AVAudioEngine?
    private var token=Data()
    private var peer:PeerLink?
    var connecting:Bool { session != nil && !active }
    private var ownsSession=false
    private var preparation:Task<Void,Never>?
    private var modeID:Data?
    private weak var modeLink:PeerLink?
    func exitMode(){
        recovery?.cancel();recovery=nil;failures=0;connectedAt=nil
        handsFree=false;confirmHandsFree=false
        pendingID=""
        let end:UInt8=pilot ? 24:12
        ready=false;retry=false;idle?.cancel();enabled=false
        stop()
        pilotReply="";lastPilotReply=""
        pilot=false;setup=nil;routeDevice=nil
        let previous=modeID,connection=modeLink
        modeID=nil;modeLink=nil
        guard let id=previous, let link=connection else {return}
        // The audio channel is short-lived and partly reliable. Repeat the
        // idempotent exit request, never replay audio or target another session.
        Task {
            for _ in 0..<3 where link.micReady() {
                try? link.sendMic(Data([end])+id)
                try? await Task.sleep(for:.milliseconds(80))
            }
        }
    }
    func prepare(_ device:UUID?,pilot:Bool=false) {
        let previousReader=idle
        let previousArm=preparation
        if self.pilot || handsFree {exitMode()}
        stop()
        let entry=UUID().uuidString.replacingOccurrences(of:"-",with:"")
        self.pilot=pilot
        usage("open",entry)
        routeDevice=device;retry=false;keepErrorUntil = .now
        enabled=true
        modeID=nil;modeLink=nil
        guard let device else {status="请先连接电脑";return}
        status=pilot ? "正在唤醒 Pilot":"正在检查 Skydive"
        var uuid=UUID().uuid
        let id=withUnsafeBytes(of:&uuid){Data($0)}
        preparation=Task {
            // The detached 80 ms read can consume the next session’s first ACK even after cancellation.
            await previousReader?.value
            await previousArm?.value
            guard !Task.isCancelled,enabled else{return}
            var waitingForDisplay=false
            do {
                let p=try await SkyRoute.wait(device){status=$0}
                try Task.checkCancellation()
                guard enabled,SkyRoute.current(device,p) else {throw LinkError("直连已切换，请按住重试")}
                status=pilot ? "正在唤醒 Pilot":"正在检查 Skydive"
                if let key=Self.identity(device){try? p.sendMic(Data([13])+key)}
                try p.sendMic(Data([pilot ? 20:10])+id)
                modeID=id;modeLink=p
                let limit=ContinuousClock.now.advanced(by:.seconds(4))
                var repeatAt=ContinuousClock.now.advanced(by:.milliseconds(900))
                while ContinuousClock.now<limit {
                    if pilot && ContinuousClock.now >= repeatAt {
                        try? p.sendMic(Data([20])+id)
                        repeatAt=ContinuousClock.now.advanced(by:.milliseconds(900))
                    }
                    let reply=try await Task.detached {try p.readMic(50)}.value
                    guard !Task.isCancelled,enabled else {return}
                    guard SkyRoute.current(device,p) else {throw LinkError("直连已切换，请按住重试")}
                    guard reply.count==17, Data(reply.dropFirst())==id else {continue}
                    if !pilot,let code=reply.first, (50...55).contains(code) || (windowsHost && code==7) {skyAudioIssue(code);return}
                    switch reply.first {
                    case 42 where pilot: setup=nil;retry=false;usage("ready",entry);ready=true;startLive(device)
                    case 21 where pilot: setup=nil;retry=false;usage("ready",entry);ready=true;status=prompt;watch()
                    case 25 where pilot && windowsHost:
                        // Older Windows hosts also return 25 before the first display frame.
                        if !waitingForDisplay {
                            waitingForDisplay=true
                            repeatAt=ContinuousClock.now.advanced(by:.milliseconds(180))
                            status="正在等待整屏直连就绪"
                        }
                        continue
                    case 25: guide("请确认 Mac 已允许手机唤醒 Pilot，并检查辅助功能和屏幕录制权限。",device)
                    case 26: guide("请在电脑上保存模型配置。",device)
                    case 4 where pilot && windowsHost, 27 where pilot && windowsHost: pilotUnavailable("Pilot 正忙，请稍后再按住说话。")
                    case 27: guide("Pilot 正在使用中，或停止快捷键被占用。",device)
                    case 11 where !pilot: usage("ready",entry);ready=true;startLive(device)
                    case 4 where pilot: guide("请在 Pilot 设置中允许这台手机发送语音指令。",device)
                    case 5 where pilot,6 where pilot,7 where pilot: guide("Pilot 语音通道未就绪，请重新连接电脑。",device)
                    case 4: guide("请在电脑上允许这台手机传音。",device)
                    case 5: guide("SkyDive 音频连接失败。",device)
                    case 6: guide("请先在电脑的 ChatGPT 中启用 Skydive。",device)
                    case 7: guide("这台电脑还没有准备好 SkyDive 语音环境。",device)
                    default: continue
                    }
                    return
                }
            } catch let error as LinkError {
                if !Task.isCancelled {if pilot && windowsHost {pilotUnavailable(error.message)} else if pilot {guide(error.message,device)} else {status=error.message}}
                return
            } catch {}
            if waitingForDisplay && !Task.isCancelled {
                pilotUnavailable("请确认整块屏幕已直连。若 Windows 已重启或暂停过共享，请在语音控制中重新允许手机操作。")
                return
            }
            if !Task.isCancelled {if pilot && windowsHost {pilotUnavailable("没有收到 Pilot 回应，请检查直连后重试。")} else if pilot {guide("没有收到 Pilot 回应，请检查电脑版本和直连。",device)} else {status="SkyDive 未响应，点按退出后重试"}}
        }
    }
    weak var liveModel: PhoneModel?
    private var recovery:Task<Void,Never>?
    private var failures=0
    private var connectedAt:ContinuousClock.Instant?
    private func available(_ device:UUID)->Bool {
        guard let model=liveModel else{return false}
        return UIApplication.shared.applicationState == .active && model.pairing?.device==device &&
            model.online && model.target?.isDisplay==true && !model.switchingPreview &&
            model.snapshot?.inputEnabled==true
    }

    // Keep the user's mode, never the old recording. A new transport gets a
    // fresh authorization handshake. Never retransmit speech or submit a turn.
    func recoverLive(_ reason:String=""){
        guard handsFree,enabled,!confirmHandsFree,recovery==nil,let device=routeDevice else{return}
        if let connectedAt,connectedAt.duration(to:.now) >= .seconds(15) {failures=0}
        connectedAt=nil
        failures=min(6,failures+1)
        let delay=min(3200,350 << (failures-1))
        let previous=session
        endAudio()
        status="正在恢复传音"
        if !reason.isEmpty {presentPilot(reason)}
        recovery=Task { [weak self] in
            await previous?.value
            do {try await Task.sleep(for:.milliseconds(delay))} catch {return}
            while !Task.isCancelled {
                guard let self,self.enabled,self.handsFree,self.routeDevice==device else{return}
                guard self.available(device) else {
                    do {try await Task.sleep(for:.milliseconds(350))} catch {return}
                    continue
                }
                do {
                    let link=try await SkyRoute.wait(device,timeout:.seconds(3)){_ in }
                    try Task.checkCancellation()
                    guard self.available(device),SkyRoute.current(device,link) else{continue}
                    if self.pilot {
                        let same=link === self.modeLink
                        // The host accepts repeated ARM packets only for the same mode.
                        // Keep that ID across lost arm replies, never the PCM stream ID.
                        guard let id=self.modeID,id.count==16 else {self.exitMode();return}
                        if !same,let key=Self.identity(device){try link.sendMic(Data([13])+key)}
                        // Poll a surviving mode rather than waking a manually stopped host.
                        try link.sendMic(Data([same ? 31:20])+id)
                        let deadline=ContinuousClock.now.advanced(by:.seconds(2))
                        var accepted=false
                        while ContinuousClock.now<deadline {
                            let packet=try await Task.detached {try link.readMic(80)}.value
                            try Task.checkCancellation()
                            guard SkyRoute.current(device,link),self.available(device) else{break}
                            guard packet.count>=17,Data(packet[1..<17])==id else{continue}
                            let code=packet[0]
                            if code==4 || code==25 || code==26 || code==30 || (!same && code==21) {
                                self.exitMode();self.presentPilot("电脑已停止实时 Pilot，请检查模式与授权。");return
                            }
                            if same ? (32...37).contains(code) : code==42 {accepted=true;break}
                        }
                        guard accepted else {throw LinkError("等待电脑恢复")}
                        self.modeID=id;self.modeLink=link
                    }
                    self.recovery=nil
                    self.begin(device)
                    return
                } catch {
                    do {try await Task.sleep(for:.seconds(2))} catch {return}
                }
            }
        }
    }

    func stop(_ message:String="",commit:Bool=false){
        if handsFree {
            let problem=message
            exitMode()
            if !problem.isEmpty {presentPilot(problem)}
            return
        }
        // Replacing the compact pad with the fullscreen pad cancels a hold only.
        if pilot && enabled && session == nil && (message.isEmpty || commit) {return}
        endAudio(message,commit:commit)
    }
    private func endAudio(_ message:String="",commit:Bool=false){
        limitTimer?.cancel();limitTimer=nil;remaining=0
        // Windows verifies the numbered audio before running any operation.
        // The first audio receipt can still be in flight when the finger lifts.
        var submit=pilot && (active || windowsHost) && commit && frames>0 && peer != nil
        var message=message
        if pilot && windowsHost && commit && !submit && message.isEmpty {
            message="尚未发出语音，请等到显示「正在听」再松手。"
        }
        preparation?.cancel()
        session?.cancel();session=nil
        if let peer {
            if submit {
                let finish=Data([23])+token+Self.index(frames)
                var sent=false
                for _ in 0..<3 {do {try peer.sendMic(finish);sent=true} catch {}}
                if sent {
                    pendingID=actionID;submittedAt = .now
                    usage("submit",pendingID)
                } else {
                    submit=false
                    message="指令未能提交，请检查直连后重试。"
                }
            } else {try? peer.sendMic(Data([3])+token)}
        }
        peer=nil;token.removeAll()
        if let engine {engine.inputNode.removeTap(onBus:0);engine.stop();self.engine=nil}
        if ownsSession {try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation);ownsSession=false}
        if pilot && !message.isEmpty {keepErrorUntil=ContinuousClock.now.advanced(by:.seconds(4))}
        if pilot && !message.isEmpty { presentPilot(message) }
        active=false;status=submit ? "Pilot 正在处理":(pilot ? prompt : message);power=0;frames=0
        if !handsFree {watch()}
    }
    private func interrupted(_ message:String){
        if handsFree {recoverLive()} else {stop(message)}
    }
    func begin(_ device:UUID?){
        guard session==nil,enabled,!confirmHandsFree, pilot || handsFree else{return}
        if pilot && !ready {
            if retry && setup==nil {prepare(device,pilot:true)}
            return
        }
        // Keep polling the previous result instead of losing its ID and
        // sending a second press to a Windows host that is still busy.
        if pilot && windowsHost && !pendingID.isEmpty {
            presentPilot("上一条指令还在处理中，请稍后再说。")
            return
        }
        pilotReply="";lastPilotReply=""
        let monitoring=idle
        monitoring?.cancel();idle=nil
        let checking=preparation
        checking?.cancel()
        guard let device else {if pilot {exitMode()};status="请先连接电脑";return}
        var uuid=UUID().uuid
        let id=withUnsafeBytes(of:&uuid){Data($0)}
        keepErrorUntil = .now
        pendingID=""
        actionID=UUID().uuidString.replacingOccurrences(of:"-",with:"")
        pressedAt = .now
        usage("press",actionID)
        token=id;status="正在连接麦克风"
        session=Task {
            var receipt=SkyReceipt()
            var stage="麦克风初始化失败"
            do {
                await checking?.value;await monitoring?.value
                let p=try await SkyRoute.wait(device){status=$0}
                try Task.checkCancellation()
                guard token==id,enabled,SkyRoute.current(device,p) else {throw LinkError("直连已切换，请重新按住")}
                status="正在连接麦克风"
                let ok=AVAudioApplication.shared.recordPermission == .granted ? true : await AVAudioApplication.requestRecordPermission()
                try Task.checkCancellation()
                guard ok else {stop("请允许麦克风权限");return}
                if handsFree && !available(device) {recoverLive();return}
                guard SkyRoute.current(device,p) else {throw LinkError("直连已切换，请重新按住")}
                let audio=AVAudioSession.sharedInstance()
                try audio.setCategory(.playAndRecord,mode:.measurement,options:[.mixWithOthers,.defaultToSpeaker])
                stage="无法启用手机麦克风"
                if pilot {try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)}
                try audio.setActive(true);ownsSession=true
                let recorder=AVAudioEngine(), input=recorder.inputNode, fmt=input.outputFormat(forBus:0)
                guard fmt.sampleRate>0,fmt.channelCount>0 else {throw LinkError("麦克风不可用")}
                let (stream,sink)=AsyncStream<Data>.makeStream(bufferingPolicy:pilot ? .bufferingOldest(handsFree ? 90:20):.bufferingNewest(4))
                let numbered=pilot
                let convert=PhraseAudio(input:fmt){[weak self] bytes in
                    if case .dropped = sink.yield(bytes), numbered {
                        Task { @MainActor [weak self] in
                            guard let self,self.token==id else{return}
                            self.interrupted("手机采音积压，已取消本次指令")
                        }
                    }
                }
                input.installTap(onBus:0,bufferSize:960,format:fmt){buffer,_ in _=convert.append(buffer)}
                engine=recorder
                stage="手机录音启动失败"
                try recorder.start()
                if pilot && !handsFree {
                    limitTimer=SpeechLimit.timer { [weak self] left in
                        guard let self, self.token == id else {return}
                        self.remaining=left
                        if left == 0 {self.stop(commit:true)}
                    }
                }
                try Task.checkCancellation()
                stage="传音请求发送失败"
                peer=p
                if let key=Self.identity(device){try? p.sendMic(Data([13])+key)}
                if pilot {
                    guard let modeID,p===modeLink else {throw LinkError("直连已切换，请重新开启 Pilot")}
                    try p.sendMic(Data([handsFree ? 43:22])+id+modeID)
                } else {
                    try p.sendMic(Data([1])+id)
                    modeID=id;modeLink=p
                }
                status="等待电脑确认"
                receipt=SkyReceipt()
                let listener=Task { @MainActor in
                    while !Task.isCancelled {
                        let packet=try? await Task.detached(operation:{try p.readMic(45)}).value
                        guard !Task.isCancelled,self.token==id else{return}
                        guard let msg=packet else {self.interrupted(receipt.granted ? receipt.interruption:"直连已断开");return}
                        if self.handsFree,self.pilot,msg.count>17,Data(msg[1..<17])==id {
                            let text=String(decoding:msg.dropFirst(17),as:UTF8.self)
                            switch msg.first {
                            case 44:self.presentPilot(text);self.status="正在听 · 点按结束"
                            case 45:self.recoverLive(text);return
                            case 46:if text=="正在思考 · 可打断" {self.pilotReply="";self.lastPilotReply=""};self.status=text
                            default:break
                            }
                        }
                        if msg.count==17,Data(msg.dropFirst())==id {
                            if !self.pilot,let code=msg.first, (50...55).contains(code) || (self.windowsHost && code==7) {self.skyAudioIssue(code);return}
                            switch msg.first {
                            case 2: receipt.confirm(audio:false);self.status="传音已连接"
                            case 9: receipt.confirm(audio:true);if !self.active { self.usage("heard",self.actionID,since:self.pressedAt);self.active=true;self.connectedAt = .now;self.status=self.handsFree ? (self.pilot ? "连接模型中…":"正在传音 · 点按结束") : "正在听 · 松手执行" }
                            case 29:self.interrupted("电脑未收到完整语音，请重说");return
                            case 30:self.exitMode();return
                            case 5 where self.handsFree && !self.pilot:self.recoverLive();return
                            case 4 where self.pilot && self.windowsHost:
                                self.stop("Pilot 正忙或收到了重复请求，请稍后再说。");return
                            case _ where self.pilot && self.windowsHost:
                                self.stop("未能开始本次 Pilot 录音，请重试。");return
                            case _ where self.pilot:self.guide("请确认 Pilot 手机授权并检查直连。",device);return
                            case 5:self.guide("SkyDive 语音通道无法打开。",device);return
                            case 6:self.guide("请先在电脑的 ChatGPT 中启用 Skydive。",device);return
                            case 7:self.guide("SkyDive 音频组件尚未就绪。",device);return
                            default:self.guide("这台 iPhone 尚未获得传音授权。",device);return
                            }
                        }
                        if self.handsFree && self.engine?.isRunning != true {self.recoverLive();return}
                        guard SkyRoute.current(device,p) else {self.interrupted("语音直连已切换或断开，请重新连接");return}
                        if receipt.expired(pilot:self.pilot,continuous:self.handsFree) {
                            self.interrupted(self.pilot ? "未收到电脑语音回执，请重说":receipt.interruption);return
                        }
                    }
                }
                defer {listener.cancel();sink.finish()}
                var pending=Data(),tick=0,sender=SkySender()
                for await b in stream {
                    try Task.checkCancellation()
                    guard SkyRoute.current(device,p) else {throw LinkError("直连已断开")}
                    pending.append(b)
                    if pilot {
                        // Never discard the first syllables while waiting for the Mac.
                        guard pending.count<=64000 else {interrupted("电脑响应超时，请重说");return}
                        if !receipt.granted {continue}
                    } else {
                        if !receipt.granted {pending=Data(pending.suffix(2560));continue}
                        if pending.count>6400 {pending=Data(pending.suffix(6400))}
                    }
                    while pending.count>=640 {
                        let bytes=Data(pending.prefix(640));pending.removeFirst(640)
                        var packet=Data([pilot ? 28:8])+id
                        if pilot {packet.append(Self.index(frames))}
                        packet.append(bytes)
                        guard try await sender.send(packet,on:p,retryBusy:pilot && handsFree) else {
                            if pilot {interrupted("语音发送拥堵，请重说");return}
                            continue
                        }
                        guard token == id, !Task.isCancelled else {return}
                        if pilot {
                            frames+=1
                            if !handsFree && frames >= SpeechLimit.frames {stop(commit:true);return}
                        }
                        tick+=1
                        if tick%3==0 {power=bytes.withUnsafeBytes{raw in min(1,Float(raw.bindMemory(to:Int16.self).map{abs(Int($0))}.max() ?? 0)/10000)}}
                    }
                }
            } catch {if token==id {interrupted(receipt.granted ? receipt.interruption : (error as? LinkError)?.message ?? "\(stage)（\((error as NSError).code)）")}}
        }
    }
}
#endif

#if canImport(SharkPeer)
// One 20 ms packet = 480 signed little-endian samples. The device renders
// arbitrary frame counts and its output latency is not part of this FIFO.
final class DesktopPCM: @unchecked Sendable {
    static let rate=24000
    private static let startup=rate*120/1000
    private static let capacity=rate/4
    private let samples=UnsafeMutablePointer<Float>.allocate(capacity:capacity)
    private let lock=NSLock()
    private var head=0, count=0, waiting=0
    private var primed=false
    private var last:Float=0,fadeFrom:Float=0
    private var fade=0
    private static let ramp=48
    deinit {samples.deallocate()}

    func append(_ bytes:Data) {
        guard bytes.count>=2,bytes.count<=960,bytes.count.isMultiple(of:2) else {return}
        let n=bytes.count/2
        withUnsafeTemporaryAllocation(of:Float.self,capacity:n) { chunk in
            bytes.withUnsafeBytes { raw in
                for i in 0..<n {
                    chunk[i]=Float(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i*2,as:Int16.self)))/32768
                }
            }
            lock.withLock {
                if count+n>Self.capacity {
                    // A suspended output must not replay old desktop audio on resume.
                    head=(head+count-Self.startup)%Self.capacity
                    count=Self.startup
                    fade=Self.ramp;fadeFrom=last
                }
                let tail=(head+count)%Self.capacity
                let first=min(n,Self.capacity-tail)
                (samples+tail).update(from:chunk.baseAddress!,count:first)
                if first<n {samples.update(from:chunk.baseAddress!+first,count:n-first)}
                count+=n
            }
        }
    }

    func attach(to output:AVAudioEngine) {
        let format=AVAudioFormat(standardFormatWithSampleRate:Double(DesktopPCM.rate),channels:1)!
        let node=AVAudioSourceNode(format:format) { _,_,frames,list in
            let buffer=list.pointee.mBuffers
            guard frames>0 else {return noErr}
            guard let ptr=buffer.mData,buffer.mDataByteSize>=frames*4 else {return -50}
            self.render(ptr.assumingMemoryBound(to:Float.self),frames:Int(frames))
            return noErr
        }
        output.attach(node);output.connect(node,to:output.mainMixerNode,format:format)
    }

    // Called by the audio render thread. Never wait for a network packet,
    // allocate storage, or call into SwiftUI from this callback.
    func render(_ out:UnsafeMutablePointer<Float>,frames:Int) {
        guard lock.try() else {out.update(repeating:0,count:frames);return}
        defer {lock.unlock()}
        if !primed {
            if count==0 {out.update(repeating:0,count:frames);return}
            if count<max(Self.startup,frames) && waiting<Self.startup {
                waiting+=frames
                out.update(repeating:0,count:frames)
                return
            }
            waiting=0;primed=true;fade=Self.ramp;fadeFrom=last
        }
        let n=min(count,frames)
        let first=min(n,Self.capacity-head)
        out.update(from:samples+head,count:first)
        if first<n {(out+first).update(from:samples,count:n-first)}
        head=(head+n)%Self.capacity
        count-=n
        for i in 0..<min(n,fade) {
            out[i]+=(fadeFrom-out[i])*Float(fade)/Float(Self.ramp)
            fade-=1
        }
        if n>0 {last=out[n-1]}
        if n<frames {
            let tail=min(Self.ramp,frames-n)
            for i in 0..<tail {out[n+i]=last*Float(tail-i-1)/Float(tail)}
            (out+n+tail).update(repeating:0,count:frames-n-tail)
            last=0;primed=false
        }
    }
}

@MainActor final class DesktopSpeaker:ObservableObject {
    @Published private(set) var enabled=false
    @Published private(set) var ready=false
    private var task:Task<Void,Never>?
    private var link:PeerLink?
    private var ticket:Int64=0
    private var engine:AVAudioEngine?
    private var reader:Task<Void,Never>?
    private var ownsSession=false

    func stop(){
        task?.cancel();task=nil
        reader?.cancel();reader=nil
        if let link {_=link.requestSpeaker(ticket,on:false)}
        link=nil;ticket=0;enabled=false;ready=false
        engine?.stop();engine=nil
        if ownsSession {try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation);ownsSession=false}
    }

    private func startOutput(_ fifo:DesktopPCM) throws {
        let session=AVAudioSession.sharedInstance()
        try session.setCategory(.playback,mode:.default,options:[.mixWithOthers])
        try session.setActive(true);ownsSession=true
        let output=AVAudioEngine()
        fifo.attach(to:output)
        try output.start();engine=output
    }

    private func failed(_ id:Int64,_ message:String,_ notice:(String)->Void){
        guard ticket==id else {return}
        stop();notice(message)
    }

    func toggle(_ device:UUID?,notice:@escaping(String)->Void){
        if enabled {stop();return}
        guard let device,let route=SkyRoute.outputRoute(device) else {notice("电脑声音需要直连，请检查连接方式。");return}
        guard route.output else {notice("请更新电脑端以收听电脑声音。");return}
        let p=route.link,id=Int64.random(in:1...Int64.max)
        link=p;ticket=id;enabled=true
        task=Task { [self] in
            defer {if ticket==id {stop()}}
            do {
                try p.openSpeaker()
                let fifo=DesktopPCM()
                try startOutput(fifo)
                // Only control and failure events cross the main actor. The audio
                // worker continuously drains the peer even during UI transitions.
                reader=Task.detached(priority:.userInitiated) { [weak self] in
                    var last=ContinuousClock.now,confirmed=false
                    var failure="电脑声音播放中断，请重试。"
                    while !Task.isCancelled {
                        guard let data=try? p.readSpeaker(id,ms:120),!Task.isCancelled else {break}
                        if data.count==1 && data.first==2 {
                            failure="电脑声音采集失败，请检查电脑的音频输出和录屏权限。";break
                        }
                        if data.count>1 || data.first==1 {
                            last = .now
                            if data.count>1 {fifo.append(data)}
                            if !confirmed {
                                confirmed=true
                                Task { @MainActor [weak self] in
                                    if self?.ticket==id {self?.ready=true}
                                }
                            }
                        } else if last.duration(to:.now) > .seconds(5) {
                            failure="电脑声音连接超时，请重试。";break
                        }
                        await Task.yield()
                    }
                    guard !Task.isCancelled else {return}
                    await self?.failed(id,failure,notice)
                }
                var renewed=Date.distantPast
                while !Task.isCancelled,ticket==id {
                    guard SkyRoute.outputRoute(device) === route else {notice("直连已断开，电脑声音已关闭。");return}
                    guard engine?.isRunning==true else {throw CancellationError()}
                    if -renewed.timeIntervalSinceNow>0.65,p.requestSpeaker(id,on:true){renewed=Date()}
                    try await Task.sleep(for:.milliseconds(80))
                }
            } catch {if ticket==id {notice("电脑声音播放中断，请重试。")}}
        }
    }
}
#endif
