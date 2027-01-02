import Foundation
import CryptoKit
import VideoToolbox
import CoreImage

struct WindowTarget: Codable, Identifiable, Hashable {
    var isDisplay: Bool { id == "desktop" || id.hasPrefix("$display-") }
    let id: String
    let app: String
    let title: String
    var icon: Data? = nil
    var watchHandle: String? = nil
    var outsideCurrentSpace: Bool? = nil
}

// A sample is also the per-frame acknowledgement that the pixels are cursor-free.
// Missing coordinates mean outside the target. Never expose other window positions.
struct PointerSample: Codable, Equatable {
    var x: Double?
    var y: Double?
    var shape: String = "arrow"
    var applied: String?
}

// Positions are fractions of the captured target, not of the phone viewport.
struct LocalPointer {
    private(set) var point: CGPoint?
    private(set) var shape = "arrow"
    private var movedAt = -Double.infinity
    private var awaiting: String?
    mutating func sent(_ id: UUID) {
        if point != nil {awaiting = id.uuidString}
    }

    mutating func receive(_ sample: PointerSample?, now: Double) {
        guard let sample else { self = LocalPointer(); return }
        let age = now - movedAt
        // Independent media and input channels can be hundreds of ms apart.
        // A lost motion or another controller must not freeze reconciliation.
        if let awaiting, sample.applied?.uppercased() != awaiting, age < 1.5 {return}
        awaiting = nil
        guard let x = sample.x, let y = sample.y, (0...1).contains(x), (0...1).contains(y) else {
            if age >= 0.35 { self = LocalPointer() }
            return
        }
        // The video can still describe an earlier movement. Do not let that
        // echo compete with the finger. Reconcile even lost moves after idle.
        if let point, age < 0.35, abs(point.x-x) > 0.001 || abs(point.y-y) > 0.001 { return }
        shape = sample.shape
        if age >= 0.35 { point = CGPoint(x:x,y:y) }
    }

    mutating func project(_ gesture: Gesture, now: Double) -> Gesture {
        guard var p = point else {return gesture}
        if case let .pointerMove(x,y) = gesture {
            point = CGPoint(x:x,y:y); movedAt = now
            return gesture
        }
        guard case let .padRelative(kind, dx, dy) = gesture else {return gesture}
        switch kind {
        case "move", "dragMove":
            if kind == "dragMove" && dx == 0 && dy == 0 { return gesture }
            p.x = min(1,max(0,p.x+dx)); p.y = min(1,max(0,p.y+dy))
            point = p; movedAt = now; awaiting = nil
            return kind == "move" ? .pointerMove(p.x,p.y) : .padRelative("dragMoveTo",p.x,p.y)
        case "dragDownTo","dragMoveTo","rightDownTo":
            point=CGPoint(x:dx,y:dy); movedAt=now; awaiting=nil
            return gesture
        case "rightDown": return .padRelative("rightDownTo",p.x,p.y)
        case "dragDown": return .padRelative("dragDownTo",p.x,p.y)
        case "click": return .click(p.x,p.y)
        case "secondary": return .secondaryClick(p.x,p.y)
        case "double": return .padDouble(p.x,p.y)
        case "wheel": return .padWheel(p.x,p.y,Int(dx),Int(dy))
        default: return gesture
        }
    }
}

struct DesktopFrame: Codable {
    var pointer: PointerSample? = nil
    var id: UUID
    var jpeg: Data
    let target: String
    var avcParameterSets: [Data]? = nil
    var avcPayload: Data? = nil
    var sampledAt: Double? = nil
}

enum ConnectionPreference: String, CaseIterable {
    case auto, native, tailscale

    static let key = "remoteConnectionPreference"
    static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
    }
    var title: String {
        switch self {
        case .auto: return "全自动"
        case .native: return "原生直连优先"
        case .tailscale: return "Tailscale 优先"
        }
    }
}

