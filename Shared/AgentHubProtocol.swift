import Foundation

/// Canonical run state for any monitored or controlled Agent session across Antigravity, Codex, and Claude.
enum AgentRunStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case running
    case waitingForUser = "waiting_for_user"
    case approval
    case completed
    case failed
    case cancelled
    case idle
}

/// Terminal-guarded state transition table inspired by OKtaMind's 5x5 runState invariant:
/// Once a turn reaches a terminal state (`completed` / `failed` / `cancelled`), late or stale events
/// cannot silently revert it to `running` or overwrite `completed` with `failed`.
/// The only legal terminal refinement is `completed -> waitingForUser` / `approval`.
enum AgentRunStatusMachine {
    static let allowedTransitions: [AgentRunStatus: Set<AgentRunStatus>] = [
        .idle: [.idle, .running, .waitingForUser, .approval, .completed, .failed, .cancelled],
        .running: [.running, .waitingForUser, .approval, .completed, .failed, .cancelled, .idle],
        .waitingForUser: [.running, .waitingForUser, .approval, .completed, .failed, .cancelled, .idle],
        .approval: [.running, .waitingForUser, .approval, .completed, .failed, .cancelled, .idle],
        .completed: [.completed, .waitingForUser, .approval],
        .failed: [.failed],
        .cancelled: [.cancelled],
    ]

    static func canTransition(from: AgentRunStatus, to: AgentRunStatus, sameTurn: Bool) -> Bool {
        // A brand-new turn starts a fresh lifecycle and may transition freely.
        guard sameTurn else { return true }
        return allowedTransitions[from]?.contains(to) ?? true
    }

    static func apply(current: AgentRunStatus, next: AgentRunStatus, sameTurn: Bool) -> AgentRunStatus {
        canTransition(from: current, to: next, sameTurn: sameTurn) ? next : current
    }
}

/// Host process occupancy classification for an Agent session, enabling fork-safe / lock-safe UI & routing.
enum AgentOccupancyKind: String, Codable, Equatable, Hashable, Sendable {
    case free
    case desktopWindow = "desktop_window"
    case desktopBackground = "desktop_background"
    case terminalCLI = "terminal_cli"
    case backgroundDaemon = "background_daemon"
    case subagentOrOrphan = "subagent_or_orphan"
}

/// Authoritative process/lock occupancy metadata discovered on the Mac host before the user even hits Send.
struct AgentOccupancyInfo: Codable, Equatable, Hashable, Sendable {
    let kind: AgentOccupancyKind
    /// Human-readable host name, e.g. "Claude Desktop", "Codex Desktop", "iTerm2", "Terminal", "Ghostty", "Claude --bg".
    var hostApp: String? = nil
    var pid: Int32? = nil
    var cwd: String? = nil
    /// Whether Sharkode can safely send directly into this exact sessionID without lock/fork corruption.
    var writable: Bool = true
    /// Concise explanation shown in the iOS session banner when `writable == false`.
    var readOnlyReason: String? = nil
    /// Short background job identifier when managed by `claude --bg`.
    var jobID: String? = nil
}

struct AgentSessionSummary: Codable, Identifiable, Equatable, Hashable, Sendable {
    /// Global stable identifier: "<provider>:<sessionID>"
    let id: String
    /// "antigravity", "codex", or "claude"
    let provider: String
    let providerName: String
    let sessionID: String
    let title: String
    let preview: String
    var workspace: String? = nil
    /// Full absolute workspace directory path on the Mac host (e.g. "/path/to/workspace").
    var workspacePath: String? = nil
    var model: String? = nil
    var status: AgentRunStatus
    let updatedAt: Int64
    var startedAt: Int64? = nil
    var turnKey: String? = nil
    var contextUsedTokens: Int? = nil
    var contextWindowTokens: Int? = nil
    var quotaRemaining: Double? = nil
    /// True when an active desktop GUI / CLI process currently holds this session live.
    var isLiveDesktopHosted: Bool = false
    /// Associated Mac window ID (`"<pid>/<wid>"`) if an open desktop window matches this session.
    var boundWindowID: String? = nil
    /// True when the Mac screen is unlocked and frontmost focus is currently on this Agent app.
    var macFocused: Bool? = nil
    /// True when the user has already viewed/interacted with this completed turn on the Mac.
    var readOnMac: Bool? = nil
    /// Live writer-lock / process occupancy metadata (host app, PID, CWD, writable/read-only guidance).
    var occupancy: AgentOccupancyInfo? = nil
    /// Explicit subagent marker so Hub lists, provider filters, and Dynamic Island strictly exclude child subagents.
    var isSubagent: Bool? = nil

    var contextUsageRatio: Double? {
        guard let used = contextUsedTokens, let window = contextWindowTokens, window > 0 else { return nil }
        return min(1.0, max(0.0, Double(used) / Double(window)))
    }
}

/// Lightweight thumbnail image attached to a user or assistant feed item (backward-compatible optional payload).
struct AgentFeedImage: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    /// MIME type such as "image/jpeg" or "image/png".
    let mediaType: String
    /// Base64-encoded compressed thumbnail bytes ready for direct display on iOS.
    let dataBase64: String
    var width: Int? = nil
    var height: Int? = nil
}

