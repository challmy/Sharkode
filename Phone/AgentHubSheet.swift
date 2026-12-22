import SwiftUI
import UIKit

/// Official-Source No-Video Agent Hub Drawer.
/// Lets the user browse, read incremental feeds, inspect process/lock occupancy, send messages,
/// create or fork official sessions, approve/deny prompts, stop turns, and share text selections
/// directly into in-app input boxes across Antigravity, Codex, and Claude.
struct AgentHubSheet: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var store: AgentHubStore
    let onJumpToWindow: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var navPath: [AgentSessionSummary] = []
    @State private var selectedProvider: String = "all"
    @State private var searchQuery: String = ""
    @State private var newSessionRequest: NewSessionLaunchConfig? = nil

    private let providerFilters: [(id: String, label: String)] = [
        ("all", "全部"),
        ("antigravity", "Antigravity"),
        ("codex", "Codex"),
        ("claude", "Claude"),
    ]

    private var filteredSessions: [AgentSessionSummary] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.sessions.filter { item in
            let providerMatch = selectedProvider == "all" || item.provider == selectedProvider
            guard providerMatch else { return false }
            if q.isEmpty { return true }
            return (item.title + " " + item.preview + " " + (item.workspace ?? "") + " " + (item.occupancy?.hostApp ?? ""))
                .localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            VStack(spacing: 0) {
                providerFilterBar
                Divider()

                Group {
                    if store.loadingSessions && store.sessions.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在读取会话…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if filteredSessions.isEmpty {
                        VStack(spacing: 14) {
                            if !searchQuery.isEmpty {
                                ContentUnavailableView.search(text: searchQuery)
                            } else {
                                VStack(spacing: 10) {
                                    Image(systemName: "bubble.left.and.text.bubble.right")
                                        .font(.system(size: 36, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Text(store.errorMessage.isEmpty ? "暂无会话" : store.errorMessage)
                                        .font(.title3.weight(.semibold))
                                        .multilineTextAlignment(.center)
                                }
                                .padding(.horizontal, 24)
                            }
                            Button("新建会话") {
                                let targetProvider = selectedProvider == "all" ? "antigravity" : selectedProvider
                                newSessionRequest = NewSessionLaunchConfig(
                                    provider: targetProvider,
                                    workspacePath: store.defaultWorkspacePath(forProvider: targetProvider)
                                )
                            }
                            .buttonStyle(StationKey(primary: true, compact: true))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            if !store.errorMessage.isEmpty {
                                Section {
                                    Text(store.errorMessage)
                                        .font(.caption)
                                        .foregroundStyle(AgentHubStyle.statusFailed)
                                }
                            }
                            Section {
                                ForEach(filteredSessions) { item in
                                    NavigationLink(value: item) {
                                        AgentSessionRow(
                                            item: item,
                                            hasDraft: !store.draftText(for: item.id).isEmpty,
                                            onJumpWindow: item.boundWindowID.map { winID in
                                                {
                                                    dismiss()
                                                    onJumpToWindow(winID)
                                                }
                                            }
                                        )
                                    }
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                        .refreshable {
                            await store.refreshSessions(limit: 40)
                        }
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("AI 会话")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: Text("搜索会话标题、摘要或项目"))
            .navigationDestination(for: AgentSessionSummary.self) { summary in
                AgentSessionFeedView(
                    model: model,
                    store: store,
                    initialSummary: summary,
                    onJumpToWindow: { winID in
                        dismiss()
                        onJumpToWindow(winID)
                    },
                    onSwitchSession: { target in
                        navPath = [target]
                    },
                    onDismissToMainScreen: {
                        dismiss()
                    },
                    onOpenNewSession: { config in
                        newSessionRequest = config
                    }
                )
                .id(summary.id)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        AgentHubStyle.tapHaptic(.light)
                        let targetProvider = selectedProvider == "all" ? "antigravity" : selectedProvider
                        newSessionRequest = NewSessionLaunchConfig(
                            provider: targetProvider,
                            workspacePath: store.defaultWorkspacePath(forProvider: targetProvider)
                        )
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新建会话")
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button {
                        AgentHubStyle.tapHaptic(.light)
                        Task { await store.refreshSessions(limit: 40) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.loadingSessions)
                    .accessibilityLabel("刷新会话列表")

                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $newSessionRequest) { config in
                NewAgentSessionSheet(
                    store: store,
                    config: config
                )
            }
            .onChange(of: store.pendingNavigationSession) { _, target in
                guard let target else { return }
                store.pendingNavigationSession = nil
                navPath = [target]
            }
            .task {
                await store.refreshSessions(limit: 40)
            }
        }
        .tint(AgentHubStyle.accent)
        .stationTallSheet()
    }

    private var providerFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(providerFilters, id: \.id) { filter in
                    let count = filter.id == "all"
                        ? store.sessions.count
                        : store.sessions.filter { $0.provider == filter.id }.count
                    let active = selectedProvider == filter.id
                    Button {
                        AgentHubStyle.tapHaptic(.light)
                        selectedProvider = filter.id
                    } label: {
                        HStack(spacing: 5) {
                            Text(filter.label)
                                .font(.caption.weight(.semibold))
                            if count > 0 {
                                Text("\(count)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(active ? .white.opacity(0.85) : .secondary)
                            }
                        }
                        .foregroundStyle(active ? .white : .primary)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(
                            active ? AgentHubStyle.accent : Color(uiColor: .secondarySystemGroupedBackground),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, AgentHubStyle.spaceM)
            .padding(.vertical, 10)
        }
        .background(Color(uiColor: .systemBackground))
    }
}

// MARK: - Launch Config & Selection Share Models

private struct NewSessionLaunchConfig: Identifiable, Equatable {
    let id = UUID()
    let provider: String
    var workspacePath: String
    var forkFromSession: AgentSessionSummary? = nil
    var initialPrompt: String = ""
}

private struct SelectionSharePayload: Identifiable, Equatable {
    let id = UUID()
    let markdown: String
    let plainText: String
}

private enum SelectionShareFormat: String, CaseIterable, Identifiable {
    case markdown
    case plainText

    var id: String { rawValue }

    var label: String {
        switch self {
        case .markdown: return "Markdown"
        case .plainText: return "纯文本"
        }
    }
}

// MARK: - Session Row

private struct AgentSessionRow: View {
    let item: AgentSessionSummary
    let hasDraft: Bool
    let onJumpWindow: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AgentProviderBadge(provider: item.provider, name: item.providerName)
                AgentStatusPill(status: item.status)
                if hasDraft {
                    Text("有草稿")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AgentHubStyle.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AgentHubStyle.accent.opacity(0.12), in: Capsule())
                }
                Spacer(minLength: 4)
                Text(AgentHubFormat.relativeTime(epochSeconds: item.updatedAt))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if !item.preview.isEmpty {
                Text(AgentHubMarkdown.plainPreview(item.preview))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                if let ws = item.workspace, !ws.isEmpty {
                    let folder = URL(fileURLWithPath: ws).lastPathComponent
                    Label(folder, systemImage: "folder")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                AgentOccupancyBadge(item: item)
                Spacer(minLength: 4)
                if let ratio = item.contextUsageRatio, let used = item.contextUsedTokens, let win = item.contextWindowTokens {
                    AgentContextMiniBar(ratio: ratio, used: used, window: win)
                }
                if let onJumpWindow {
                    Button {
                        AgentHubStyle.tapHaptic(.light)
                        onJumpWindow()
                    } label: {
                        Image(systemName: "arrow.up.right.video")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AgentHubStyle.accent)
                            .frame(width: 28, height: 28)
                            .background(AgentHubStyle.accent.opacity(0.12), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切到该会话的 Mac 桌面窗口")
                }
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Native UIScrollView Real-Time Bottom Pinner (Eliminates Streaming Push-Up & Keyboard Clip)

private struct AgentFeedScrollPinBridge: UIViewRepresentable {
    let streamContentVersion: Int
    let forceScrollToBottomToken: Int
    let onPinnedChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPinnedChanged: onPinnedChanged)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.onAttached = { [weak coord = context.coordinator] anchor in
            coord?.attachIfNeeded(from: anchor)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        let coord = context.coordinator
        coord.onPinnedChanged = onPinnedChanged
        coord.attachIfNeeded(from: uiView)

        if coord.lastForceToken != forceScrollToBottomToken {
            coord.lastForceToken = forceScrollToBottomToken
            coord.setPinned(true, notify: true)
            coord.scrollToBottomNow(animated: true)
            return
        }

        if coord.lastStreamVersion != streamContentVersion {
            coord.lastStreamVersion = streamContentVersion
            if coord.isPinnedToBottom {
                DispatchQueue.main.async {
                    coord.scrollToBottomNow(animated: false)
                }
            }
        }
    }

    final class AnchorView: UIView {
        var onAttached: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttached?(self) }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            if window != nil { onAttached?(self) }
        }
    }

    final class Coordinator: NSObject {
        var onPinnedChanged: (Bool) -> Void
        var isPinnedToBottom: Bool = true
        var lastStreamVersion: Int = -1
        var lastForceToken: Int = 0

        private weak var scrollView: UIScrollView?
        private var contentSizeObs: NSKeyValueObservation?
        private var boundsObs: NSKeyValueObservation?
        private var contentOffsetObs: NSKeyValueObservation?
        private var isProgrammaticScroll: Bool = false

        init(onPinnedChanged: @escaping (Bool) -> Void) {
            self.onPinnedChanged = onPinnedChanged
        }

        deinit {
            contentSizeObs?.invalidate()
            boundsObs?.invalidate()
            contentOffsetObs?.invalidate()
        }

        func attachIfNeeded(from view: UIView) {
            guard scrollView == nil else { return }
            var cursor = view.superview
            while let cur = cursor {
                if let sv = cur as? UIScrollView {
                    bind(to: sv)
                    return
                }
                cursor = cur.superview
            }
        }

        private func bind(to sv: UIScrollView) {
            scrollView = sv
            contentSizeObs = sv.observe(\.contentSize, options: [.new]) { [weak self, weak sv] _, _ in
                guard let self, let sv, self.isPinnedToBottom else { return }
                guard !sv.isTracking && !sv.isDragging && !sv.isDecelerating else { return }
                DispatchQueue.main.async { [weak self, weak sv] in
                    guard let self, let sv, self.isPinnedToBottom else { return }
                    guard !sv.isTracking && !sv.isDragging && !sv.isDecelerating else { return }
                    self.scrollToBottomNow(animated: false)
                }
            }
            boundsObs = sv.observe(\.bounds, options: [.new]) { [weak self, weak sv] _, _ in
                guard let self, let sv, self.isPinnedToBottom else { return }
                guard !sv.isTracking && !sv.isDragging else { return }
                DispatchQueue.main.async { [weak self, weak sv] in
                    guard let self, let sv, self.isPinnedToBottom else { return }
                    guard !sv.isTracking && !sv.isDragging else { return }
                    self.scrollToBottomNow(animated: false)
                }
            }
            contentOffsetObs = sv.observe(\.contentOffset, options: [.new]) { [weak self, weak sv] _, _ in
                guard let self, let sv, !self.isProgrammaticScroll else { return }
                guard sv.contentSize.height > sv.bounds.height else {
                    if !self.isPinnedToBottom { self.setPinned(true, notify: true) }
                    return
                }
                let maxY = max(
                    -sv.adjustedContentInset.top,
                    sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height
                )
                let distanceFromBottom = max(0, maxY - sv.contentOffset.y)
                if (sv.isTracking || sv.isDragging) && distanceFromBottom > 72 {
                    self.setPinned(false, notify: true)
                } else if distanceFromBottom <= 32 && !self.isPinnedToBottom {
                    self.setPinned(true, notify: true)
                }
            }
            if isPinnedToBottom {
                DispatchQueue.main.async { [weak self] in
                    self?.scrollToBottomNow(animated: false)
                }
            }
        }

        func setPinned(_ pinned: Bool, notify: Bool) {
            guard isPinnedToBottom != pinned else { return }
            isPinnedToBottom = pinned
            if notify {
                let cb = onPinnedChanged
                DispatchQueue.main.async { cb(pinned) }
            }
        }

        func scrollToBottomNow(animated: Bool) {
            guard let sv = scrollView, sv.bounds.height > 0 else { return }
            let maxY = max(
                -sv.adjustedContentInset.top,
                sv.contentSize.height + sv.adjustedContentInset.bottom - sv.bounds.height
            )
            guard abs(sv.contentOffset.y - maxY) > 1.0 else { return }
            isProgrammaticScroll = true
            sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: maxY), animated: animated)
            isProgrammaticScroll = false
        }
    }
}

private struct AgentPRComposerBar: View {
    @ObservedObject var store: AgentHubStore
    let sessionID: String
    let summary: AgentSessionSummary
    let isReadOnly: Bool
    let resolvedWorkspacePath: String
    let focusRequestToken: Int
    let onSentMessage: () -> Void
    let onOpenNewSession: (NewSessionLaunchConfig) -> Void

    @State private var draft: String = ""
    @FocusState private var composerFocused: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            let placeholder = isReadOnly
                ? "当前会话只读（防分叉）· 可先拟稿后点上方分支/新建…"
                : "直接发送指令到官方会话（支持 Markdown）…"
            TextField(placeholder, text: $draft, axis: .vertical)
                .lineLimit(1...8)
                .font(.subheadline)
                .focused($composerFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.5)
                }

            let hasText = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let canSendDirectly = hasText && !store.sending && !isReadOnly
            Button {
                if isReadOnly {
                    AgentHubStyle.tapHaptic(.light)
                    if summary.provider == "claude" {
                        onOpenNewSession(NewSessionLaunchConfig(
                            provider: "claude",
                            workspacePath: resolvedWorkspacePath,
                            forkFromSession: summary,
                            initialPrompt: draft
                        ))
                    } else {
                        onOpenNewSession(NewSessionLaunchConfig(
                            provider: summary.provider,
                            workspacePath: resolvedWorkspacePath,
                            forkFromSession: nil,
                            initialPrompt: draft
                        ))
                    }
                    return
                }
                let text = draft
                draft = ""
                composerFocused = false
                onSentMessage()
                AgentHubStyle.tapHaptic(.medium)
                Task {
                    let ok = await store.sendMessage(text)
                    if !ok { draft = text }
                }
            } label: {
                Group {
                    if store.sending {
                        ProgressView().tint(.white).controlSize(.small)
                    } else if isReadOnly {
                        Image(systemName: summary.provider == "claude" ? "arrow.triangle.branch" : "lock.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 38, height: 38)
                .background(
                    isReadOnly
                        ? (hasText ? AgentHubStyle.statusApproval : Color.secondary.opacity(0.3))
                        : (canSendDirectly ? AgentHubStyle.accent : Color.secondary.opacity(0.3)),
                    in: Circle()
                )
            }
            .buttonStyle(.plain)
            .disabled(isReadOnly ? (!hasText || store.sending) : !canSendDirectly)
            .accessibilityLabel(isReadOnly ? "以分支或新会话发送" : "发送指令")
        }
        .padding(.horizontal, AgentHubStyle.spaceM)
        .padding(.vertical, 10)
        .background(Color(uiColor: .systemBackground))
        .onAppear {
            draft = store.draftText(for: sessionID)
        }
        .onChange(of: draft) { _, newValue in
            if store.draftText(for: sessionID) != newValue {
                store.setDraftText(newValue, for: sessionID)
            }
        }
        .onChange(of: store.externalDraftRevision) { _, _ in
            let next = store.draftText(for: sessionID)
            if draft != next { draft = next }
        }
        .onChange(of: focusRequestToken) { _, _ in
            let next = store.draftText(for: sessionID)
            if draft != next { draft = next }
            composerFocused = true
        }
    }
}

// MARK: - Interactive Feed View (No-Video Conversation + Occupancy Guidance + Sharing + Composer)

private struct AgentSessionFeedView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var store: AgentHubStore
    let initialSummary: AgentSessionSummary
    let onJumpToWindow: (String) -> Void
    let onSwitchSession: (AgentSessionSummary) -> Void
    let onDismissToMainScreen: () -> Void
    let onOpenNewSession: (NewSessionLaunchConfig) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isPinnedToBottom = true
    @State private var unseenUpdateCount = 0
    @State private var forceScrollToBottomToken = 0
    @State private var composerFocusToken = 0
    @State private var expandedClusters: Set<String> = []
    @State private var toastMessage: String?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var sharePayload: SelectionSharePayload?
    @State private var previewImage: AgentFeedImage?

    private func showTransientToast(_ message: String) {
        toastDismissTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) {
            toastMessage = message
        }
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1800))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                toastMessage = nil
            }
        }
    }

    private var summary: AgentSessionSummary {
        if let active = store.activeSession, active.id == initialSummary.id {
            return active
        }
        return initialSummary
    }

    private var isReadOnly: Bool {
        summary.occupancy?.writable == false
    }

    private var resolvedWorkspacePath: String {
        if let full = summary.workspacePath, !full.isEmpty { return full }
        if let ws = summary.workspace, ws.hasPrefix("/") || ws.hasPrefix("~") { return ws }
        if let wsName = summary.workspace, !wsName.isEmpty,
           let sibling = store.sessions.first(where: { $0.workspace == wsName && ($0.workspacePath?.isEmpty == false) })?.workspacePath {
            return sibling
        }
        return store.defaultWorkspacePath(forProvider: summary.provider)
    }

    private enum TimelineBlock: Identifiable {
        case message(AgentFeedItem)
        case stepCluster(id: String, items: [AgentFeedItem], isLive: Bool)

        var id: String {
            switch self {
            case .message(let item): return item.id
            case .stepCluster(let id, _, _): return id
            }
        }
    }

    /// Groups consecutive thinking/tool items into collapsible step clusters (folded by default once turn finishes).
    private var timelineBlocks: [TimelineBlock] {
        var blocks: [TimelineBlock] = []
        var pendingSteps: [AgentFeedItem] = []

        func flushPending(isTrailingLive: Bool) {
            guard !pendingSteps.isEmpty else { return }
            let clusterID = "steps-" + pendingSteps[0].id
            let hasRunning = pendingSteps.contains { $0.state == "running" }
            blocks.append(.stepCluster(id: clusterID, items: pendingSteps, isLive: isTrailingLive || hasRunning))
            pendingSteps = []
        }

        for item in store.feedItems {
            if item.kind == "thinking" || item.kind == "tool" {
                pendingSteps.append(item)
            } else {
                flushPending(isTrailingLive: false)
                blocks.append(.message(item))
            }
        }
        flushPending(isTrailingLive: summary.status == .running || summary.status == .approval)
        return blocks
    }

    var body: some View {
        VStack(spacing: 0) {
            sessionMetaHeader

            if isReadOnly, let occupancy = summary.occupancy {
                occupancyReadOnlyBanner(occupancy)
            }

            if summary.status == .approval || summary.status == .running {
                actionInterventionBar
            }

            if !store.lastReceiptNote.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(AgentHubStyle.statusCompleted)
                        .font(.caption)
                    Text(store.lastReceiptNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, AgentHubStyle.spaceM)
                .padding(.vertical, 6)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
            }

            if !store.errorMessage.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(AgentHubStyle.statusFailed)
                        .font(.caption)
                    Text(store.errorMessage)
                        .font(.caption)
                        .foregroundStyle(AgentHubStyle.statusFailed)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, AgentHubStyle.spaceM)
                .padding(.vertical, 8)
                .background(AgentHubStyle.statusFailed.opacity(0.08))
            }

            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if store.loadingFeed && store.feedItems.isEmpty {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在加载同源对话记录…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                            } else if timelineBlocks.isEmpty {
                                ContentUnavailableView("暂无对话条目", systemImage: "text.bubble")
                                    .padding(.top, 40)
                            } else {
                                ForEach(timelineBlocks) { block in
                                    switch block {
                                    case .message(let item):
                                        feedMessageView(item)
                                            .id(block.id)
                                    case .stepCluster(let id, let items, let isLive):
                                        stepClusterView(id: id, items: items, defaultExpanded: isLive)
                                            .id(block.id)
                                    }
                                }
                            }
                            Color.clear.frame(height: 8).id("feed-bottom")
                        }
                        .padding(.horizontal, AgentHubStyle.spaceM)
                        .padding(.vertical, 12)
                        .background(
                            AgentFeedScrollPinBridge(
                                streamContentVersion: store.streamContentVersion,
                                forceScrollToBottomToken: forceScrollToBottomToken,
                                onPinnedChanged: { pinned in
                                    if isPinnedToBottom != pinned {
                                        isPinnedToBottom = pinned
                                    }
                                    if pinned && unseenUpdateCount != 0 {
                                        unseenUpdateCount = 0
                                    }
                                }
                            )
                        )
                    }

                    if !isPinnedToBottom && !timelineBlocks.isEmpty {
                        Button {
                            AgentHubStyle.tapHaptic(.light)
                            isPinnedToBottom = true
                            unseenUpdateCount = 0
                            forceScrollToBottomToken += 1
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo("feed-bottom", anchor: .bottom)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 11.5, weight: .bold))
                                Text(unseenUpdateCount > 0 ? "\(unseenUpdateCount) 条更新" : "回到底部")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.75)
                            }
                            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                        .accessibilityLabel("滚动到对话底部")
                    }
                }
                .onChange(of: store.streamContentVersion) { _, _ in
                    if !isPinnedToBottom {
                        unseenUpdateCount += 1
                    }
                }
            }

            Divider()

            AgentPRComposerBar(
                store: store,
                sessionID: initialSummary.id,
                summary: summary,
                isReadOnly: isReadOnly,
                resolvedWorkspacePath: resolvedWorkspacePath,
                focusRequestToken: composerFocusToken,
                onSentMessage: {
                    isPinnedToBottom = true
                    unseenUpdateCount = 0
                    forceScrollToBottomToken += 1
                },
                onOpenNewSession: onOpenNewSession
            )
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .overlay(alignment: .top) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AgentHubPalette.toastBackground(for: colorScheme), in: Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    }
                    .padding(.top, 46)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(summary.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let winID = summary.boundWindowID {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        AgentHubStyle.tapHaptic(.light)
                        onJumpToWindow(winID)
                    } label: {
                        Label("看桌面", systemImage: "macwindow")
                    }
                }
            }
        }
        .sheet(item: $sharePayload) { payload in
            AgentSelectionShareSheet(
                model: model,
                store: store,
                currentSession: summary,
                payload: payload,
                onDeliveredToCurrent: { _, modeLabel in
                    composerFocusToken += 1
                    showTransientToast("已\(modeLabel)到当前会话输入框")
                },
                onDeliveredToOtherSession: { target, modeLabel in
                    showTransientToast("已\(modeLabel)并切至「\(target.title)」")
                    onSwitchSession(target)
                },
                onDeliveredToMainDraft: { jumpToMain, modeLabel in
                    if jumpToMain {
                        onDismissToMainScreen()
                    } else {
                        showTransientToast("已\(modeLabel)到主屏指令草稿箱")
                    }
                }
            )
        }
        .fullScreenCover(item: $previewImage) { img in
            AgentFeedImageLightboxView(image: img)
        }
        .onAppear {
            store.openSession(initialSummary)
        }
        .onDisappear {
            toastDismissTask?.cancel()
            store.closeSession()
        }
    }

    private var sessionMetaHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AgentProviderBadge(provider: summary.provider, name: summary.providerName)
                AgentStatusPill(status: summary.status)
                if let modelName = summary.model, !modelName.isEmpty {
                    Text(modelName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let ratio = summary.contextUsageRatio, let used = summary.contextUsedTokens, let win = summary.contextWindowTokens {
                    AgentContextMiniBar(ratio: ratio, used: used, window: win)
                }
            }

            if summary.occupancy != nil || summary.workspace != nil {
                HStack(spacing: 8) {
                    AgentOccupancyBadge(item: summary, detailed: true)
                    if let ws = summary.workspace, !ws.isEmpty {
                        Label(URL(fileURLWithPath: ws).lastPathComponent, systemImage: "folder")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let occ = summary.occupancy {
                        Text(occ.writable ? "可写" : "只读")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(occ.writable ? AgentHubStyle.statusCompleted : AgentHubStyle.statusApproval)
                    }
                }
            }
        }
        .padding(.horizontal, AgentHubStyle.spaceM)
        .padding(.vertical, 8)
        .background(Color(uiColor: .systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func occupancyReadOnlyBanner(_ occupancy: AgentOccupancyInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: occupancy.kind == .terminalCLI ? "terminal" : "lock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(AgentHubStyle.statusApproval)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    let hostDesc: String = {
                        let host = occupancy.hostApp ?? "本机进程"
                        if let pid = occupancy.pid, pid > 0 {
                            return "\(host)（PID \(pid)）正在占用 · 当前只读"
                        }
                        return "\(host) · 当前只读"
                    }()
                    Text(hostDesc)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)

                    if let cwd = occupancy.cwd ?? summary.workspacePath, !cwd.isEmpty {
                        Text("目录：\(cwd)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if let reason = occupancy.readOnlyReason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let winID = summary.boundWindowID {
                        Button {
                            AgentHubStyle.tapHaptic(.light)
                            onJumpToWindow(winID)
                        } label: {
                            Label("查看桌面窗口", systemImage: "macwindow")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AgentHubStyle.accent)
                                .padding(.horizontal, 11)
                                .frame(height: 30)
                                .background(AgentHubStyle.accent.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if summary.provider == "claude" {
                        Button {
                            AgentHubStyle.tapHaptic(.medium)
                            onOpenNewSession(NewSessionLaunchConfig(
                                provider: "claude",
                                workspacePath: resolvedWorkspacePath,
                                forkFromSession: summary,
                                initialPrompt: store.draftText(for: initialSummary.id)
                            ))
                        } label: {
                            Label("复制分支续聊", systemImage: "arrow.triangle.branch")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 30)
                                .background(AgentHubStyle.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        AgentHubStyle.tapHaptic(.light)
                        onOpenNewSession(NewSessionLaunchConfig(
                            provider: summary.provider,
                            workspacePath: resolvedWorkspacePath,
                            forkFromSession: nil,
                            initialPrompt: store.draftText(for: initialSummary.id)
                        ))
                    } label: {
                        Label("同目录新建会话", systemImage: "plus.circle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 11)
                            .frame(height: 30)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, AgentHubStyle.spaceM)
        .padding(.vertical, 10)
        .background(AgentHubStyle.statusApproval.opacity(0.10))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var actionInterventionBar: some View {
        HStack(spacing: 10) {
            if summary.status == .approval {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(AgentHubStyle.statusApproval)
                Text("需要你的审批确认")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button("拒绝") {
                    AgentHubStyle.tapHaptic(.medium)
                    Task { await store.controlActiveSession("deny") }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AgentHubStyle.statusFailed)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(AgentHubStyle.statusFailed.opacity(0.12), in: Capsule())
                .disabled(store.sending)

                Button("批准") {
                    AgentHubStyle.tapHaptic(.medium)
                    Task { await store.controlActiveSession("approve") }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(AgentHubStyle.statusCompleted, in: Capsule())
                .disabled(store.sending)
            } else {
                ProgressView().controlSize(.small)
                Text("Agent 正在执行当前轮次…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("停止") {
                    AgentHubStyle.tapHaptic(.medium)
                    Task { await store.controlActiveSession("stop") }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AgentHubStyle.statusFailed)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(AgentHubStyle.statusFailed.opacity(0.12), in: Capsule())
                .disabled(store.sending)
            }
        }
        .padding(.horizontal, AgentHubStyle.spaceM)
        .padding(.vertical, 8)
        .background(
            summary.status == .approval
                ? AgentHubStyle.statusApproval.opacity(0.10)
                : AgentHubStyle.accent.opacity(0.07)
        )
    }

    @ViewBuilder
    private func feedMessageView(_ item: AgentFeedItem) -> some View {
        switch item.kind {
        case "user":
            let imgs = item.images ?? []
            let cleanText = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack {
                Spacer(minLength: 36)
                VStack(alignment: .trailing, spacing: 6) {
                    if !imgs.isEmpty {
                        AgentFeedImageStrip(
                            images: imgs,
                            alignment: .trailing,
                            onSelect: { previewImage = $0 }
                        )
                    }
                    if !cleanText.isEmpty {
                        AgentMarkdownMessageView(
                            markdown: item.text,
                            tone: .onDark,
                            hugWidth: true,
                            onCopyFeedback: { msg in showTransientToast(msg) },
                            onShareSelection: { md, plain in
                                sharePayload = SelectionSharePayload(markdown: md, plainText: plain)
                            }
                        )
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(AgentHubPalette.userBubbleFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(AgentHubPalette.userBubbleStroke(for: colorScheme), lineWidth: 0.5)
                        }
                    }
                    if item.state == "running" {
                        Text("发送中…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

        case "error":
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .foregroundStyle(AgentHubStyle.statusFailed)
                    .font(.subheadline)
                AgentMarkdownMessageView(
                    markdown: item.text,
                    tone: .standard,
                    onCopyFeedback: { msg in showTransientToast(msg) },
                    onShareSelection: { md, plain in
                        sharePayload = SelectionSharePayload(markdown: md, plainText: plain)
                    }
                )
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AgentHubStyle.statusFailed.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

        default:
            let imgs = item.images ?? []
            let cleanText = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            VStack(alignment: .leading, spacing: 8) {
                if !imgs.isEmpty {
                    AgentFeedImageStrip(
                        images: imgs,
                        alignment: .leading,
                        onSelect: { previewImage = $0 }
                    )
                }
                if !cleanText.isEmpty {
                    AgentMarkdownMessageView(
                        markdown: item.text,
                        tone: .standard,
                        onCopyFeedback: { msg in showTransientToast(msg) },
                        onShareSelection: { md, plain in
                            sharePayload = SelectionSharePayload(markdown: md, plainText: plain)
                        }
                    )
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func stepClusterView(id: String, items: [AgentFeedItem], defaultExpanded: Bool) -> some View {
        let isExpanded = expandedClusters.contains(id) ? true : (defaultExpanded && !expandedClusters.contains("collapsed:\(id)"))
        let toolCount = items.filter { $0.kind == "tool" }.count
        let thoughtCount = items.filter { $0.kind == "thinking" }.count
        let summaryTitle: String = {
            if toolCount > 0 && thoughtCount > 0 { return "思考与工具步骤（\(thoughtCount) 段思考 · \(toolCount) 次调用）" }
            if toolCount > 0 { return "工具调用（\(toolCount) 步）" }
            return "深度思考过程（\(thoughtCount) 段）"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                AgentHubStyle.tapHaptic(.light)
                withAnimation(.easeOut(duration: 0.18)) {
                    if isExpanded {
                        expandedClusters.remove(id)
                        expandedClusters.insert("collapsed:\(id)")
                    } else {
                        expandedClusters.remove("collapsed:\(id)")
                        expandedClusters.insert(id)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if defaultExpanded && items.contains(where: { $0.state == "running" }) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: toolCount > 0 ? "wrench.and.screwdriver" : "brain")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(summaryTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items) { step in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: step.kind == "tool" ? "terminal" : "text.quote")
                                    .font(.caption2)
                                    .foregroundStyle(step.state == "failed" ? AgentHubStyle.statusFailed : AgentHubStyle.accent)
                                Text(step.text)
                                    .font(.caption.weight(.semibold).monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Spacer()
                                if step.state == "running" {
                                    ProgressView().controlSize(.mini)
                                } else if step.state == "failed" {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(AgentHubStyle.statusFailed)
                                }
                            }
                            if let detail = step.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                            }
                            if let output = step.output, !output.isEmpty {
                                Text(output)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(6)
                                    .padding(6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                        .padding(.horizontal, 12)
                        if step.id != items.last?.id {
                            Divider().padding(.horizontal, 12)
                        }
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground).opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.75)
        }
    }
}

// MARK: - In-App Selection Share Target Picker Sheet

private struct AgentSelectionShareSheet: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var store: AgentHubStore
    let currentSession: AgentSessionSummary
    let payload: SelectionSharePayload
    let onDeliveredToCurrent: (String, String) -> Void
    let onDeliveredToOtherSession: (AgentSessionSummary, String) -> Void
    let onDeliveredToMainDraft: (Bool, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var format: SelectionShareFormat = .markdown
    @State private var insertMode: AgentDraftInsertMode = .append
    @State private var targetSearch: String = ""

    private var selectedText: String {
        switch format {
        case .markdown:
            return payload.markdown.isEmpty ? payload.plainText : payload.markdown
        case .plainText:
            return payload.plainText.isEmpty ? payload.markdown : payload.plainText
        }
    }

    private var modeShortLabel: String {
        insertMode == .append ? "追加" : "替换"
    }

    private var otherSessions: [AgentSessionSummary] {
        let q = targetSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.sessions.filter { item in
            guard item.id != currentSession.id else { return false }
            if q.isEmpty { return true }
            return (item.title + " " + (item.workspace ?? "") + " " + item.providerName)
                .localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("选区内容与格式") {
                    Picker("文本格式", selection: $format) {
                        ForEach(SelectionShareFormat.allCases) { f in
                            Text(f.label).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("填入方式", selection: $insertMode) {
                        ForEach(AgentDraftInsertMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(selectedText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                        Text("共 \(selectedText.count) 字")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }

                Section("应用内输入框") {
                    Button {
                        AgentHubStyle.tapHaptic(.medium)
                        store.applySharedText(selectedText, toSessionID: currentSession.id, mode: insertMode)
                        let merged = store.draftText(for: currentSession.id)
                        dismiss()
                        onDeliveredToCurrent(merged, modeShortLabel)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "text.bubble.fill")
                                .font(.body)
                                .foregroundStyle(AgentHubStyle.accent)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("当前会话输入框")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(currentSession.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if !store.draftText(for: currentSession.id).isEmpty {
                                Text("已有草稿")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 12) {
                        Button {
                            AgentHubStyle.tapHaptic(.medium)
                            store.applySharedTextToMainDraft(selectedText, mode: insertMode)
                            dismiss()
                            onDeliveredToMainDraft(false, modeShortLabel)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "mic.fill")
                                    .font(.body)
                                    .foregroundStyle(AgentHubStyle.statusCompleted)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("主屏 Mac 指令草稿箱")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(model.draft.isEmpty ? "填入主屏远程桌面草稿待发" : "主屏当前已有 \(model.draft.count) 字草稿")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button("填入并去主屏") {
                            AgentHubStyle.tapHaptic(.medium)
                            store.applySharedTextToMainDraft(selectedText, mode: insertMode)
                            dismiss()
                            onDeliveredToMainDraft(true, modeShortLabel)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AgentHubStyle.accent)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(AgentHubStyle.accent.opacity(0.12), in: Capsule())
                        .buttonStyle(.plain)
                    }
                }

                if !store.sessions.filter({ $0.id != currentSession.id }).isEmpty {
                    Section("切到其他 Agent 会话并预填") {
                        if store.sessions.count > 6 {
                            TextField("筛选目标会话…", text: $targetSearch)
                                .font(.subheadline)
                        }
                        ForEach(otherSessions) { target in
                            Button {
                                AgentHubStyle.tapHaptic(.medium)
                                store.applySharedText(selectedText, toSessionID: target.id, mode: insertMode)
                                dismiss()
                                onDeliveredToOtherSession(target, modeShortLabel)
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            AgentProviderBadge(provider: target.provider, name: target.providerName)
                                            if target.occupancy?.writable == false {
                                                Text("只读")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(AgentHubStyle.statusApproval)
                                            }
                                            Spacer(minLength: 4)
                                            if let ws = target.workspace, !ws.isEmpty {
                                                Text(URL(fileURLWithPath: ws).lastPathComponent)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        Text(target.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("分享到输入框")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - New Official-Source / Forked Session Sheet

private struct NewAgentSessionSheet: View {
    @ObservedObject var store: AgentHubStore
    let config: NewSessionLaunchConfig

    @Environment(\.dismiss) private var dismiss
    @State private var provider: String
    @State private var title: String = ""
    @State private var workspacePath: String
    @State private var workspaceEditedManually: Bool = false
    @State private var prompt: String

    init(store: AgentHubStore, config: NewSessionLaunchConfig) {
        self.store = store
        self.config = config
        _provider = State(initialValue: config.provider)
        _workspacePath = State(initialValue: config.workspacePath)
        _prompt = State(initialValue: config.initialPrompt)
        if let fork = config.forkFromSession {
            _title = State(initialValue: "\(fork.title)（分支）")
        }
    }

    private var isForkMode: Bool { config.forkFromSession != nil }

    private let providers: [(id: String, name: String, hint: String)] = [
        ("antigravity", "Antigravity", "新建会话将归属对应项目并同步显示在电脑端侧边栏。"),
        ("codex", "Codex", "通过官方 app-server 创建，自动落入电脑端 Codex 对应项目列表。"),
        ("claude", "Claude", "通过官方后台 CLI 创建，回复完成后自动释放占用并显示在电脑端项目分组。"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                if let source = config.forkFromSession {
                    Section("复制分支续聊（原会话零影响）") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.title)
                                .font(.subheadline.weight(.semibold))
                            Text("将使用官方 `--fork-session` 完整继承当前对话上下文，新建独立同源会话，避免与终端并发写冲突。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Section("目标官方平台") {
                        Picker("Agent 平台", selection: $provider) {
                            ForEach(providers, id: \.id) { p in
                                Text(p.name).tag(p.id)
                            }
                        }
                        .pickerStyle(.menu)

                        if let desc = providers.first(where: { $0.id == provider })?.hint {
                            Text(desc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("会话标题（可选）") {
                    TextField("留空由官方客户端自动命名", text: $title)
                }

                Section("项目工作区目录") {
                    TextField("例如：~/Projects/MyApp（留空默认主目录）", text: $workspacePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: workspacePath) { _, newValue in
                            let suggested = store.defaultWorkspacePath(forProvider: provider)
                            if newValue != suggested {
                                workspaceEditedManually = true
                            }
                        }

                    let recentPaths = store.recentWorkspacePaths(preferredProvider: provider)
                    if !recentPaths.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(recentPaths.prefix(8), id: \.self) { path in
                                    let selected = workspacePath == path
                                    let folderName = URL(fileURLWithPath: path).lastPathComponent
                                    Button {
                                        AgentHubStyle.tapHaptic(.light)
                                        workspacePath = path
                                        workspaceEditedManually = true
                                    } label: {
                                        Label(folderName.isEmpty ? path : folderName, systemImage: "folder")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(selected ? .white : .primary)
                                            .padding(.horizontal, 10)
                                            .frame(height: 28)
                                            .background(
                                                selected ? AgentHubStyle.accent : Color(uiColor: .tertiarySystemFill),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .onChange(of: provider) { _, newProvider in
                    guard !isForkMode, !workspaceEditedManually else { return }
                    let suggested = store.defaultWorkspacePath(forProvider: newProvider)
                    if !suggested.isEmpty {
                        workspacePath = suggested
                    }
                }

                Section("首条指令") {
                    TextField("输入要让 Agent 执行的任务…", text: $prompt, axis: .vertical)
                        .lineLimit(3...8)
                }

                if !store.errorMessage.isEmpty {
                    Section {
                        Text(store.errorMessage)
                            .font(.footnote)
                            .foregroundStyle(AgentHubStyle.statusFailed)
                    }
                }
            }
            .navigationTitle(isForkMode ? "复制分支续聊" : "新建会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(store.sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.sending ? "创建中…" : (isForkMode ? "创建分支并发送" : "创建并发送")) {
                        Task {
                            let created = await store.createSession(
                                provider: isForkMode ? "claude" : provider,
                                text: prompt,
                                title: title.isEmpty ? nil : title,
                                workspacePath: workspacePath.isEmpty ? nil : workspacePath,
                                forkFromSessionID: config.forkFromSession?.sessionID
                            )
                            if created != nil { dismiss() }
                        }
                    }
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.sending)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Small Reusable Badges

private struct AgentOccupancyBadge: View {
    let item: AgentSessionSummary
    var detailed: Bool = false

    private var descriptor: (text: String, symbol: String, color: Color)? {
        guard let occ = item.occupancy else {
            if item.isLiveDesktopHosted {
                return ("桌面已打开", "macwindow", AgentHubStyle.accent)
            }
            return nil
        }
        switch occ.kind {
        case .desktopWindow:
            let pidPart = detailed ? occ.pid.map { " · PID \($0)" } ?? "" : ""
            return ("桌面已打开\(pidPart)", "macwindow", AgentHubStyle.accent)
        case .desktopBackground:
            let host = occ.hostApp ?? "桌面端"
            if occ.writable {
                let pidPart = detailed ? occ.pid.map { " · PID \($0)" } ?? "" : ""
                return ("\(host)持有\(pidPart)", "macwindow", AgentHubStyle.accent)
            }
            return ("\(host)锁定 · 只读", "lock.fill", AgentHubStyle.statusApproval)
        case .terminalCLI:
            let host = occ.hostApp ?? "终端 CLI"
            let pidPart = detailed ? occ.pid.map { " (\(String($0)))" } ?? "" : ""
            return ("\(host)\(pidPart) · 只读", "terminal", AgentHubStyle.statusApproval)
        case .backgroundDaemon:
            let host = occ.hostApp ?? "后台运行"
            let pidPart = detailed ? occ.pid.map { " · PID \($0)" } ?? "" : ""
            return ("\(host)\(pidPart)", "gearshape.fill", .secondary)
        case .subagentOrOrphan:
            let host = occ.hostApp ?? "子进程"
            let pidPart = detailed ? occ.pid.map { " (\(String($0)))" } ?? "" : ""
            return ("\(host)\(pidPart) · 只读", "lock.fill", AgentHubStyle.statusApproval)
        case .free:
            if !occ.writable {
                return ("服务未启动", "exclamationmark.circle", AgentHubStyle.statusFailed)
            }
            if detailed, let host = occ.hostApp, !host.isEmpty {
                return ("\(host)直连", "bolt.fill", AgentHubStyle.statusCompleted)
            }
            return nil
        }
    }

    var body: some View {
        if let d = descriptor {
            Label(d.text, systemImage: d.symbol)
                .font(.caption2.weight(.medium))
                .foregroundStyle(d.color)
                .lineLimit(1)
        }
    }
}

private struct AgentProviderBadge: View {
    let provider: String
    let name: String

    private var tint: Color {
        switch provider {
        case "antigravity": return Color(red: 0.16, green: 0.56, blue: 0.78)
        case "codex": return Color(red: 0.14, green: 0.62, blue: 0.46)
        case "claude": return Color(red: 0.82, green: 0.42, blue: 0.24)
        default: return .secondary
        }
    }

    var body: some View {
        Text(name)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

private struct AgentStatusPill: View {
    let status: AgentRunStatus

    private var style: (text: String, color: Color, symbol: String) {
        switch status {
        case .running: return ("进行中", AgentHubStyle.statusRunning, "ellipsis.circle.fill")
        case .approval: return ("待审批", AgentHubStyle.statusApproval, "hand.raised.fill")
        case .waitingForUser: return ("待回复", AgentHubStyle.statusApproval, "questionmark.circle.fill")
        case .completed: return ("已完成", AgentHubStyle.statusCompleted, "checkmark.circle.fill")
        case .failed: return ("失败", AgentHubStyle.statusFailed, "exclamationmark.circle.fill")
        case .cancelled: return ("已取消", .secondary, "stop.circle.fill")
        case .idle: return ("空闲", .secondary, "moon.circle")
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: style.symbol)
                .font(.system(size: 10, weight: .semibold))
            Text(style.text)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(style.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(style.color.opacity(0.12), in: Capsule())
    }
}

private struct AgentContextMiniBar: View {
    let ratio: Double
    let used: Int
    let window: Int

    private var barColor: Color {
        if ratio >= 0.85 { return AgentHubStyle.statusFailed }
        if ratio >= 0.65 { return AgentHubStyle.statusApproval }
        return AgentHubStyle.accent
    }

    var body: some View {
        HStack(spacing: 5) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(width: 38, height: 5)
                Capsule()
                    .fill(barColor)
                    .frame(width: max(3, 38 * min(1, max(0, ratio))), height: 5)
            }
            Text("\(AgentHubFormat.shortTokens(used))/\(AgentHubFormat.shortTokens(window))")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private enum AgentHubFormat {
    static func shortTokens(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000.0)
        }
        if value >= 1_000 {
            return "\(value / 1_000)k"
        }
        return "\(value)"
    }

    static func relativeTime(epochSeconds: Int64) -> String {
        let now = Int64(Date().timeIntervalSince1970)
        let delta = max(0, now - epochSeconds)
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(delta / 60)分钟前" }
        if delta < 86400 { return "\(delta / 3600)小时前" }
        return "\(delta / 86400)天前"
    }
}

// MARK: - Adaptive Light/Dark Palette & Feed Image Components (iOS 16.6 HIG)

private enum AgentHubPalette {
    /// Always-high-contrast user message bubble background driven directly by SwiftUI `@Environment(\.colorScheme)`
    /// so in-app Light/Dark overrides inside `.sheet` never desync from UIKit's underlying `UITraitCollection`.
    static func userBubbleFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.14, green: 0.46, blue: 0.92)
            : Color(red: 0.11, green: 0.11, blue: 0.12)
    }

    static func userBubbleStroke(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.16)
            : Color.black.opacity(0.08)
    }

    static func toastBackground(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(white: 0.20, opacity: 0.94)
            : Color(white: 0.08, opacity: 0.84)
    }
}

private struct AgentFeedImageStrip: View {
    let images: [AgentFeedImage]
    let alignment: HorizontalAlignment
    let onSelect: (AgentFeedImage) -> Void

    private static func decodeUIImage(_ item: AgentFeedImage) -> UIImage? {
        guard let data = Data(base64Encoded: item.dataBase64, options: .ignoreUnknownCharacters) else { return nil }
        return UIImage(data: data)
    }

    var body: some View {
        if images.count == 1, let only = images.first {
            singleImageView(only)
        } else {
            let columns = [
                GridItem(.fixed(122), spacing: 6),
                GridItem(.fixed(122), spacing: 6),
            ]
            LazyVGrid(columns: columns, alignment: alignment, spacing: 6) {
                ForEach(images) { img in
                    gridTileView(img)
                }
            }
        }
    }

    @ViewBuilder
    private func singleImageView(_ img: AgentFeedImage) -> some View {
        if let uiImage = Self.decodeUIImage(img) {
            let ratio: CGFloat = {
                if let w = img.width, let h = img.height, w > 0, h > 0 {
                    return CGFloat(w) / CGFloat(h)
                }
                let s = uiImage.size
                return s.height > 0 ? (s.width / s.height) : 1.33
            }()
            let clampedRatio = min(2.2, max(0.55, ratio))
            let maxW: CGFloat = 244
            let maxH: CGFloat = 260
            let fittedW = min(maxW, maxH * clampedRatio)
            let fittedH = fittedW / clampedRatio

            Button {
                AgentHubStyle.tapHaptic(.light)
                onSelect(img)
            } label: {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: fittedW, height: fittedH)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.75)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看发送的图片")
        } else {
            fallbackBadge
        }
    }

    @ViewBuilder
    private func gridTileView(_ img: AgentFeedImage) -> some View {
        if let uiImage = Self.decodeUIImage(img) {
            Button {
                AgentHubStyle.tapHaptic(.light)
                onSelect(img)
            } label: {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 122, height: 122)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color(uiColor: .separator).opacity(0.45), lineWidth: 0.75)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看发送的图片")
        } else {
            fallbackBadge
        }
    }

    private var fallbackBadge: some View {
        Label("图片", systemImage: "photo")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

private struct AgentFeedImageLightboxView: View {
    let image: AgentFeedImage
    @Environment(\.dismiss) private var dismiss
    @State private var zoomed = false

    private var uiImage: UIImage? {
        guard let data = Data(base64Encoded: image.dataBase64, options: .ignoreUnknownCharacters) else { return nil }
        return UIImage(data: data)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            if let uiImage {
                GeometryReader { geo in
                    ScrollView([.horizontal, .vertical], showsIndicators: false) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .frame(
                                width: zoomed ? geo.size.width * 2.1 : geo.size.width,
                                height: zoomed ? geo.size.height * 2.1 : geo.size.height
                            )
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    zoomed.toggle()
                                }
                            }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("无法解码该图片")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Button {
                AgentHubStyle.tapHaptic(.light)
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.20), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 14)
            .padding(.trailing, 16)
            .accessibilityLabel("关闭图片预览")
        }
        .preferredColorScheme(.dark)
    }
}