// A maximum idle time for the negotiated transport, never a longer input grant.
enum BackgroundConnection: Int, CaseIterable {
    case disconnect = 0, halfMinute = 30, minute = 60, threeMinutes = 180, fiveMinutes = 300
    static let key = "backgroundConnectionSeconds"
    static var selected: Self {
        guard let seconds = UserDefaults.standard.object(forKey:key) as? Int else { return .minute }
        return Self(rawValue:seconds) ?? .minute
    }
    var title: String {
        switch self {
        case .disconnect: return "立即断开"
        case .halfMinute: return "30 秒后"
        case .minute: return "1 分钟后"
        case .threeMinutes: return "3 分钟后"
        case .fiveMinutes: return "5 分钟后"
        }
    }
}

enum RemoteQuality:String,CaseIterable {
    case auto, smooth, hd, original
    static let key="remoteVideoQuality"
    static var selected:Self { Self(rawValue:UserDefaults.standard.string(forKey:key) ?? "") ?? .auto }
    var wire:String? { self == .auto ? nil:rawValue }
    var title:String { switch self { case .auto:return "自动";case .smooth:return "流畅";case .hd:return "高清";case .original:return "原画" } }
    func compact(metered:Bool)->Bool { self == .smooth || (self == .auto && metered) }
}

enum PeerCapture {
    @TaskLocal static var localPointer = false
    @TaskLocal static var companion = false
    @TaskLocal static var quality:RemoteQuality = .auto
    @TaskLocal static var weakDirect = false
    @TaskLocal static var compactVideo = false
    @TaskLocal static var prioritizeFrames = false
    @TaskLocal static var paceVideo = false
    @TaskLocal static var relayBitrate: Int?
    @TaskLocal static var selection:UUID?
    @TaskLocal static var refreshVideo = false
    @TaskLocal static var detailed = false
    @TaskLocal static var mediaTrack = false
}
// Only these host-defined chords are shown on a paired phone. Older hosts use Esc.
enum PrivacyExitKey {
    static let choices = ["Esc", "Shift+Esc"] + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { "Ctrl+Shift+" + String($0) }
    static func normalized(_ value: String?) -> String {
        guard let value, choices.contains(value) else { return "Esc" }
        return value
    }
}

struct Snapshot: Codable {
    let instance: UUID
    let computer: String
    let inputEnabled: Bool
    var frame: DesktopFrame?
    var windows: [WindowTarget]?
    var privacyAllowed: Bool? = nil
    var privacyActive: Bool? = nil
    var privacyManualOff: Bool? = nil
    var privacyExitKey: String? = nil
    var motionFrames: [DesktopFrame]? = nil
    var supportsLivePreview: Bool? = nil
    var displayVideo:Bool?=nil
    var mediaPush:Bool? = nil
    var switchesVideoWindow:Bool? = nil
    var backgroundHold:Bool? = nil
    var videoSelection:UUID? = nil
    var supportsAttachments:Bool? = nil
    var attachmentResult:String? = nil
    var hostPlatform:String? = nil
    var directRPC:Bool? = nil
    var companionPreview:Bool? = nil
    var independentInput:Bool? = nil
    var remoteMicrophone:Bool? = nil
    var remotePilot:Bool? = nil
    var systemAudio:Bool? = nil
    var peerPointer:Bool? = nil
    var deltaVideo:Bool? = nil
    var supportsPeer: Bool? = nil
    var peerAnswer: String? = nil
    var trickleV1:Bool? = nil
    var peerUpdates:String? = nil
    var desktopBuild:Int? = nil
    var supportsVideo: Bool? = nil
    var unchanged: Bool? = nil
    var supportsMotionFrames: Bool? = nil
    var supportsMacGestures:Bool? = nil
    var supportsPointerPad: Bool? = nil
    var supportsManualInput: Bool? = nil
    var supportsCommandHold:Bool? = nil
    var supportsWindowsKeys:Bool? = nil
    var supportsRightDrag: Bool? = nil
    var supportsLiveDrag: Bool? = nil
    var supportsRelativePad: Bool? = nil
    var relayRelativePad: Bool? = nil
    var supportsFluidScroll: Bool? = nil
    var agentPage: ChatPage? = nil
    var inputReadBack: Bool?
}

