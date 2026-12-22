import Foundation

/// Insert mode when sharing selected text into an in-app draft box.
enum AgentDraftInsertMode: String, CaseIterable, Identifiable, Sendable {
    case append
    case replace

    var id: String { rawValue }

    var label: String {
        switch self {
        case .append: return "追加到末尾"
        case .replace: return "替换原有内容"
        }
    }
}

/// iOS-side reactive state store for Sharkode's official-source no-video Agent Hub.
/// Maintains session list, incremental tail polling for the active feed, 5x5 terminal-guarded status updates,
/// per-session draft buffers (for in-app selection sharing), and O(n+m) KMP reconnect deduplication.
@MainActor
final class AgentHubStore: ObservableObject {
    @Published private(set) var sessions: [AgentSessionSummary] = []
    @Published private(set) var loadingSessions: Bool = false
    @Published private(set) var activeSession: AgentSessionSummary?
    @Published private(set) var feedItems: [AgentFeedItem] = []
    /// Increments only when feed content mutates (new item OR streaming text growth) for zero-jank bottom pinning.
    @Published private(set) var streamContentVersion: Int = 0
    @Published private(set) var loadingFeed: Bool = false
    @Published private(set) var sending: Bool = false
    @Published private(set) var lastReceiptNote: String = ""
    @Published private(set) var errorMessage: String = ""
    /// Non-published per-session draft store so typing into the composer NEVER triggers full-feed SwiftUI redraws.
    var draftsBySessionID: [String: String] = [:]
    /// Bumped only when an external action (selection share / send clear) updates a session draft.
    @Published private(set) var externalDraftRevision: Int = 0
    /// When set, `AgentHubSheet` automatically navigates to this session (e.g. after sharing or forking).
    @Published var pendingNavigationSession: AgentSessionSummary? = nil

    private static let lastWorkspaceDefaultsKey = "agentHub.lastWorkspacePath"

    private weak var model: PhoneModel?
    private var feedOffset: UInt64 = 0
    private var feedPollTask: Task<Void, Never>?
    private var statusBySessionID: [String: (status: AgentRunStatus, turnKey: String?)] = [:]

