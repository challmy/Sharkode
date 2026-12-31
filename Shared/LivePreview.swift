import Foundation

// Each viewer is authenticated for one host, window request and relay session.
struct RelayPlayback {
    private var started = false
    private var lastSample = -Double.infinity

    mutating func accept(_ frame: DesktopFrame) -> Bool {
        guard let time = frame.sampledAt, time.isFinite, time > lastSample else { return false }
        if let payload = frame.avcPayload {
            guard !payload.isEmpty else { return false }
            started = true
        } else {
            guard started, !frame.jpeg.isEmpty else { return false }
        }
        lastSample = time
        return true
    }
}

// Match the Android input lane. Expand only after three consistently
// delayed receipts. Fast paths retain the original three slots.
struct MotionWindow {
    private var samples = [0.0,0.0,0.0]
    private var next = 0
    private var baseline:Double { min(samples[0],samples[1],samples[2]) }
    var limit:Int { min(8,max(3,1+Int(baseline / 0.033))) }
    mutating func record(_ elapsed:Double) {
        samples[next] = elapsed > 0 && elapsed <= 0.350 ? elapsed : 0
        next = (next+1)%samples.count
    }
    func shouldWait(count:Int,bytes:Int,oldestAge:Double)->Bool {
        // Keep the byte ceiling even on high RTT. Do not grow an unbounded
        // video queue when feedback stops or the network deteriorates.
        count >= limit || bytes >= 56*1024 || oldestAge >= min(0.35,max(0.18,baseline+0.06))
    }
}

// Back off quickly on congested relay paths. Recover gradually only while
// acknowledgements continue to arrive, never just because the screen is idle.
struct RelayVideoBudget {
    private(set) var rate: Int
    private var ceiling: Int
    mutating func applyEconomyHint() {
        ceiling = 550_000
        rate = min(rate, ceiling)
    }
    init(automatic: Bool = true) {
        rate = automatic ? 900_000 : 1_200_000
        ceiling = automatic ? 1_050_000 : 1_650_000
    }
    private var changed = -Double.infinity
    private var healthySince: Double?
    mutating func observe(seconds: Double, now: Double) {
        if seconds > 0.25 {
            healthySince = nil
            if now - changed >= 0.8 {
                rate = max(550_000, rate * 2 / 3)
                changed = now
            }
        } else if seconds < 0.15 {
            if let start = healthySince, now - start >= 3 {
                rate = min(ceiling, rate + 150_000)
                changed = now
                healthySince = now
            } else if healthySince == nil { healthySince = now }
        } else { healthySince = nil }
    }
}

private enum PreviewMessage: Codable {
    case frames(Snapshot), input(DesktopAction), receipt(UUID, String?), seen(Double)
}

private extension Gesture {
    func isPreviewInput(localPointer: Bool) -> Bool {
        switch self {
        case .padWheel, .padDouble, .secondaryClick: return localPointer
        case .padRelative, .pointerMove, .click, .scrollPixels: return true
        default: return false
        }
    }
}

private struct PreviewWire {
    let session: UUID
    let pairing: Pairing
    let socket: URLSessionWebSocketTask
    let host: Bool

    init(account: CloudAccount, pairing: Pairing, session: UUID, host: Bool) throws {
        guard let device = pairing.device else { throw LinkError("设备尚未绑定。") }
        var parts = URLComponents()
        parts.scheme = "wss"; parts.host = account.serviceHost; parts.port = Int(account.port)
        parts.path = "/v1/preview/\(device.uuidString.lowercased())/\(session.uuidString.lowercased())/" + (host ? "host" : "viewer")
        guard let url = parts.url else { throw LinkError("实时连接地址无效。") }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.networkServiceType = .responsiveData
        request.setValue("Bearer " + account.token, forHTTPHeaderField: "Authorization")
        request.setValue("1", forHTTPHeaderField: "X-Sharkode-Meter")
        request.setValue(CloudAccount.routeClient, forHTTPHeaderField:"X-Sharkode-Client")
        #if canImport(SharkPeer)
        if host { request.setValue("yes", forHTTPHeaderField:"X-Sharkode-Peer") }
        #endif
        self.session = session
        self.pairing = pairing
        self.host = host
        socket = CloudAccount.client.webSocketTask(with: request)
        socket.maximumMessageSize = 3_500_000
        socket.resume()
    }

    private func direction(host: Bool) -> String { "preview/\(session.uuidString)/" + (host ? "host" : "viewer") }

    func send(_ message: PreviewMessage) async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let packet = try CloudPacket.sealBytes(encoder.encode(message), id: UUID(), pairing: pairing, direction: direction(host: host))
        try await socket.send(.data(try encoder.encode(packet)))
    }

    func receive() async throws -> PreviewMessage {
        guard case .data(let data) = try await socket.receive() else { throw LinkError("实时连接格式无效。") }
        let packet = try PropertyListDecoder().decode(CloudPacket.self, from: data)
        let payload = try packet.openBytes(pairing: pairing, direction: direction(host: !host))
        return try PropertyListDecoder().decode(PreviewMessage.self, from: payload)
    }

    func close() { socket.cancel(with: .goingAway, reason: nil) }
}