enum Gesture: Codable {
    case padDrag(Double,Double,Double,Double), padRotate(Bool), padDouble(Double,Double)
    case padWheel(Double,Double,Int,Int), secondaryClick(Double,Double), spaceSwipe(String)
    case padRelative(String,Double,Double)
    case pointerMove(Double,Double)
    case manualKey(String), manualText(String)
    case click(Double, Double)
    case scroll(Double, Double, Int)
    case scrollPixels(Double, Double, Int) // signed ten-thousandths of the captured window height
    case type(String, Bool)
}

enum CommandPhase:String { case down, keep, up }
extension Gesture {
    static func command(_ phase:CommandPhase,_ id:UUID)->Gesture {
        .manualKey("command."+phase.rawValue+"."+id.uuidString)
    }
    var commandHold:(CommandPhase,UUID)? {
        guard case .manualKey(let key)=self,key.hasPrefix("command.") else{return nil}
        let parts=key.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count==3,let phase=CommandPhase(rawValue:String(parts[1])),let id=UUID(uuidString:String(parts[2])) else{return nil}
        return (phase,id)
    }

    var isProjectedMotion: Bool {
        switch self {
        case .pointerMove, .padRelative("dragMoveTo",_,_): return true
        default: return false
        }
    }
    var isPointerMotion:Bool {
        switch self {case .pointerMove, .padRelative("move",_,_): return true;default:return false}
    }
    // Continuous deltas still require receipts on the wire, unlike plain pointer motion.
    var isContinuousDelta: Bool {
        switch self {
        case .scrollPixels, .padWheel, .padRelative("wheel", _, _), .padRelative("dragMove", _, _), .padRelative("dragMoveTo", _, _):
            return true
        default: return false
        }
    }
    var isPrimaryClick:Bool {
        switch self {case .click,.padRelative("click",_,_):return true;default:return false}
    }
}
struct DesktopAction: Codable {
    let id: UUID
    let instance: UUID
    let frame: UUID
    let gesture: Gesture
    var focus: UUID?
}

struct AttachmentPacket: Codable {
    let id: UUID
    let instance: UUID
    let window: String
    var windowTitle: String? = nil
    let name: String
    let size: Int64
    let offset: Int64
    let operation: String
    var bytes: Data?
}
enum Request: Codable { case chat(ChatCall); case privacyScreen(UUID, UUID, String); case attachment(AttachmentPacket); case detailedWindow(String,Double), peerOffer(UUID,String), peerCandidates(UUID,String), peerLease(UUID), status, screen, windows, window(String), readingWindow(String, Double), videoWindow(String, Double), openPreview(String, UUID, quality:String? = nil, localPointer:Bool? = nil), revealWindow(String), control(DesktopAction) }
enum Reply: Codable { case state(Snapshot), rejected(String) }

struct LinkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum SharkodeService {
    static let activeHost = "gateway.example.invalid"
    static let previousHost = "legacy.example.invalid"
    // The first production endpoint is also the original local keychain namespace.
    static let originalHost = "192.0.2.45"
    static func host(_ stored: String, port: UInt16) -> String {
        if port == 443 && [originalHost, "preview.example.invalid", previousHost, activeHost].contains(stored.lowercased()) {
            return activeHost
        }
        return stored
    }
}

struct Pairing: Codable {
    var serviceHost: String { SharkodeService.host(host, port: port) }
    let host: String
    let port: UInt16
    let secret: Data
    var device: UUID?
    var claim: String?