    /// Dynamically collects unique workspace directory paths observed from live/recent Mac sessions,
    /// ordered by preferred provider first, then remembered choice, then recency.
    func recentWorkspacePaths(preferredProvider: String? = nil) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        func appendIfValid(_ raw: String?) {
            guard let path = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty,
                  (path.hasPrefix("/") || path.hasPrefix("~")),
                  seen.insert(path).inserted else { return }
            ordered.append(path)
        }
        let targetProvider = preferredProvider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let targetProvider, !targetProvider.isEmpty, targetProvider != "all" {
            for s in sessions where s.provider == targetProvider {
                appendIfValid(s.workspacePath)
            }
        }
        appendIfValid(UserDefaults.standard.string(forKey: Self.lastWorkspaceDefaultsKey))
        for s in sessions {
            appendIfValid(s.workspacePath)
        }
        return ordered
    }

    /// Resolves a dynamic default workspace path for new/forked sessions without hardcoding any user directory.
    func defaultWorkspacePath(forProvider provider: String? = nil) -> String {
        recentWorkspacePaths(preferredProvider: provider).first ?? ""
    }

    func rememberWorkspacePath(_ raw: String?) {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: Self.lastWorkspaceDefaultsKey)
    }

    func attach(to model: PhoneModel) {
        self.model = model
    }

    func resetForDeviceChange() {
        stopFeedPolling()
        sessions = []
        activeSession = nil
        feedItems = []
        feedOffset = 0
        statusBySessionID.removeAll()
        draftsBySessionID.removeAll()
        pendingNavigationSession = nil
        sending = false
        lastReceiptNote = ""
        errorMessage = ""
    }

    // MARK: - Selection Sharing & Draft Management

    nonisolated static func mergeDraft(
        existing: String,
        incoming: String,
        mode: AgentDraftInsertMode
    ) -> String {
        let cleanIncoming = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIncoming.isEmpty else { return existing }
        switch mode {
        case .replace:
            return cleanIncoming
        case .append:
            let trimmedExisting = existing.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedExisting.isEmpty { return cleanIncoming }
            return trimmedExisting + "\n\n" + cleanIncoming
        }
    }

    func draftText(for sessionGlobalID: String) -> String {
        draftsBySessionID[sessionGlobalID] ?? ""
    }

    func setDraftText(_ text: String, for sessionGlobalID: String) {
        if text.isEmpty {
            draftsBySessionID.removeValue(forKey: sessionGlobalID)
        } else {
            draftsBySessionID[sessionGlobalID] = text
        }
    }

    func applySharedText(_ text: String, toSessionID sessionGlobalID: String, mode: AgentDraftInsertMode) {
        let current = draftsBySessionID[sessionGlobalID] ?? ""
        draftsBySessionID[sessionGlobalID] = Self.mergeDraft(existing: current, incoming: text, mode: mode)
        externalDraftRevision &+= 1
    }

    func applySharedTextToMainDraft(_ text: String, mode: AgentDraftInsertMode) {
        guard let model else { return }
        model.draft = Self.mergeDraft(existing: model.draft, incoming: text, mode: mode)
        model.preserveDraft()
    }

    // MARK: - Session List & Feed Polling

    func refreshSessions(provider: String? = nil, limit: Int = 40, silent: Bool = false) async {
        guard let pairing = model?.pairing else { return }
        if !silent { loadingSessions = true }
        defer { if !silent { loadingSessions = false } }
        do {
            let snap = try await CloudTransport.exchange(.agentSessions(provider, limit), pairing: pairing)
            let incoming = (snap.agentSessions ?? []).filter { $0.isSubagent != true }
            sessions = incoming.map(applyStatusGuard)
            if let current = activeSession, let updated = sessions.first(where: { $0.id == current.id }) {
                activeSession = updated
            }
            errorMessage = ""
        } catch {
            if !silent {
                errorMessage = error.localizedDescription
            }
        }
    }

    func openSession(_ summary: AgentSessionSummary) {
        stopFeedPolling()
        activeSession = summary
        feedItems = []
        feedOffset = 0
        lastReceiptNote = ""
        errorMessage = ""
        feedPollTask = Task { [weak self] in
            guard let self else { return }
            await self.fetchFeedOnce(initial: true)
            while !Task.isCancelled {
                let isActive = self.activeSession?.status == .running
                    || self.activeSession?.status == .approval
                    || self.activeSession?.status == .waitingForUser
                let intervalMs: UInt64 = isActive ? 1200 : 3500
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard !Task.isCancelled else { break }
                await self.fetchFeedOnce(initial: false)
            }
        }
    }

    func closeSession() {
        stopFeedPolling()
        activeSession = nil
        feedItems = []
        feedOffset = 0
    }

    func stopFeedPolling() {
        feedPollTask?.cancel()
        feedPollTask = nil
    }

    func fetchFeedOnce(initial: Bool) async {
        guard let pairing = model?.pairing, let current = activeSession else { return }
        if initial { loadingFeed = true }
        defer { if initial { loadingFeed = false } }
        do {
            let snap = try await CloudTransport.exchange(
                .agentFeed(current.provider, current.sessionID, initial ? 0 : feedOffset),
                pairing: pairing
            )
            guard let feed = snap.agentFeed, activeSession?.id == current.id else { return }
            let guardedSession = applyStatusGuard(feed.session)
            if activeSession != guardedSession {
                activeSession = guardedSession
            }
            if let idx = sessions.firstIndex(where: { $0.id == guardedSession.id }), sessions[idx] != guardedSession {
                sessions[idx] = guardedSession
            }
            let incomingUserTexts = Set(
                feed.items
                    .filter { $0.kind == "user" }
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            )
            let prunedExisting: [AgentFeedItem] = incomingUserTexts.isEmpty
                ? feedItems
                : feedItems.filter { item in
                    guard item.id.hasPrefix("local-") else { return true }
                    return !incomingUserTexts.contains(item.text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            let merged = AgentTimelineMerger.merge(existing: prunedExisting, incoming: feed.items, reset: feed.reset)
            if merged != feedItems {
                feedItems = merged
                streamContentVersion &+= 1
            }
            feedOffset = feed.offset
            if !errorMessage.isEmpty {
                errorMessage = ""
            }
        } catch {
            if initial {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Write, Create, Fork & Control

    @discardableResult
    func sendMessage(_ rawText: String) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let pairing = model?.pairing, let current = activeSession else { return false }
        sending = true
        errorMessage = ""
        defer { sending = false }

        let submissionID = UUID()
        let optimisticID = "local-\(submissionID.uuidString)"
        let optimistic = AgentFeedItem(
            id: optimisticID,
            kind: "user",
            state: "running",
            text: text,
            timestamp: Int64(Date().timeIntervalSince1970)
        )
        feedItems.append(optimistic)
        streamContentVersion &+= 1

        let req = AgentSendRequest(
            submissionID: submissionID,
            provider: current.provider,
            sessionID: current.sessionID,
            text: text,
            title: current.title,
            workspacePath: current.workspacePath ?? current.workspace,
            boundWindowID: current.boundWindowID
        )
        do {
            let snap = try await CloudTransport.exchange(.agentSend(req), pairing: pairing)
            if let receipt = snap.agentReceipt {
                lastReceiptNote = receipt.note
            }
            if let idx = feedItems.firstIndex(where: { $0.id == optimisticID }) {
                feedItems[idx].state = "done"
            }
            setDraftText("", for: current.id)
            externalDraftRevision &+= 1
            await fetchFeedOnce(initial: false)
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                await self?.fetchFeedOnce(initial: false)
            }
            return true
        } catch {
            feedItems.removeAll { $0.id == optimisticID }
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func createSession(
        provider: String,
        text rawText: String,
        title: String? = nil,
        workspacePath: String? = nil,
        forkFromSessionID: String? = nil
    ) async -> AgentSessionSummary? {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let pairing = model?.pairing else { return nil }
        sending = true
        errorMessage = ""
        defer { sending = false }

        let req = AgentSendRequest(
            submissionID: UUID(),
            provider: provider,
            sessionID: nil,
            text: text,
            title: title,
            workspacePath: workspacePath,
            forkFromSessionID: forkFromSessionID
        )
        do {
            let snap = try await CloudTransport.exchange(.agentSend(req), pairing: pairing)
            rememberWorkspacePath(workspacePath)
            if let receipt = snap.agentReceipt {
                lastReceiptNote = receipt.note
            }
            let createdID = snap.agentReceipt?.sessionID
            // Give the official backend a brief moment to persist the new transcript header.
            try? await Task.sleep(for: .milliseconds(550))
            await refreshSessions(limit: 40)
            let resolved: AgentSessionSummary?
            if let createdID, !createdID.isEmpty,
               let match = sessions.first(where: { $0.provider == provider && ($0.sessionID == createdID || $0.sessionID.hasPrefix(createdID)) }) {
                resolved = match
            } else {
                resolved = sessions.first(where: { $0.provider == provider })
            }
            if let resolved {
                pendingNavigationSession = resolved
            }
            return resolved
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func controlActiveSession(_ action: String) async -> Bool {
        guard let pairing = model?.pairing, let current = activeSession else { return false }
        sending = true
        errorMessage = ""
        defer { sending = false }

        let req = AgentControlRequest(
            submissionID: UUID(),
            provider: current.provider,
            sessionID: current.sessionID,
            action: action,
            boundWindowID: current.boundWindowID
        )
        do {
            let snap = try await CloudTransport.exchange(.agentControl(req), pairing: pairing)
            if let receipt = snap.agentReceipt {
                lastReceiptNote = receipt.note
            }
            await fetchFeedOnce(initial: false)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func applyStatusGuard(_ incoming: AgentSessionSummary) -> AgentSessionSummary {
        var guarded = incoming
        if let prev = statusBySessionID[incoming.id] {
            let sameTurn = (prev.turnKey != nil && prev.turnKey == incoming.turnKey)
            guarded.status = AgentRunStatusMachine.apply(current: prev.status, next: incoming.status, sameTurn: sameTurn)
        }
        statusBySessionID[incoming.id] = (guarded.status, guarded.turnKey)
        return guarded
    }
}