@MainActor
final class PreviewPublisher {
    private var task: Task<Void, Never>?
    private var wire: PreviewWire?

    func stop() { task?.cancel(); wire?.close(); wire = nil; task = nil }

    func start(window: String, localPointer:Bool = false, quality:RemoteQuality = .auto, session: UUID, pairing: Pairing, account: CloudAccount,
               handle: @escaping @MainActor (Request) async -> Reply) throws {
        stop()
        let channel = try PreviewWire(account: account, pairing: pairing, session: session, host: true)
        wire = channel
        task = Task {
            let stream = PublisherSession(channel: channel, window: window, handle: handle)
            await PeerCapture.$localPointer.withValue(localPointer) {
                await PeerCapture.$quality.withValue(quality) { await stream.run() }
            }
        }
    }

    @MainActor private final class PublisherSession {
        let channel: PreviewWire
        let window: String
        let handle: @MainActor (Request) async -> Reply
        var lastSeen = 0.0
        var lastContact = Date()
        var frameIDs: [UUID: Double] = [:]

        init(channel: PreviewWire, window: String, handle: @escaping @MainActor (Request) async -> Reply) {
            self.channel = channel; self.window = window; self.handle = handle
        }

        func run() async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await PeerCapture.$compactVideo.withValue(PeerCapture.quality.compact(metered:true)) { try await self.publish() } }
                group.addTask { try? await self.inputs() }
                _ = await group.next()
                channel.close(); group.cancelAll()
            }
        }

        func inputs() async throws {
            while !Task.isCancelled {
                let message = try await channel.receive()
                lastContact = Date()
                switch message {
                case .seen(let time):
                    if time.isFinite { lastSeen = max(lastSeen, time) }
                case .input(let action):
                    guard action.gesture.isPreviewInput(localPointer:PeerCapture.localPointer), frameIDs[action.frame] != nil else {
                        try await channel.send(.receipt(action.id, "请在新画面上操作。")); continue
                    }
                    let reply = await handle(.control(action))
                    if case .rejected(let reason) = reply { try await channel.send(.receipt(action.id, reason)) }
                    else { try await channel.send(.receipt(action.id, nil)) }
                default: throw LinkError("实时输入格式无效。")
                }
            }
        }

        func publish() async throws {
            var cursor = 0.0
            var stillAt = Date.distantPast
            var lastSent = Date.distantPast
            var outstanding: [(stamp:Double, bytes:Int, sent:Double)] = []
            var pacing = MotionWindow()
            let automatic = PeerCapture.quality == .auto
            var budget = RelayVideoBudget(automatic: automatic)
            var awaitingProfile = automatic
            while !Task.isCancelled {
                guard Date().timeIntervalSince(lastContact) < 8 else { return }
                if awaitingProfile, let response = channel.socket.response as? HTTPURLResponse {
                    if response.value(forHTTPHeaderField: "X-Sharkode-Relay-Profile") == "economy" {
                        budget.applyEconomyHint()
                    }
                    awaitingProfile = false
                }
                let tick = ProcessInfo.processInfo.systemUptime
                if let ack = outstanding.last(where:{ $0.stamp <= lastSeen }) {
                    pacing.record(tick-ack.sent)
                    budget.observe(seconds:tick-ack.sent,now:tick)
                    outstanding.removeAll { $0.stamp <= lastSeen }
                }
                // Bound queued encoded data as well as packet count. A large
                // keyframe should not carry several stale batches behind it.
                if let oldest = outstanding.first,
                   pacing.shouldWait(count:outstanding.count, bytes:outstanding.reduce(0,{ $0+$1.bytes }),
                                     oldestAge:tick-oldest.sent) {
                    try await Task.sleep(for:.milliseconds(4))
                    continue
                }
                let response = await PeerCapture.$relayBitrate.withValue(budget.rate) {
                    await handle(.videoWindow(window, cursor))
                }
                guard case .state(var state) = response else { return }
                if state.unchanged == true {
                    // Modern Mac capture renews a static frame itself. A JPEG
                    // inserted into AVC would invalidate the decoder references.
                    if state.mediaPush == true && cursor > 0 && Date().timeIntervalSince(lastSent) < 3.5 { continue }
                    // A real recapture renews the input token even after a long quiet period.
                    let now = Date()
                    if now.timeIntervalSince(lastSent) < 0.45 || now.timeIntervalSince(stillAt) < 2.8 { continue }
                    guard case .state(let still) = await handle(.window(window)) else { return }
                    state = still; stillAt = now
                } else { stillAt = .distantPast }
                guard let newest = state.frame, let time = newest.sampledAt, time > cursor else { continue }
                var frames = (state.motionFrames ?? []) + [newest]
                // Ordered delivery preserves decoder references between messages. If
                // capture skipped over our cursor, restart from the included keyframe.
                if let index = frames.firstIndex(where: { $0.sampledAt == cursor }) {
                    frames = Array(frames.dropFirst(index + 1))
                }
                if let key = frames.lastIndex(where:{ $0.avcParameterSets != nil }), key > 0 {
                    frames.removeFirst(key)
                }
                guard let last = frames.popLast() else { continue }
                state.frame = last; state.motionFrames = frames
                let oldest = ProcessInfo.processInfo.systemUptime - 6
                frameIDs = frameIDs.filter { $0.value >= oldest }
                for frame in frames + [last] { frameIDs[frame.id] = frame.sampledAt }
                let sentAt = ProcessInfo.processInfo.systemUptime
                try await channel.send(.frames(state))
                HostVideoPath.record("服务器中继")
                let bytes = (frames+[last]).reduce(0) { $0 + ($1.avcPayload?.count ?? $1.jpeg.count) }
                cursor = time; outstanding.append((time,bytes,sentAt)); lastSent = Date()
            }
        }
    }
}