    var link: String {
        var parts = URLComponents()
        parts.scheme = "sharkode"
        parts.host = serviceHost
        parts.port = Int(port)
        if let device { parts.queryItems = [URLQueryItem(name: "device", value: device.uuidString.lowercased())] }
        if let claim { parts.queryItems?.append(URLQueryItem(name: "claim", value: claim)) }
        parts.fragment = secret.base64EncodedString()
        return parts.string ?? ""
    }
    init(host: String, port: UInt16, secret: Data) {
        self.host = host
        self.port = port
        self.secret = secret
    }
    init(link: String) throws {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["sharkode", "pulselink"].contains(parts.scheme?.lowercased() ?? ""), let host = parts.host, !host.isEmpty,
              let number = parts.port, let port = UInt16(exactly: number), port > 0,
              let encoded = parts.fragment, let secret = Data(base64Encoded: encoded), secret.count == 32
        else { throw LinkError("配对信息无效，请重新扫描电脑上的二维码。") }
        self.init(host: host, port: port, secret: secret)
        if let cloud = parts.queryItems?.first(where: { $0.name == "device" }) {
            guard let value = cloud.value, let id = UUID(uuidString: value) else { throw LinkError("账号设备标识无效。") }
            device = id
            claim = parts.queryItems?.first(where: { $0.name == "claim" })?.value
        }
        guard device != nil else { throw LinkError("请在电脑端打开「绑定设备」，扫描新的账号绑定码。") }
    }
    static func newKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}

// Decode keyframe-prefixed batches off the UI thread. Reference frames may
// already have been shown; they still need decoding for inter-frame prediction.
enum WindowVideoSample {
    // Match the original-quality encoder and the AVCC transport ceiling.
    static let maxEdge: Int32 = 4096
    static let maxUnitBytes = 1_500_000
    static func format(_ sets:[Data]) throws -> CMVideoFormatDescription {
        guard sets.count == 2, sets.allSatisfy({ !$0.isEmpty && $0.count < 4096 }) else { throw LinkError("视频参数无效。") }
        var description: CMVideoFormatDescription?
        let created = sets[0].withUnsafeBytes { sps in sets[1].withUnsafeBytes { pps in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                parameterSetPointers: [sps.bindMemory(to: UInt8.self).baseAddress!, pps.bindMemory(to: UInt8.self).baseAddress!],
                parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        } }
        guard created == noErr, let description else { throw LinkError("视频格式无效。") }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        guard size.width > 0, size.height > 0, max(size.width, size.height) <= maxEdge else { throw LinkError("视频尺寸无效。") }
        return description
    }
    static func make(_ bytes:Data, format:CMVideoFormatDescription, captured:Double) throws -> CMSampleBuffer {
        guard !bytes.isEmpty, bytes.count <= maxUnitBytes else {throw LinkError("视频帧不完整。")}
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr, let block else {
            throw LinkError("无法读取视频数据。")
        }
        let status = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(seconds: captured, preferredTimescale: 60000), decodeTimeStamp: .invalid)
        guard status == noErr, CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { throw LinkError("无法读取视频帧。") }
        return sample
    }
}

actor WindowVideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameters: [Data]?
    private let context = CIContext(options: [.cacheIntermediates: false])
    // VideoToolbox invokes the output handler before returning when asynchronous
    // decoding is disabled. The lock also covers the framework's callback thread.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?
        var pixels: CVPixelBuffer? {
            get { lock.withLock { buffer } }
            set { lock.withLock { buffer = newValue } }
        }
    }

    func decode(_ frame: DesktopFrame, render: Bool) throws -> CGImage? {
        let pixels=try decodePixels(frame)
        guard render else{return nil}
        let image=CIImage(cvPixelBuffer:pixels)
        return context.createCGImage(image,from:image.extent)
    }
    func decodePixels(_ frame: DesktopFrame) throws -> CVPixelBuffer {
        if let sets = frame.avcParameterSets, sets != parameters { try configure(sets) }
        guard let session, let format, let bytes = frame.avcPayload else {
            throw LinkError("视频帧不完整。")
        }
        let sample = try WindowVideoSample.make(bytes, format: format, captured:frame.sampledAt ?? 0)
        let result = Output()
        let decoded = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, pixels, _, _ in
            if status == noErr { result.pixels = pixels }
        }
        guard decoded == noErr, let pixels = result.pixels else { throw LinkError("视频解码暂不可用。") }
        return pixels
    }

    private func configure(_ sets: [Data]) throws {
        let description = try WindowVideoSample.format(sets)
        var next: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &next) == noErr, let next else {
            throw LinkError("视频解码器未就绪。")
        }
        if let session { VTDecompressionSessionInvalidate(session) }
        // Prefer interactive decode latency when the selected decoder supports it.
        VTSessionSetProperty(next, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        parameters = sets
        session = next
    }
}

