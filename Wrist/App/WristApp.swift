import SwiftUI
import WatchConnectivity
import WidgetKit
import WatchKit

@MainActor final class WristStore: NSObject, ObservableObject, WCSessionDelegate {
    @Published private(set) var board: WristHome?
    @Published private(set) var detail: WristRoom?
    @Published private(set) var photo: UIImage?
    @Published private(set) var loading = false
    @Published var message: String?
    @Published var selected: UUID?
    @Published var showPhoto = false
    @Published var draft = ""
    @Published private(set) var refreshed: Date?
    private var pending: UUID?
    private var pendingRow: UUID?
    private var timer: Task<Void, Never>?
    private var connecting: Task<Void, Never>?
    private var active = false
    private var started = false

    func resume() {
        guard !active else { return }
        active = true
        guard WCSession.isSupported() else { message = "请配对 iPhone。"; return }
        let session = WCSession.default
        if !started {
            started = true
            session.delegate = self
        }
        reload()
    }

    func clear() {
        connecting?.cancel()
        connecting = nil
        timer?.cancel()
        pending = nil
        pendingRow = nil
        loading = false
        selected = nil
        board = nil
        refreshed = nil
        detail = nil
        photo = nil
        showPhoto = false
        draft = ""
        message = nil
    }

    func suspend() {
        active = false
        clear()
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            guard self.active, self.pending == nil else { return }
            if state == .activated {
                if session.isReachable { self.connected() }
            } else {
                self.connecting?.cancel()
                self.connecting = nil
                self.loading = false
                self.message = "请打开 iPhone 上的 Sharkode，再刷新。"
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            if session.isReachable { self.connected() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String : Any]) {
        Task { @MainActor in
            self.clear()
            GlanceState.current = nil
            WidgetCenter.shared.reloadAllTimelines()
            if self.active { self.reload() }
        }
    }

    func reload() {
        guard active, !loading else { return }
        clear()
        let session = WCSession.default
        if session.activationState == .activated && session.isReachable {
            connected()
            return
        }
        // The paired phone may become reachable just after activation.
        loading = true
        connecting = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self, self.active, self.pending == nil else { return }
            self.connecting = nil
            self.loading = false
            self.message = "暂时无法连接 iPhone。请检查配对并打开手机上的 Sharkode。"
        }
        if session.activationState != .activated { session.activate() }
    }

    private func connected() {
        guard active, board == nil, pending == nil, WCSession.default.activationState == .activated else { return }
        connecting?.cancel()
        connecting = nil
        loading = false
        send(.home)
    }

    func open(_ id: UUID) {
        guard !loading else { return }
        if id != selected { draft = "" }
        selected = id
        detail = nil
        send(.room(id))
    }

    func send(_ request: WristCommand) {
        guard !loading, active else { return }
        message = nil
        let session = WCSession.default
        guard session.activationState == .activated else {
            message = "请返回列表刷新后重试。"
            session.activate()
            return
        }
        guard session.isReachable else { message = "暂时无法连接 iPhone。请确认两台设备已连接，并打开手机上的 Sharkode。"; return }
        guard let bytes = try? PropertyListEncoder().encode(request), bytes.count <= 8192 else {
            message = "请缩短内容后再试。"; return
        }
        let id = UUID()
        pending = id
        pendingRow = selected
        loading = true
        let uncertain: String
        switch request {
        case .follow:
            uncertain = "请刷新确认关注状态。"
            detail = nil
        case .submit:
            uncertain = "送达状态未知，请刷新会话核对，勿重复发送。"
            detail = nil
        default: uncertain = "连接中断，请检查 iPhone 后刷新。"
        }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(28)) } catch { return }
            self?.finish(id, .failure(uncertain))
        }
        session.sendMessageData(bytes, replyHandler: { [weak self] data in
            let result = try? PropertyListDecoder().decode(WristReply.self, from: data)
            Task { @MainActor in self?.finish(id, result ?? .failure(uncertain)) }
        }, errorHandler: { [weak self] _ in
            Task { @MainActor in self?.finish(id, .failure(uncertain)) }
        })
    }

    private func finish(_ id: UUID, _ response: WristReply) {
        guard active, pending == id else { return }
        pending = nil
        defer { pendingRow = nil }
        timer?.cancel()
        loading = false
        switch response {
        case .failure(let error):
            message = error
            if board == nil { GlanceState.current = nil; WidgetCenter.shared.reloadAllTimelines() }
            WKInterfaceDevice.current().play(.failure)
        case .notice(let note):
            draft = ""
            message = note
            WKInterfaceDevice.current().play(.click)
        case .followed(let enabled, let titles):
            if let index = board?.rows.firstIndex(where: { $0.id == pendingRow }) {
                board?.rows[index].followed = enabled
                board?.following = titles
            }
            message = enabled ? "已关注，通知由 iPhone 镜像。" : "已取消关注。"
            WKInterfaceDevice.current().play(.success)
        case .home(let home):
            board = home
            refreshed = .now
            GlanceState.current = home.rows.isEmpty && home.note != nil ? nil :
                GlanceState(updated: .now, running: home.rows.filter { $0.phase == "running" }.count,
                            waiting: home.rows.filter(\.urgent).count)
            WidgetCenter.shared.reloadAllTimelines()
        case .room(let room):
            detail = room
        case .picture(let jpeg):
            photo = UIImage(data: jpeg)
            showPhoto = photo != nil
            if photo == nil { message = "无法显示快照。" }
        }
    }
}