// One deadline covers both the WebSocket write and its receipt. Async sends
// can stall while incoming video stays healthy, so the media watchdog alone
// cannot release input waiters. Never replay a command of uncertain outcome.
@MainActor
final class RelayInputQueue {
    private final class Entry {
        let continuation: CheckedContinuation<Void, Error>
        var writer: Task<Void, Never>?
        var timer: Task<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    }
    private var entries: [UUID: Entry] = [:]
    private let closeWire: () -> Void
    private var closed = false

    init(close: @escaping () -> Void) { closeWire = close }

    func send(_ id: UUID, awaitReceipt: Bool, timeout: Duration = .seconds(3),
              write: @escaping @MainActor () async throws -> Void) async throws {
        try Task.checkCancellation()
        guard !closed, entries[id] == nil else { throw LinkError("实时连接不可用。") }
        let deadline = ContinuousClock.now + timeout
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let entry = Entry(continuation)
                entries[id] = entry
                entry.timer = Task {
                    do { try await Task.sleep(until: deadline, clock: .continuous) }
                    catch { return }
                    abort(id, LinkError("电脑未及时确认操作，请查看当前画面。"))
                }
                entry.writer = Task {
                    do {
                        try Task.checkCancellation()
                        try await write()
                        guard let pending = entries[id], !Task.isCancelled else { return }
                        pending.writer = nil
                        if !awaitReceipt { finish(id) }
                    } catch {
                        if !Task.isCancelled { close(error) }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in self.abort(id, CancellationError()) }
        }
    }

    private func abort(_ id: UUID, _ error: Error) {
        guard let entry = entries[id] else { return }
        // Interrupt an outstanding socket write. A late receipt alone does
        // not require tearing down an otherwise healthy video stream.
        if entry.writer != nil { close(error) }
        else { finish(id, error) }
    }

    func finish(_ id: UUID, _ error: Error? = nil) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.timer?.cancel()
        entry.writer?.cancel()
        if let error { entry.continuation.resume(throwing: error) }
        else { entry.continuation.resume() }
    }

    func close(_ error: Error = LinkError("实时连接已断开。")) {
        guard !closed else { return }
        closed = true
        closeWire()
        for id in Array(entries.keys) { finish(id, error) }
    }
}

@MainActor
final class PreviewViewer {
    private static var viewers = [UUID: PreviewViewer]()
    private let channel: PreviewWire
    private lazy var inputs = RelayInputQueue { [channel] in channel.close() }
    private var prefix: [DesktopFrame] = []
    private var pendingMoves = [UUID:Double]()
    private var motionWindow = MotionWindow()
    private var lastMedia = ContinuousClock.now
    private var mediaExpired = false
    private var relativeInput = false
    private var localPointer = false
    private var displayedIDs = Set<UUID>()
    private var recentIDs: [UUID] = []

    static func input(_ action: DesktopAction, device: UUID?) async throws -> Bool {
        guard let device, let viewer = viewers[device], action.gesture.isPreviewInput(localPointer:viewer.localPointer), viewer.displayedIDs.contains(action.frame) else { return false }
        if case .padRelative = action.gesture, !viewer.relativeInput { return false }
        if (action.gesture.isPointerMotion || action.gesture.isContinuousDelta), viewer.pendingMoves.count < viewer.motionWindow.limit {
            viewer.pendingMoves[action.id]=ProcessInfo.processInfo.systemUptime
            do {
                try await viewer.inputs.send(action.id, awaitReceipt: false) { [channel = viewer.channel] in
                    try await channel.send(.input(action))
                }
            }
            catch {viewer.pendingMoves.removeValue(forKey:action.id);throw error}
            return true
        }
        try await viewer.inputs.send(action.id, awaitReceipt: true) { [channel = viewer.channel] in
            try await channel.send(.input(action))
        }
        return true
    }