/// Only compare *elapsed* times. This runs independently for each reader
/// and presentation loop. A stationary screen advances both clocks equally.
struct VideoDeliveryClock {
    private var anchor: (capture: Double, arrival: Double)?
    private var previous: Double?
    private var lateSince: Double?

    mutating func behind(capture: Double?, arrival: Double) -> Bool {
        guard let capture, capture.isFinite, arrival.isFinite else {
            self = Self()
            return false
        }
        defer { previous = capture }
        guard let base = anchor, let previous, capture > previous, arrival >= base.arrival else {
            anchor = (capture, arrival)
            lateSince = nil
            return false
        }
        let extra = (arrival - base.arrival) - (capture - base.capture)
        // Rebase on a faster path, a lasting latency change or clock drift.
        // Never keep doing catch-up reads indefinitely on a slower link.
        if extra <= 0 || arrival - (lateSince ?? arrival) >= 3 ||
           (lateSince == nil && extra < 0.12 && arrival - base.arrival >= 10) {
            anchor = (capture, arrival)
            lateSince = nil
        } else if extra >= 0.12 {
            if lateSince == nil { lateSince = arrival }
        } else if extra < 0.04 {
            lateSince = nil
        }
        return lateSince != nil
    }
}

/// Compare capture intervals, never the absolute clocks of two different devices.
struct RemoteFrameClock {
    private var lastCapture:Double?
    private var next=ContinuousClock.now
    mutating func deadline(for capture:Double)->ContinuousClock.Instant {
        let now=ContinuousClock.now
        if let previous=lastCapture, capture>previous, capture-previous<0.15 {
            next += .seconds(capture-previous)
            if next < now - .milliseconds(35) || next > now + .milliseconds(90) { next=now }
        }else {next=now}
        lastCapture=capture
        return next
    }
}

// Mic packets have a 700-byte ceiling. A page carries 17 bytes of session
// header, kind, index, count and an 8-byte digest. Decode UTF-8 only at EOF.
enum PilotReplyPages {
    static let size = 660
    static func encode(_ text: String, kind: UInt8, page: UInt8?) -> Data {
        let bytes = Data(text.utf8)
        if bytes.count <= size { return Data([kind]) + bytes }
        guard let page else {
            var end = size
            while bytes[end] & 0xc0 == 0x80 { end -= 1 }
            return Data([kind]) + bytes.prefix(end) + Data("…".utf8)
        }
        guard bytes.count <= size * 255 else { return Data([35])+Data("回复过长，请在电脑查看完整内容".utf8) }
        let count = (bytes.count+size-1)/size
        let index = Int(page) < count ? Int(page) : 0
        let tag = Data(SHA256.hash(data:bytes).prefix(8))
        return Data([37,kind,UInt8(index),UInt8(count)]) + tag + bytes.dropFirst(index*size).prefix(size)
    }
    struct Reader {
        private var tag = Data()
        private var body = Data()
        private(set) var next: UInt8 = 0
        mutating func read(_ packet: Data) -> (UInt8,String)? {
            let p = [UInt8](packet)
            guard p.count >= 13, p.count <= 12+size, p[0] == 37, (34...36).contains(p[1]),
                  p[2] < p[3], p[2]+1 == p[3] || p.count == size+12 else { return nil }
            let key = Data([p[1],p[3]]) + Data(p[4..<12])
            if key != tag { self = Reader(); tag = key }
            guard p[2] == next else { return nil }
            body.append(contentsOf:p.dropFirst(12))
            next += 1
            guard next == p[3] else { return nil }
            defer { self = Reader() }
            guard Data(SHA256.hash(data:body).prefix(8)) == Data(p[4..<12]),
                let text = String(data:body,encoding:.utf8) else { return nil }
            return (p[1],text)
        }
    }
}

