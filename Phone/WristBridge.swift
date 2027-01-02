import SwiftUI
import WatchConnectivity

struct WristPreferences: View {
    let owner: String
    @AppStorage private var enabled: Bool

    init(owner: String) {
        self.owner = owner
        _enabled = AppStorage(wrappedValue: false, WristBridge.preference(owner))
    }

    var body: some View {
        Section {
            Toggle(isOn: $enabled) { Label("Apple Watch", systemImage: "applewatch") }
                .onChange(of: enabled) { _, _ in WristBridge.shared.reset() }
        } footer: {
            Text("允许配对的手表查看当前电脑的 Canvas 会话、回复和审批。窗口快照与语音入口仅在 iPhone 前台远控时可用。任务通知由系统镜像。")
        }
    }
}

extension Notification.Name {
    static let wristVoice = Notification.Name("Sharkode.WristVoice")
}

@MainActor final class WristVoiceRequest {
    let pilot: Bool
    var received = false
    init(pilot: Bool) { self.pilot = pilot }
}

@MainActor final class WristBridge: NSObject, WCSessionDelegate {
    static let shared = WristBridge()
    typealias Exchange = @MainActor (ChatCall, Pairing, CloudAccount) async throws -> Snapshot
    private let exchange: Exchange
    private let identity: (@MainActor () throws -> (CloudAccount, PairedComputer))?