    init(account: CloudAccount, pairing: Pairing, session: UUID) throws {
        channel = try PreviewWire(account: account, pairing: pairing, session: session, host: false)
    }

    #if os(iOS)
    func measurePing(_ reply: @escaping @MainActor (Int) -> Void) {
        let start = ProcessInfo.processInfo.systemUptime
        channel.socket.sendPing { error in
            guard error == nil else {return}
            let ms = max(1,Int(((ProcessInfo.processInfo.systemUptime-start)*1000).rounded()))
            Task { @MainActor in reply(ms) }
        }
    }
    #endif
    func close() { inputs.close() }

    private func nextMessage() async throws -> PreviewMessage {
        do {return try await channel.receive()}
        catch {
            try Task.checkCancellation()
            // Closing a stalled socket often reports cancellation. Distinguish
            // the media deadline from a user leaving or changing windows.
            if mediaExpired {throw URLError(.timedOut)}
            throw error
        }
    }

    func consume(expectedInstance:UUID? = nil, _ yield: (Snapshot) async throws -> Void) async throws {
        guard let device = channel.pairing.device else { return }
        Self.viewers[device] = self
        defer {
            inputs.close()
            if Self.viewers[device] === self { Self.viewers[device] = nil }
            pendingMoves.removeAll()
        }
        // A socket can still receive receipts after its video publisher has stalled.
        var playback = RelayPlayback()
        lastMedia = .now
        let watchdog = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(1)) } catch {return}
                if lastMedia.duration(to:.now) >= .seconds(6) { mediaExpired=true;channel.close();return }
            }
        }
        defer {watchdog.cancel()}
        var awaitingKeyframeSince: ContinuousClock.Instant?
        try await withTaskCancellationHandler {
            while !Task.isCancelled {
                switch try await nextMessage() {
                case .frames(var state):
                    guard let last = state.frame, let time = last.sampledAt else { throw LinkError("实时画面无效。") }
                    guard time.isFinite else {throw LinkError("实时画面无效。")}
                    if let expectedInstance, state.instance != expectedInstance {
                        throw URLError(.networkConnectionLost)
                    }
                    localPointer = last.pointer != nil
                    relativeInput = state.hostPlatform != "windows" || state.relayRelativePad == true
                    let frames = (state.motionFrames ?? []) + [last]
                    for frame in frames {
                        if frame.avcPayload == nil || frame.avcParameterSets != nil { prefix.removeAll(keepingCapacity: true) }
                        if frame.avcPayload != nil, !prefix.isEmpty || frame.avcParameterSets != nil {
                            prefix.append(frame)
                            if prefix.count > 128 { prefix.removeAll(keepingCapacity:true) }
                        }
                        recentIDs.append(frame.id); displayedIDs.insert(frame.id)
                    }
                    if recentIDs.count > 160 {
                        for id in recentIDs.prefix(recentIDs.count-160) { displayedIDs.remove(id) }
                        recentIDs.removeFirst(recentIDs.count-160)
                    }
                    if last.avcPayload != nil {
                        guard !prefix.isEmpty else {
                            // Acknowledge skipped batches so the host can send the next keyframe.
                            let since = awaitingKeyframeSince ?? .now
                            awaitingKeyframeSince = since
                            if since.duration(to:.now) > .seconds(5) { throw URLError(.timedOut) }
                            try await channel.send(.seen(time))
                            continue
                        }
                        // Restore the decoder prefix locally: AsyncStream may drop a batch.
                        state.motionFrames = Array(prefix.dropLast())
                    }
                    // A pre-video still or repeated timestamp is not progress.
                    // Acknowledge it without keeping a stalled stream alive.
                    if expectedInstance != nil && !playback.accept(last) {
                        try await channel.send(.seen(time))
                        continue
                    }
                    lastMedia = .now
                    awaitingKeyframeSince=nil
                    try await yield(state)
                    try await channel.send(.seen(time))
                case .receipt(let id, let error):
                    if let sent=pendingMoves.removeValue(forKey:id) {
                        motionWindow.record(error == nil ? ProcessInfo.processInfo.systemUptime-sent : 0)
                        // A rejected preview token must not be retried against a new window.
                        if error != nil { displayedIDs.removeAll(); recentIDs.removeAll() }
                        continue
                    }
                    inputs.finish(id, error.map { LinkError($0) })
                default: throw LinkError("实时画面格式无效。")
                }
            }
        } onCancel: { [channel] in channel.close() }
    }
}