@main struct WristApp: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var store = WristStore()
    var body: some Scene {
        WindowGroup {
            WatchHome(store: store)
                .privacySensitive()
                .onChange(of: phase, initial: true) { _, value in
                    if value == .active { store.resume() }
                    if value == .background { store.suspend() }
                }
        }
    }
}

private struct WatchHome: View {
    @ObservedObject var store: WristStore
    @Environment(\.isLuminanceReduced) private var dimmed
    var body: some View {
        NavigationStack {
            List {
                if let board = store.board {
                    Section {
                        if let note = board.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                        if board.rows.isEmpty && board.note == nil { Text("暂无近期会话").foregroundStyle(.secondary) }
                        ForEach(board.rows) { row in
                            Button { store.open(row.id) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 4) {
                                        if row.followed { Image(systemName: "bell.fill") }
                                        Text(row.source).lineLimit(1)
                                        Spacer(minLength: 1)
                                        Text(row.status).lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
                                    }.font(.caption2).foregroundStyle(row.urgent ? Color.orange : row.phase == "running" ? Color.mint : Color.secondary)
                                    Text(row.title.isEmpty ? "未命名会话" : row.title).lineLimit(2)
                                }
                            }.disabled(store.loading)
                        }
                    } header: {
                        HStack(spacing: 4) {
                            Image(systemName: "desktopcomputer")
                            Text(board.computer).lineLimit(1)
                            Spacer(minLength: 0)
                            if let date = store.refreshed { Text(date, style: .time).monospacedDigit() }
                        }.font(.caption2).textCase(nil).foregroundStyle(.secondary)
                    }
                    if !board.following.isEmpty {
                        Section("已关注 · iPhone 记录") {
                            ForEach(Array(board.following.enumerated()), id: \.offset) { _, title in
                                Label(title, systemImage: "bell").font(.caption).lineLimit(2)
                            }
                        }
                    }
                    Section("iPhone 远控") {
                        if let title = board.preview {
                            Button { store.send(.picture(board.id)) } label: {
                                Label("快照 · " + title, systemImage: "photo")
                            }
                        } else { Text("在 iPhone 上连接电脑后，可查看窗口快照。").font(.caption) }
                        if board.voice {
                            Button("请求开启 Pilot") { store.send(.voice(board.id, pilot: true)) }
                            Button("请求开启 SkyDive") { store.send(.voice(board.id, pilot: false)) }
                            Text("使用 iPhone 麦克风，需在手机确认。").font(.caption2).foregroundStyle(.secondary)
                        }
                    }.disabled(store.loading)
                }
                if let note = store.message {
                    Label(note, systemImage: store.board == nil ? "iphone" : "info.circle")
                        .font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
                if store.loading { ProgressView("正在连接…") }
                else { Button("刷新任务", systemImage: "arrow.clockwise") { store.reload() } }
            }
            .navigationTitle("Sharkode")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新", systemImage: "arrow.clockwise") { store.reload() }.disabled(store.loading)
                }
            }
            .navigationDestination(item: $store.selected) { id in
                if let row = store.board?.rows.first(where: { $0.id == id }) {
                    RoomView(store: store, row: row)
                }
            }
            .sheet(isPresented: $store.showPhoto, onDismiss: { store.clearPhoto() }) {
                if let image = store.photo { PhotoView(image: image) }
            }
        }
        .opacity(dimmed ? 0 : 1)
    }
}