// MARK: - Agent conversations


struct ChatCall: Codable {
  enum Operation: String, Codable {
    case list, create, read, send, interrupt, answer, receipt, follow
  }
  let op: Operation
  var thread = ""
  var session: UUID?
  var id = UUID()
  var text = ""
  var prompt: String?
  var answers: [String:String]?
  var before: String?
  var timeline: Bool?
  var searchText: String?
  var chatOptions: String?
  var progressiveList: Bool?
  var modelID: String?
  var effort: String?
  var fileIDs: [UUID]?
  var macIDs: [UUID]?
  var folderID: UUID?
  var revision: String?
  var eventCursor: String?
  var cursor: String?
  var offsets: [String: ChatPosition]?
  var workspace:String?
  var provider:String?
  static func watch(_ thread: String) -> String {
    SHA256.hash(data: Data(("sharkode.codex/" + thread).utf8)).prefix(16).map {
      String(format: "%02x", $0)
    }.joined()
  }
}
struct ChatThread: Codable, Identifiable {
  let id: String
  var title: String
  var preview: String
  var updated: Int
  var phase = "idle"
  var owned = false
  var turn: String?
  var provider:String?
  var workspace:String?
  var project:String?
  var access:String?
  var canSearch:Bool?
  var desktopTextOnly:Bool?
  var liveID:String?
  var replacesLocalID:String?
  var agentName:String {provider ?? "Codex"}
  var label:String { [agentName,project,access].compactMap{$0}.joined(separator:" · ") }
}
struct ChatPosition: Codable {
  let count: Int
  let digest: Data
  init(_ text: String) {
    count = text.utf8.count
    digest = Data(SHA256.hash(data: Data(text.utf8)).prefix(12))
  }
  func matches(_ text: String) -> Bool {
    count > 0 && count <= text.utf8.count
      && digest == Data(SHA256.hash(data: Data(text.utf8.prefix(count))).prefix(12))
  }
}
struct ChatLine: Codable, Identifiable {
  let id, role: String
  var text: String
  var offset: Int?
}
struct ChatField: Codable, Identifiable, Equatable {
  let id, title, question: String
  let labels, notes: [String]
  let multiple: Bool
}
struct ChatQuestion: Codable, Identifiable, Equatable {
  let id, title, detail: String
  var options: [String] = []
  var input = false
  var fields: [ChatField]?
  var turnOnly: Bool?
}
struct AgentProject:Codable,Identifiable,Hashable {
  let id:String
  let name:String
}
struct ChatModelChoice: Codable, Identifiable {
  let id: String
  let name: String
  var efforts: [String] = []
  var images = true
}
struct ChatFileChoice: Codable, Identifiable {
  let id: UUID
  let name: String
  var directory: Bool?
  var bytes: Int?
}
struct ChatPage: Codable {
  var waitingForDesktop: Bool?
  var liveWindows:[ChatThread]?
  var models: [ChatModelChoice]?
  var configuredModel: String?
  var configuredEffort: String?
  var chosenFiles: [ChatFileChoice]?
  var workspaces:[AgentProject]?
  var providers:[String]?
  var detected:[String]?

  var project = ""
  var threads: [ChatThread] = []
  var thread: ChatThread?
  var lines: [ChatLine] = []
  var question: ChatQuestion?
  var revision: String?
  var searchBefore: String?
  var partialLine: Bool?
  var eventCursor: String?
  var more = false
  var cursor: String?
  var receipt: String?
  var note: String?
}