    init(identity: (@MainActor () throws -> (CloudAccount, PairedComputer))? = nil,
         exchange: @escaping Exchange = { query, pair, user in
             try await CloudTransport.exchange(.chat(query), pairing: pair, using: user, timeout: 10)
         }) {
        self.identity = identity
        self.exchange = exchange
        super.init()
    }
    nonisolated static func preference(_ owner: String) -> String {
        "wrist.enabled." + SentHistory.digest(owner)
    }
    weak var phone: PhoneModel?
    private struct Board {
        let id = UUID()
        let token: String
        let device: UUID
        let revision: Int?
        let instance: UUID?
        var rooms: [UUID: String] = [:]
    }
    private struct Ticket {
        let id: UUID
        let thread: ChatThread
        let question: ChatQuestion?
        let mode: WristRoom.Mode
        let revision: String?
        let watching: Bool?
        let created = ContinuousClock.now
    }
    private var board: Board?
    private var ticket: Ticket?
    private var busy = false
    private var generation = UUID()

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func reset() {
        generation = UUID()
        board = nil
        ticket = nil
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isWatchAppInstalled else { return }
        try? WCSession.default.updateApplicationContext(["reset": generation.uuidString])
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in self.reset(); self.start() }
    }
    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data, replyHandler: @escaping (Data) -> Void) {
        Task { @MainActor in
            guard !self.busy, data.count <= 8192,
                  let request = try? PropertyListDecoder().decode(WristCommand.self, from: data)
            else { replyHandler(WristReply.failure("请稍后刷新。").encoded()); return }
            self.busy = true
            defer { self.busy = false }
            do {
                let result = try await self.respond(request)
                replyHandler(result.encoded())
            } catch {
                replyHandler(WristReply.failure(String(error.localizedDescription.prefix(160))).encoded())
            }
        }
    }

    private func credentials() throws -> (CloudAccount, PairedComputer) {
        if let identity { return try identity() }
        let account: CloudAccount?
        if let phone { account = phone.account }
        else { account = SecureStore.read(CloudAccount.self, CloudAccount.storage) }
        guard let user = account else {
            throw LinkError("请解锁 iPhone 并登录 Sharkode。")
        }
        let owner = PhoneModel.library(user)
        guard !UserDefaults.standard.bool(forKey: "erase.pending." + SentHistory.digest(owner)),
              UserDefaults.standard.bool(forKey: Self.preference(owner)) else {
            throw LinkError("请在 iPhone 的 Sharkode 设置 → 通知与语音中开启 Apple Watch。")
        }
        let machines = phone?.computers ?? SecureStore.read([PairedComputer].self, owner)
        guard let machine = machines?.first, machine.pair.device != nil else { throw LinkError("请先在 iPhone 配对电脑。") }
        return (user, machine)
    }

    func respond(_ command: WristCommand) async throws -> WristReply {
        let (user, machine) = try credentials()
        guard let device = machine.pair.device else { throw LinkError("请重新配对电脑。") }
        let session = generation
        let stale = LinkError("连接或会话已变化，请刷新任务列表。")
        func check() throws {
            let (current, pc) = try credentials()
            guard session == generation, current.token == user.token, pc.pair.device == device else { throw stale }
        }
        func call(_ query: ChatCall) async throws -> (ChatPage, UUID) {
            try check()
            let result = try await exchange(query, machine.pair, user)
            try check()
            guard query.session == nil || query.session == result.instance else { throw stale }
            guard let page = result.agentPage else { throw LinkError("请更新电脑端并在「连接与隐私」中开启会话共享。") }
            return (page, result.instance)
        }
        if case .home = command {
            board = nil
            ticket = nil
            let owner = PhoneModel.library(user)
            let directory = WatchIsland.directory
            let saved = directory.owner == owner ? directory.items : SecureStore.read([WatchedWindow].self, "island/" + owner) ?? []
            let followed = saved.filter { $0.device.lowercased() == device.uuidString.lowercased() }
            var rows: [WristRow] = []
            var note: String?
            do {
                let (page, epoch) = try await call(ChatCall(op: .list, chatOptions: "includeWindows", progressiveList: true))
                let watched = Set(followed.map(\.task))
                var seen = Set<String>()
                // The first progressive page can be empty while the host scans its catalog.
                let deadline = ContinuousClock.now.advanced(by: .seconds(4))
                var candidates = page.threads
                var cursor = page.cursor
                var visited = Set<String>()
                while let next = cursor, next.hasPrefix("acp-page/"), candidates.count < 20,
                      visited.count < 4, visited.insert(next).inserted, ContinuousClock.now < deadline {
                    do {
                        let (batch, _) = try await call(ChatCall(op: .list, session: epoch, progressiveList: true, cursor: next))
                        candidates += batch.threads
                        cursor = batch.cursor
                    } catch {
                        try check()
                        guard !candidates.isEmpty else { throw error }
                        break
                    }
                }
                let replaced = Set(candidates.compactMap { $0.provider == "Antigravity ACP" ? $0.replacesLocalID : nil })
                candidates.removeAll { $0.provider == "Antigravity" && replaced.contains($0.id) }
                candidates += page.liveWindows ?? []
                let ordered = candidates.filter { seen.insert($0.id).inserted }.map { item in
                    (item.id, WristRow(id: UUID(), title: String(item.title.prefix(72)), source: String(item.agentName.prefix(32)),
                                       phase: item.phase, followed: watched.contains(ChatCall.watch(item.id))))
                }.sorted { $0.1.rank < $1.1.rank }
                var next = Board(token: user.token, device: device, revision: phone?.attachmentRevision, instance: epoch)
                for (key, row) in ordered.prefix(20) {
                    next.rooms[row.id] = key
                    rows.append(row)
                }
                board = next
                if cursor != nil || ordered.count > rows.count {
                    note = rows.isEmpty ? "电脑还在读取会话，请稍后刷新。" : "仅显示首批近期会话"
                }
            } catch {
                try check()
                note = String(error.localizedDescription.prefix(120))
                board = Board(token: user.token, device: device, revision: phone?.attachmentRevision, instance: nil)
            }
            guard let board else { throw stale }
            let active = previewAvailable(board)
            return .home(WristHome(id: board.id, computer: String(machine.displayName.prefix(60)), rows: rows,
                                   following: followed.prefix(12).map { String(($0.title ?? $0.source).prefix(64)) },
                                   note: note, preview: active ? phone?.target?.app : nil,
                                   voice: active && phone?.target?.isDisplay == true))
        }

        guard let board, board.device == device, board.token == user.token else { throw stale }
        switch command {
        case .home: throw stale
        case .picture(let key):
            guard key == board.id, previewAvailable(board), let phone,
                  let image = phone.videoFeed.displayedImage() ?? phone.picture else { throw stale }
            return try preview(image)
        case .voice(let key, let pilot):
            guard key == board.id, previewAvailable(board), phone?.target?.isDisplay == true else { throw stale }
            let request = WristVoiceRequest(pilot: pilot)
            NotificationCenter.default.post(name: .wristVoice, object: request)
            guard request.received else { throw LinkError("请回到 iPhone 主屏幕远控界面，确认语音模式可用。") }
            return .notice("已请求，请在 iPhone 查看并确认。")
        case .room(let id):
            ticket = nil
            guard let thread = board.rooms[id], let epoch = board.instance else { throw stale }
            let (page, _) = try await call(ChatCall(op: .read, thread: thread, session: epoch, offsets: [:]))
            guard let item = page.thread, item.id == thread else { throw stale }
            let question = page.question
            let field = question?.fields?.first
            let prompt = question.map { q in
                var parts = [field?.title ?? q.title, field?.question ?? q.detail]
                if !q.input { parts += q.options }
                return parts.filter { !$0.isEmpty }.joined(separator: "\n")
            }
            let labels = field?.labels ?? question?.options ?? []
            let notes = field?.notes ?? []
            let content = ([prompt ?? ""] + labels + notes).joined(separator: "\n")
            let simple = field == nil || (question?.input == true && question?.fields?.count == 1 &&
                field?.multiple == false && field?.id.isEmpty == false && notes.count <= labels.count)
            let mode: WristRoom.Mode
            if item.access != nil || item.liveID != nil || item.desktopTextOnly == true || page.partialLine == true {
                mode = .blocked("请在 iPhone 查看完整会话。")
            } else if let question {
                if !simple || question.id.isEmpty || labels.count > 8 || content.count > 1600 || content.utf8.count > 6000 || prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    mode = .blocked("请在 iPhone 查看完整请求并处理。")
                } else {
                    mode = question.input ? .answer : .approval(turnOnly: question.turnOnly == true)
                }
            } else if ["approval","input_required"].contains(item.phase) {
                mode = .blocked("请在 iPhone 处理此会话。")
            } else if (item.phase == "running" || item.turn != nil) && !(item.agentName == "Codex" && item.phase == "running") {
                mode = .blocked("任务进行中，稍后刷新。")
            } else { mode = .message }
            let lines = page.lines.filter { ["user","assistant"].contains($0.role) }.suffix(4).map {
                WristLine(user: $0.role == "user", text: $0.text.count > 800 ? "…" + $0.text.suffix(800) : $0.text)
            }
            let directory = WatchIsland.directory
            let canFollow = directory.owner == PhoneModel.library(user) && item.access == nil &&
                item.agentName != gravityDesktopProvider && item.liveID == nil && item.desktopTextOnly != true
            let watching: Bool? = canFollow ? directory.items.contains {
                $0.device == device.uuidString.lowercased() && $0.task == ChatCall.watch(item.id)
            } : nil
            let key = UUID()
            ticket = Ticket(id: key, thread: item, question: question, mode: mode, revision: page.revision, watching: watching)
            var detail = WristRoom(ticket: key, mode: mode, lines: lines, question: prompt.map { String($0.prefix(1600)) }, following: watching)
            if mode == .answer {
                detail.choices = labels.enumerated().map { index, title in
                    WristRoom.Choice(title: title, note: notes.indices.contains(index) ? notes[index] : "")
                }
            }
            return .room(detail)
        case .follow(let key, let enabled):
            guard let grant = ticket, grant.id == key, let epoch = board.instance,
                  grant.created.duration(to: .now) < .seconds(180), grant.watching == !enabled else { throw stale }
            let item = grant.thread
            let task = ChatCall.watch(item.id)
            let owner = PhoneModel.library(user)
            let pc = device.uuidString.lowercased()
            let directory = WatchIsland.directory
            let path = "watch/" + pc + "/" + task + "/"
            let target = WindowTarget(id: "chat/" + task, app: item.agentName, title: item.title, watchHandle: task)
            // A stale watch must not overwrite options already configured on iPhone.
            let status = try await user.post(path + "status", data: Data("{}".utf8), timeout: 6)
            let active = try JSONDecoder().decode([String: Bool].self, from: status)["active"]
            try check()
            guard let active, directory.owner == owner, directory.removing.isEmpty,
                  directory.items.contains(where: { $0.device == pc && $0.task == task }) == grant.watching else { throw stale }
            ticket = nil
            if active != enabled {
                if enabled {
                    let token = WatchNotifications.registration.token
                    guard !token.isEmpty else { throw LinkError("请在 iPhone 启用 Sharkode 通知后刷新。") }
                    try await CanvasReminder.arm(account: user, path: path, target: target, token: token,
                                                 options: ["completed","approval","input","failure"])
                } else {
                    _ = try await user.post(path + "cancel", data: Data("{}".utf8))
                }
                try check()
                _ = try? await call(ChatCall(op: .follow, thread: item.id, session: epoch, text: enabled ? "on" : "off"))
                try check()
            }
            WatchIsland.record(owner, pc, task, target, enabled)
            let titles = directory.items.filter { $0.device == pc }.prefix(12).map { String(($0.title ?? $0.source).prefix(64)) }
            return .followed(enabled, titles)
        case .submit(let key, let action):
            guard let grant = ticket, grant.id == key, let epoch = board.instance,
                  grant.created.duration(to: .now) < .seconds(180), grant.mode.permits(action) else { throw stale }
            ticket = nil // A lost reply must never cause a second send.
            let item = grant.thread
            let (latest, _) = try await call(ChatCall(op: .read, thread: item.id, session: epoch, offsets: [:]))
            guard let fresh = latest.thread, fresh.id == item.id, fresh.turn == item.turn,
                  fresh.phase == item.phase, latest.partialLine != true, fresh.agentName == item.agentName,
                  fresh.access == item.access, fresh.liveID == item.liveID, fresh.desktopTextOnly == item.desktopTextOnly,
                  latest.question == grant.question else { throw stale }
            let text: String
            switch action {
            case .text(let value): text = value
            case .allow: text = "accept"
            case .reject: text = "decline"
            }
            if grant.question == nil {
                guard latest.revision == grant.revision || item.turn != nil else { throw stale }
            }
            var query = ChatCall(op: grant.question == nil ? .send : .answer, thread: item.id,
                                 session: epoch, text: text, prompt: grant.question?.id ?? item.turn)
            if let field = grant.question?.fields?.first { query.answers = [field.id: text] }
            let result: ChatPage
            do { (result, _) = try await call(query) }
            catch let error as RemoteRejection { throw error }
            catch { return .notice("送达状态未知，请刷新会话核对，勿重复发送。") }
            switch result.receipt {
            case "accepted": return .notice("电脑已接收")
            case "rejected": return .failure("电脑已拒绝，请刷新会话。")
            default: return .notice("送达待确认，请刷新会话，勿重复发送。")
            }
        }
    }

    private func previewAvailable(_ board: Board) -> Bool {
        guard let phone else { return false }
        return UIApplication.shared.applicationState == .active && phone.attachmentRevision == board.revision
            && phone.online && !phone.switchingPreview && phone.picture != nil && phone.target != nil
    }

    private func preview(_ image: UIImage) throws -> WristReply {
        for edge in [640.0, 420.0, 260.0] {
            let scale = min(1, edge / max(1, image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let jpeg = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.63) { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            if jpeg.count < 46000 { return .picture(jpeg) }
        }
        throw LinkError("画面过大，请在 iPhone 查看。")
    }
}