private extension WristStore {
    func clearPhoto() { photo = nil }
}

private struct PhotoView: View {
    let image: UIImage
    @State private var zoom = 1.0
    var body: some View {
        GeometryReader { geometry in
            ScrollView([.horizontal,.vertical]) {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(width: geometry.size.width * zoom, height: geometry.size.height * zoom)
            }
        }.onTapGesture { zoom = zoom == 1 ? 2.5 : 1 }
        .accessibilityLabel("窗口快照，轻点缩放")
    }
}

private struct RoomView: View {
    @ObservedObject var store: WristStore
    let row: WristRow
    private struct Confirmation: Identifiable {
        let id: UUID
        let action: WristAction
        let label: String
    }
    @State private var pending: Confirmation?
    @State private var reminder: Bool?
    @State private var expanded = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(row.title).font(.headline)
                if let room = store.detail {
                    if let question = room.question {
                        Text(question).font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    } else if !expanded, let last = room.lines.last {
                        conversationLine(last, compact: true)
                    }
                    switch room.mode {
                    case .approval(let turn):
                        submit(room, .allow, turn ? "仅本轮允许" : "允许一次").tint(.mint)
                        submit(room, .reject, "拒绝").tint(.red)
                    case .message, .answer:
                        ForEach(Array(room.choices.enumerated()), id: \.offset) { _, option in
                            Button { store.draft = option.title } label: {
                                HStack {
                                    Image(systemName: store.draft == option.title ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(.mint)
                                    VStack(alignment: .leading) {
                                        Text(option.title).font(.footnote)
                                        if !option.note.isEmpty { Text(option.note).font(.caption2).foregroundStyle(.secondary) }
                                    }.fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        TextField("听写或输入", text: $store.draft)
                        submit(room, .text(store.draft), room.mode == .message ? "发送消息" : "提交回答")
                            .disabled(!room.mode.permits(.text(store.draft))).tint(.mint)
                    case .blocked(let why): Text(why).font(.caption).foregroundStyle(.secondary)
                    }
                    if !room.lines.isEmpty {
                        Button(expanded ? "收起对话" : "查看最近对话", systemImage: expanded ? "chevron.up" : "text.bubble") {
                            expanded.toggle()
                        }
                        if expanded {
                            ForEach(Array(room.lines.enumerated()), id: \.offset) { _, line in
                                conversationLine(line, compact: false)
                            }
                        }
                    }
                    if let watching = room.following {
                        Button(watching ? "取消关注" : "关注 24 小时", systemImage: watching ? "bell.slash" : "bell") {
                            reminder = !watching
                        }
                        .alert("任务提醒", isPresented: Binding(get: { reminder != nil }, set: { if !$0 { reminder = nil } }), presenting: reminder) { enable in
                            Button(enable ? "关注" : "取消关注") { store.send(.follow(room.ticket, enabled: enable)) }
                            Button("返回", role: .cancel) {}
                        } message: { enable in
                            Text(enable ? "接收回复完成、审批、补充信息和失败提醒，沿用 iPhone 的提醒额度。" : "同时取消 iPhone 对此任务的提醒。")
                        }
                    }
                }
                if let message = store.message { Text(message).font(.footnote).foregroundStyle(.orange) }
                if store.loading { ProgressView() }
                else { Button("刷新会话", systemImage: "arrow.clockwise") { store.open(row.id) } }
            }.padding(.horizontal, 4)
        }
        .navigationTitle(row.source)
        .alert("确认操作", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { item in
            Button(item.label) { store.send(.submit(item.id, item.action)) }
            Button("取消", role: .cancel) {}
        } message: { item in
            if case .text(let content) = item.action { Text(content) }
            else { Text(row.title + " · " + item.label) }
        }
    }
    private func conversationLine(_ line: WristLine, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(line.user ? "我" : row.source).font(.caption2).foregroundStyle(.mint)
            Text(line.text).font(.footnote).lineLimit(compact ? 4 : nil)
                .truncationMode(.head).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func submit(_ room: WristRoom, _ action: WristAction, _ label: String) -> some View {
        Button(label) { pending = Confirmation(id: room.ticket, action: action, label: label) }
    }
}