struct AgentFeedItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    /// "user", "assistant", "thinking", "tool", "error", or "notice"
    let kind: String
    /// "running", "done", or "failed"
    var state: String
    var text: String
    var detail: String? = nil
    var output: String? = nil
    /// Marks whether an assistant text block is a final turn answer (`true`) or intermediate tool narration (`false`).
    var isFinalAnswer: Bool? = nil
    var timestamp: Int64? = nil
    /// Optional attached images stripped from raw prompt markers and delivered as compressed thumbnails.
    var images: [AgentFeedImage]? = nil
}

struct AgentFeedSnapshot: Codable, Equatable, Sendable {
    let session: AgentSessionSummary
    let offset: UInt64
    let reset: Bool
    let items: [AgentFeedItem]
}

struct AgentSendRequest: Codable, Equatable, Sendable {
    /// Client-generated idempotency key so 5G reconnect retries never execute the same prompt twice.
    let submissionID: UUID
    /// "antigravity", "codex", or "claude"
    let provider: String
    /// Nil creates a new native session in the official client's own backend/store.
    var sessionID: String? = nil
    let text: String
    var title: String? = nil
    var workspacePath: String? = nil
    var boundWindowID: String? = nil
    /// Optional source session ID to fork safely (`claude --bg --resume <id> --fork-session`) when the original is read-only.
    var forkFromSessionID: String? = nil
}

struct AgentControlRequest: Codable, Equatable, Sendable {
    let submissionID: UUID
    let provider: String
    let sessionID: String
    /// "approve", "deny", or "stop"
    let action: String
    var boundWindowID: String? = nil
}

struct AgentActionReceipt: Codable, Equatable, Sendable {
    let submissionID: UUID
    let ok: Bool
    /// "desktop_gui", "antigravity_ls_api", "codex_app_server", "codex_native_cli", "claude_bg_cli", "claude_native_cli", or "idempotent_replay"
    let route: String
    var sessionID: String? = nil
    var queued: Bool = false
    let note: String
}

/// O(n + m) KMP suffix-prefix overlap and stable-key timeline merger for mobile reconnect replay.
/// Guarantees zero duplicate text or overwritten tool cards across intermittent 5G reconnects.
enum AgentTimelineMerger {
    /// Returns the longest length `k` such that the last `k` characters of `left` equal the first `k` characters of `right`.
    static func longestSuffixPrefixOverlap(_ left: String, _ right: String) -> Int {
        let lChars = Array(left)
        let rChars = Array(right)
        let m = rChars.count
        guard m > 0, !lChars.isEmpty else { return 0 }

        var pi = [Int](repeating: 0, count: m)
        if m > 1 {
            for i in 1..<m {
                var j = pi[i - 1]
                while j > 0 && rChars[i] != rChars[j] { j = pi[j - 1] }
                if rChars[i] == rChars[j] { j += 1 }
                pi[i] = j
            }
        }

        var j = 0
        let start = max(0, lChars.count - m)
        for i in start..<lChars.count {
            while j > 0 && lChars[i] != rChars[j] { j = pi[j - 1] }
            if lChars[i] == rChars[j] { j += 1 }
            if j == m { return m }
        }
        return j
    }

    static func combineText(_ previous: String, _ next: String) -> String {
        let left = previous.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        if left == right || left.hasSuffix(right) { return left }
        if right.hasPrefix(left) { return right }
        let overlap = longestSuffixPrefixOverlap(left, right)
        if overlap > 0 {
            let suffix = String(Array(right)[overlap...])
            return left + suffix
        }
        return left + "\n\n" + right
    }

    /// Merges incremental `incoming` items into `existing` by stable `id`, preserving timeline order.
    static func merge(existing: [AgentFeedItem], incoming: [AgentFeedItem], reset: Bool) -> [AgentFeedItem] {
        if reset { return incoming }
        guard !incoming.isEmpty else { return existing }
        var merged = existing
        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(merged.count + incoming.count)
        for (idx, item) in merged.enumerated() {
            indexByID[item.id] = idx
        }
        for item in incoming {
            if let existingIdx = indexByID[item.id] {
                var updated = merged[existingIdx]
                if item.kind == "assistant" || item.kind == "thinking" {
                    updated.text = combineText(updated.text, item.text)
                    if let nextOut = item.output, !nextOut.isEmpty {
                        updated.output = updated.output.map { combineText($0, nextOut) } ?? nextOut
                    }
                } else {
                    if !item.text.isEmpty { updated.text = item.text }
                    if let nextOut = item.output { updated.output = nextOut }
                }
                updated.state = item.state
                if let detail = item.detail { updated.detail = detail }
                if let finalFlag = item.isFinalAnswer { updated.isFinalAnswer = finalFlag }
                if let ts = item.timestamp { updated.timestamp = ts }
                if let imgs = item.images, !imgs.isEmpty { updated.images = imgs }
                merged[existingIdx] = updated
            } else {
                indexByID[item.id] = merged.count
                merged.append(item)
            }
        }
        return merged
    }
}
