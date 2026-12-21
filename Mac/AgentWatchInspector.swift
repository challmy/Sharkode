import AppKit
import ApplicationServices
import Darwin
import Foundation
import SQLite3

struct WatchObservation: Equatable, Sendable {
    var kind: String          // "running", "approval", "input_required", "failed", "idle"
    var appName: String       // "Claude", "Codex", "Antigravity", "Cursor", ...
    var appKey: String        // "claude", "codex", "antigravity", "cursor", or bundleID
    var sessionTitle: String  // Clean conversation/window title
    var summary: String       // Short context (< 40 chars) for notification banners
    var taskStartedAt: Int64? // Exact Unix epoch seconds when the current agent turn actually started
    var quotaRemaining: Double? // 0.0...1.0 real subscription remaining ratio when available
    var turnKey: String?      // Distinct turn/session identity so old finished turns never re-fire
    var idleConfirmPolls: Int = 3 // Consecutive idle polls required before emitting turn_finished
    var sessionID: String? = nil  // Authoritative conversation/session ID to isolate multi-tab windows
    var lastActivityAt: Int64? = nil // Last disk activity epoch seconds to drop stale historical turns
    var macFocused: Bool = false  // True when Mac is unlocked and frontmost focus is on this Agent app
    var readOnMac: Bool = false   // True when the user has already viewed/interacted with this completed turn on Mac
}

/// Thread-safe Mac foreground focus & local "already read on Mac" tracker shared by `Host` and `AgentHubReader`.
/// Strictly separates static `macFocused` (for the 2x2 focus/foreground routing matrix) from active
/// post-completion reading (`readOnMac`), so leaving Mac on an Agent window while away still allows
/// low-intrusion Dynamic Island alerts until the user actually focuses or interacts on Mac.
final class MacAgentAttentionTracker: @unchecked Sendable {
    static let shared = MacAgentAttentionTracker()

    struct ReadSyncEvent: Sendable {
        let handle: String
        let appName: String
        let appKey: String
        let sessionTitle: String
        let turnKey: String
    }

    private struct CompletedTurnRecord {
        let turnKey: String
        let sessionID: String
        let handle: String
        let appName: String
        let appKey: String
        let sessionTitle: String
        let completedAt: TimeInterval
        let focusedAtCompletion: Bool
        var markedRead: Bool
    }

    private let lock = NSLock()
    private var completedByTurnKey: [String: CompletedTurnRecord] = [:]
    private var readTurnKeys = Set<String>()
    private var readTurnKeyOrder: [String] = []
    private var pendingReadEvents: [ReadSyncEvent] = []

    private init() {}

    static func isMacScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber, lockedNum.boolValue { return true }
        return false
    }

    static func currentFrontmostAgentKey() -> (appKey: String, pid: pid_t, windowTitle: String)? {
        guard !isMacScreenLocked(), let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let ident = AgentWatchInspector.identify(
            pid: front.processIdentifier,
            fallbackName: front.localizedName ?? "",
            fallbackBundleID: front.bundleIdentifier ?? ""
        )
        let title = frontmostWindowTitle(pid: front.processIdentifier) ?? ""
        return (ident.appKey, front.processIdentifier, title)
    }

    private static func frontmostWindowTitle(pid: pid_t) -> String? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for row in list {
            guard (row[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  ((row[kCGWindowLayer as String] as? Int) ?? 0) == 0 else { continue }
            if let title = row[kCGWindowName as String] as? String, !title.isEmpty {
                return title
            }
        }
        return nil
    }

    /// Returns seconds elapsed since the most recent physical Mac keyboard/mouse/scroll HID event.
    static func secondsSinceLocalHIDInput() -> TimeInterval {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
        var best = TimeInterval.greatestFiniteMagnitude
        for eventType in types {
            let secs = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: eventType)
            if secs.isFinite && secs >= 0 && secs < best {
                best = secs
            }
        }
        return best == .greatestFiniteMagnitude ? 9999 : best
    }

    func isFocusedOn(appKey: String) -> Bool {
        let normalized = appKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, let front = Self.currentFrontmostAgentKey() else { return false }
        return front.appKey.lowercased() == normalized
    }

    /// Marks older completed turns for the same session as read once a newer turn starts.
    func noteActiveTurn(sessionID: String?, turnKey: String?) {
        guard let sid = sessionID, !sid.isEmpty else { return }
        let currentTK = turnKey ?? ""
        lock.withLock {
            for (tk, rec) in completedByTurnKey where rec.sessionID == sid && tk != currentTK {
                if !rec.markedRead {
                    var updated = rec
                    updated.markedRead = true
                    completedByTurnKey[tk] = updated
                    recordReadTurnKeyLocked(tk)
                    pendingReadEvents.append(ReadSyncEvent(
                        handle: rec.handle,
                        appName: rec.appName,
                        appKey: rec.appKey,
                        sessionTitle: rec.sessionTitle,
                        turnKey: tk
                    ))
                }
            }
        }
    }

    func noteTurnCompleted(
        turnKey: String?,
        sessionID: String?,
        handle: String,
        appName: String,
        appKey: String,
        sessionTitle: String,
        macFocused: Bool,
        now: TimeInterval = Date().timeIntervalSince1970
    ) {
        guard let tk = turnKey?.trimmingCharacters(in: .whitespacesAndNewlines), !tk.isEmpty else { return }
        lock.withLock {
            if readTurnKeys.contains(tk) { return }
            completedByTurnKey[tk] = CompletedTurnRecord(
                turnKey: tk,
                sessionID: sessionID ?? "",
                handle: handle,
                appName: appName,
                appKey: appKey.lowercased(),
                sessionTitle: sessionTitle,
                completedAt: now,
                focusedAtCompletion: macFocused,
                markedRead: false
            )
            if completedByTurnKey.count > 128 {
                let cutoff = now - 3600
                completedByTurnKey = completedByTurnKey.filter { $0.value.completedAt >= cutoff }
            }
        }
    }

    /// Evaluates whether any recently completed turns have now been read on Mac:
    /// 1) Focus was elsewhere at completion, and user subsequently switched Mac focus onto that Agent window; OR
    /// 2) Focus was already on that Agent at completion, and physical Mac keyboard/mouse activity occurred AFTER completion.
    func pollMacReadState(now: TimeInterval = Date().timeIntervalSince1970) {
        guard let front = Self.currentFrontmostAgentKey() else { return }
        let hidIdle = Self.secondsSinceLocalHIDInput()
        let lastHIDTime = now - hidIdle
        let frontKey = front.appKey.lowercased()
        let frontTitle = front.windowTitle.lowercased()

        lock.withLock {
            for (tk, rec) in completedByTurnKey {
                guard !rec.markedRead else { continue }
                if now - rec.completedAt > 3600 { continue }
                guard rec.appKey == frontKey else { continue }

                // For multi-tab desktop windows (e.g. Antigravity), require the visible window title
                // to match this conversation when both titles are available, so viewing Tab A does not mark Tab B read.
                let cleanRecTitle = rec.sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let titleMatches: Bool = {
                    if frontTitle.isEmpty || cleanRecTitle.isEmpty { return true }
                    return frontTitle.contains(cleanRecTitle) || cleanRecTitle.contains(frontTitle)
                }()
                guard titleMatches else { continue }

                let switchedBackToRead = !rec.focusedAtCompletion && hidIdle < 12.0
                let interactedAfterCompletion = rec.focusedAtCompletion && lastHIDTime > (rec.completedAt + 1.0)
                if switchedBackToRead || interactedAfterCompletion {
                    var updated = rec
                    updated.markedRead = true
                    completedByTurnKey[tk] = updated
                    recordReadTurnKeyLocked(tk)
                    pendingReadEvents.append(ReadSyncEvent(
                        handle: rec.handle,
                        appName: rec.appName,
                        appKey: rec.appKey,
                        sessionTitle: rec.sessionTitle,
                        turnKey: tk
                    ))
                }
            }
        }
    }

    func isReadOnMac(turnKey: String?) -> Bool {
        guard let tk = turnKey?.trimmingCharacters(in: .whitespacesAndNewlines), !tk.isEmpty else { return false }
        return lock.withLock { readTurnKeys.contains(tk) }
    }

    func drainNewlyReadEvents() -> [ReadSyncEvent] {
        lock.withLock {
            guard !pendingReadEvents.isEmpty else { return [] }
            let out = pendingReadEvents
            pendingReadEvents.removeAll(keepingCapacity: true)
            return out
        }
    }

    private func recordReadTurnKeyLocked(_ key: String) {
        guard readTurnKeys.insert(key).inserted else { return }
        readTurnKeyOrder.append(key)
        if readTurnKeyOrder.count > 256 {
            let drop = readTurnKeyOrder.count - 256
            for old in readTurnKeyOrder.prefix(drop) {
                readTurnKeys.remove(old)
            }
            readTurnKeyOrder.removeFirst(drop)
        }
    }
}

enum AgentWatchInspector {
    enum ClientKind: Sendable {
        case claudeDesktop
        case codex
        case antigravity
        case cursor
        case other(name: String, bundleID: String)
    }

    static var realUserHome: String {
        let user = NSUserName()
        if !user.isEmpty, FileManager.default.fileExists(atPath: "/Users/\(user)") {
            return "/Users/\(user)"
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    static func identify(pid: pid_t, fallbackName: String, fallbackBundleID: String) -> (kind: ClientKind, appName: String, appKey: String) {
        let running = NSRunningApplication(processIdentifier: pid)
        let rawName = running?.localizedName ?? fallbackName
        let bundleID = (running?.bundleIdentifier ?? fallbackBundleID).lowercased()
        let bundlePath = (running?.bundleURL?.path ?? "").lowercased()
        let lowerName = rawName.lowercased()

        if bundleID == "com.anthropic.claudefordesktop" || lowerName == "claude" {
            return (.claudeDesktop, "Claude", "claude")
        }
        if bundleID == "com.openai.codex" || (bundleID == "com.openai.chat" && lowerName.contains("codex")) {
            return (.codex, "Codex", "codex")
        }
        if bundleID.contains("antigravity") || lowerName.contains("antigravity") || bundlePath.contains("antigravity.app") {
            return (.antigravity, "Antigravity", "antigravity")
        }
        if lowerName == "cursor" || bundleID.contains("todesktop.230313mzl4w4u92") {
            return (.cursor, "Cursor", "cursor")
        }
        let mapped = AgentControls.watchIdentityTitle(name: rawName, bundleID: bundleID, title: "")
        let cleanName = mapped.isEmpty ? rawName : mapped
        let key = bundleID.isEmpty ? lowerName : bundleID
        return (.other(name: cleanName, bundleID: bundleID), cleanName, key)
    }

    static func isAutoWatchCandidate(pid: pid_t, appName: String, bundleID: String) -> Bool {
        let info = identify(pid: pid, fallbackName: appName, fallbackBundleID: bundleID)
        switch info.kind {
        case .claudeDesktop, .codex, .antigravity, .cursor:
            return true
        case .other(_, let bid):
            if ["com.openai.chat", "cn.qwenwork.desktop.mac", "com.work.pc.doubao", "com.tencent.workbuddy.mac"].contains(bid) {
                return true
            }
            return AgentControls.agentName(appName) != nil
        }
    }

    static func cleanWindowTitle(_ raw: String, appName: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            " — \(appName)", " - \(appName)", " · \(appName)",
            " — Antigravity", " - Antigravity",
            " — Claude", " - Claude",
            " — Codex", " - Codex",
            " — ChatGPT", " - ChatGPT",
            " — Cursor", " - Cursor"
        ]
        for suffix in suffixes where text.lowercased().hasSuffix(suffix.lowercased()) {
            text = String(text.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.lowercased() == appName.lowercased() {
            return ""
        }
        return clip(text, maxChars: 48)
    }

    private static func parseISO8601Unix(_ raw: String?) -> Int64? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return Int64(d.timeIntervalSince1970) }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: raw) { return Int64(d.timeIntervalSince1970) }
        return nil
    }

    static func clip(_ raw: String, maxChars: Int) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(max(1, maxChars - 1))) + "…"
    }

    // MARK: - Combined Observation (AX Tree + Local Disk Ground Truth)

    static func inspect(
        pid: pid_t,
        wid: CGWindowID,
        windowTitle: String,
        appName: String,
        bundleID: String,
        axState: String?,
        axSummary: String
    ) -> WatchObservation? {
        let ident = identify(pid: pid, fallbackName: appName, fallbackBundleID: bundleID)
        var sessionTitle = cleanWindowTitle(windowTitle, appName: ident.appName)
        var diskState: String?
        var diskTitle: String = ""
        var diskStartedAt: Int64?
        var diskQuota: Double?
        var diskTurnKey: String?
        var diskSessionID: String?
        var diskLastActivityAt: Int64?
        var diskAuthoritativeExists = false
        var idleConfirmPolls = 3

        switch ident.kind {
        case .claudeDesktop:
            let claude = inspectClaudeLocalState(windowTitle: sessionTitle)
            diskState = claude.state
            diskTitle = claude.title
            diskStartedAt = claude.startedAt
            diskQuota = cachedClaudeQuotaRemaining()
            diskTurnKey = claude.turnKey
            diskSessionID = claude.sessionID
            diskLastActivityAt = claude.lastActivityAt
            idleConfirmPolls = claude.idleConfirmPolls
        case .codex:
            let codex = inspectCodexLocalState(windowTitle: sessionTitle, axState: axState)
            diskState = codex.state
            diskTitle = codex.title
            diskStartedAt = codex.startedAt
            diskQuota = codex.quotaRemaining ?? cachedCodexQuotaRemaining()
            diskTurnKey = codex.turnKey
            diskSessionID = codex.sessionID
            diskLastActivityAt = codex.lastActivityAt
            idleConfirmPolls = codex.idleConfirmPolls
        case .antigravity:
            let agy = inspectAntigravityLocalState(windowTitle: sessionTitle)
            diskState = agy.state
            diskTitle = agy.title
            diskStartedAt = agy.startedAt
            diskQuota = cachedAntigravityQuotaRemaining()
            diskTurnKey = agy.turnKey
            diskSessionID = agy.sessionID
            diskLastActivityAt = agy.lastActivityAt
            diskAuthoritativeExists = agy.dbExists
            idleConfirmPolls = agy.idleConfirmPolls
        case .cursor, .other:
            idleConfirmPolls = 5
        }

        // CRITICAL BUGFIX: When Antigravity SQLite WAL is transiently locked (`SQLITE_BUSY`),
        // NEVER fall back to Electron's unreliable `axState == "idle"` with `turnKey = nil` — skip
        // this poll cleanly so ongoing turns (e.g. background xcodebuild) never fire false completions!
        if diskState == "__db_busy__" {
            return nil
        }

        if !diskTitle.isEmpty {
            sessionTitle = clip(diskTitle, maxChars: 48)
        }

        let macFocused = MacAgentAttentionTracker.shared.isFocusedOn(appKey: ident.appKey)
        let readOnMac = MacAgentAttentionTracker.shared.isReadOnMac(turnKey: diskTurnKey)

        // Priority 1: Human intervention states on AX tree or authoritative disk state always win immediately.
        if let ax = axState, ["approval", "input_required", "failed"].contains(ax) {
            return WatchObservation(
                kind: ax,
                appName: ident.appName,
                appKey: ident.appKey,
                sessionTitle: sessionTitle,
                summary: clip(axSummary, maxChars: 38),
                taskStartedAt: diskStartedAt,
                quotaRemaining: diskQuota,
                turnKey: diskTurnKey,
                sessionID: diskSessionID,
                lastActivityAt: diskLastActivityAt,
                macFocused: macFocused,
                readOnMac: false
            )
        }
        if let ds = diskState, ["approval", "input_required"].contains(ds) {
            return WatchObservation(
                kind: ds,
                appName: ident.appName,
                appKey: ident.appKey,
                sessionTitle: sessionTitle,
                summary: clip(axSummary, maxChars: 38),
                taskStartedAt: diskStartedAt,
                quotaRemaining: diskQuota,
                turnKey: diskTurnKey,
                sessionID: diskSessionID,
                lastActivityAt: diskLastActivityAt,
                macFocused: macFocused,
                readOnMac: false
            )
        }

        // Priority 2: For Antigravity, trust authoritative SQLite `conversation_summaries.db`
        // when it explicitly reports "idle" so stopped windows never falsely show "running".
        let diskExplicitIdleForAntigravity: Bool = {
            if case .antigravity = ident.kind, diskState == "idle" {
                return true
            }
            return false
        }()
        if diskState == "running" || (axState == "running" && !diskExplicitIdleForAntigravity) {
            return WatchObservation(
                kind: "running",
                appName: ident.appName,
                appKey: ident.appKey,
                sessionTitle: sessionTitle,
                summary: "",
                taskStartedAt: diskStartedAt,
                quotaRemaining: diskQuota,
                turnKey: diskTurnKey,
                sessionID: diskSessionID,
                lastActivityAt: diskLastActivityAt,
                macFocused: macFocused,
                readOnMac: false
            )
        }

        if diskState == "failed" {
            return WatchObservation(
                kind: "failed",
                appName: ident.appName,
                appKey: ident.appKey,
                sessionTitle: sessionTitle,
                summary: clip(axSummary, maxChars: 38),
                taskStartedAt: diskStartedAt,
                quotaRemaining: diskQuota,
                turnKey: diskTurnKey,
                sessionID: diskSessionID,
                lastActivityAt: diskLastActivityAt,
                macFocused: macFocused,
                readOnMac: readOnMac
            )
        }

        // When Antigravity has an authoritative SQLite database on disk, never emit `idle`
        // from AX alone without a confirmed disk state & turnKey.
        if diskAuthoritativeExists && diskState != "idle" {
            return nil
        }

        if axState == "idle" || diskState == "idle" {
            return WatchObservation(
                kind: "idle",
                appName: ident.appName,
                appKey: ident.appKey,
                sessionTitle: sessionTitle,
                summary: "",
                taskStartedAt: diskStartedAt,
                quotaRemaining: diskQuota,
                turnKey: diskTurnKey,
                idleConfirmPolls: idleConfirmPolls,
                sessionID: diskSessionID,
                lastActivityAt: diskLastActivityAt,
                macFocused: macFocused,
                readOnMac: readOnMac
            )
        }

        return nil
    }

    // MARK: - 0. Real Subscription Quota Cache (Codex JSONL + Claude CLI OAuth + Antigravity Credits)

    static func quotaRemaining(forProvider provider: String) -> Double? {
        switch provider.lowercased() {
        case "claude":
            return cachedClaudeQuotaRemaining()
        case "codex":
            return cachedCodexQuotaRemaining()
        case "antigravity":
            return cachedAntigravityQuotaRemaining()
        default:
            return nil
        }
    }

    private static let quotaLock = NSLock()
    private static var claudeQuotaCache: (remaining: Double?, fetchedAt: TimeInterval) = (nil, 0)
    private static var claudeQuotaInFlight = false
    private static var codexQuotaCache: (remaining: Double?, fetchedAt: TimeInterval) = (nil, 0)
    private static var agyQuotaCache: (remaining: Double?, fetchedAt: TimeInterval) = (nil, 0)

    /// Reads Claude Code CLI's shared Pro/Max OAuth subscription quota via `GET /api/oauth/usage?skip_spend=1`
    /// strictly read-only (never refreshes or mutates Keychain `refreshToken`, so CLI stays logged in).
    private static func cachedClaudeQuotaRemaining() -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldFetch: Bool = quotaLock.withLock {
            if now - claudeQuotaCache.fetchedAt < 180 || claudeQuotaInFlight {
                return false
            }
            claudeQuotaInFlight = true
            return true
        }
        if shouldFetch {
            DispatchQueue.global(qos: .utility).async {
                let fetched = fetchClaudeQuotaFromKeychain()
                let doneAt = ProcessInfo.processInfo.systemUptime
                quotaLock.withLock {
                    if let fetched {
                        claudeQuotaCache = (fetched, doneAt)
                    } else {
                        // Back off for 3 minutes when token is expired or endpoint unreachable.
                        claudeQuotaCache.fetchedAt = doneAt
                    }
                    claudeQuotaInFlight = false
                }
            }
        }
        return quotaLock.withLock { claudeQuotaCache.remaining }
    }

    private static func fetchClaudeQuotaFromKeychain() -> Double? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        let raw = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty else {
            return nil
        }
        if let expiresAtMs = oauth["expiresAt"] as? Double, expiresAtMs > 0 {
            let nowMs = Date().timeIntervalSince1970 * 1000.0
            if nowMs >= expiresAtMs { return nil }
        }
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage?skip_spend=1") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("claude-code/2.1", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        var result: Double?
        URLSession.shared.dataTask(with: req) { body, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let body,
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return }
            let fiveHour = ((json["five_hour"] as? [String: Any])?["utilization"] as? NSNumber)?.doubleValue
            let sevenDay = ((json["seven_day"] as? [String: Any])?["utilization"] as? NSNumber)?.doubleValue
            if let u = fiveHour ?? sevenDay {
                let normalized = u > 1.0 ? (u / 100.0) : u
                result = max(0.0, min(1.0, 1.0 - normalized))
            }
        }.resume()
        _ = sem.wait(timeout: .now() + 5.0)
        return result
    }

    private static func cachedCodexQuotaRemaining() -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = quotaLock.withLock({ now - codexQuotaCache.fetchedAt < 20 ? codexQuotaCache.remaining : nil }) {
            return cached
        }
        let fetched = readLatestCodexQuotaFromDisk()
        quotaLock.withLock {
            codexQuotaCache = (fetched, now)
        }
        return fetched
    }

    private static func readLatestCodexQuotaFromDisk() -> Double? {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: realUserHome).appendingPathComponent(".codex/sessions")
        guard let years = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        var files: [(mtime: Date, url: URL)] = []
        for y in years.filter({ !$0.lastPathComponent.hasPrefix(".") }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).prefix(2) {
            for m in ((try? fm.contentsOfDirectory(at: y, includingPropertiesForKeys: nil)) ?? [])
                .filter({ !$0.lastPathComponent.hasPrefix(".") }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).prefix(2) {
                for d in ((try? fm.contentsOfDirectory(at: m, includingPropertiesForKeys: nil)) ?? [])
                    .filter({ !$0.lastPathComponent.hasPrefix(".") }).sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).prefix(3) {
                    for f in ((try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []) where f.pathExtension == "jsonl" {
                        if let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                            files.append((mtime, f))
                        }
                    }
                }
            }
        }
        files.sort { $0.mtime > $1.mtime }
        for item in files.prefix(6) {
            let lines = readTailLines(of: item.url, maxBytes: 131_072)
            if let q = extractCodexQuota(from: lines) { return q }
        }
        return nil
    }

    private static func extractCodexQuota(from lines: [String]) -> Double? {
        for line in lines.reversed() {
            guard line.contains("\"rate_limits\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  let limits = payload["rate_limits"] as? [String: Any] else { continue }
            if let primary = limits["primary"] as? [String: Any],
               let used = (primary["used_percent"] as? NSNumber)?.doubleValue {
                return max(0.0, min(1.0, 1.0 - used / 100.0))
            }
            if let secondary = limits["secondary"] as? [String: Any],
               let used = (secondary["used_percent"] as? NSNumber)?.doubleValue {
                return max(0.0, min(1.0, 1.0 - used / 100.0))
            }
        }
        return nil
    }

    private static func cachedAntigravityQuotaRemaining() -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = quotaLock.withLock({ now - agyQuotaCache.fetchedAt < 60 ? agyQuotaCache.remaining : nil }) {
            return cached
        }
        // Only surface genuine numeric credit/quota when explicitly readable from local state.vscdb.
        let path = "\(realUserHome)/Library/Application Support/Antigravity/User/globalStorage/state.vscdb"
        var remaining: Double?
        if FileManager.default.fileExists(atPath: path),
           let b64 = readVscdbItemValue(path: path, key: "antigravityUnifiedStateSync.modelCredits"),
           let raw = Data(base64Encoded: b64) {
            remaining = parseAntigravityCreditRatio(raw)
        }
        quotaLock.withLock {
            agyQuotaCache = (remaining, now)
        }
        return remaining
    }

    private static func readVscdbItemValue(path: String, key: String) -> String? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)
        var stmt: OpaquePointer?
        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        _ = key.withCString { cstr in
            sqlite3_bind_text(stmt, 1, cstr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parses protobuf key/value entries inside `antigravityUnifiedStateSync.modelCredits`:
    /// each entry stores `[marker][protobuf tag/len bytes e.g. \x12\x06\n\x04][base64(protobuf-field-varint)]`.
    private static func parseAntigravityCreditRatio(_ data: Data) -> Double? {
        let bytes = [UInt8](data)
        func isBase64Byte(_ b: UInt8) -> Bool {
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 43 || b == 47 || b == 61
        }
        func decodeVarint(from buf: [UInt8], start: Int) -> Int? {
            guard start < buf.count else { return nil }
            var val = 0
            var shift = 0
            for idx in start..<buf.count {
                let byte = buf[idx]
                val |= Int(byte & 0x7F) << shift
                if (byte & 0x80) == 0 { return val }
                shift += 7
                if shift > 35 { break }
            }
            return nil
        }
        func decodeBase64Varint(after marker: String) -> Int? {
            let needle = Array(marker.utf8)
            guard !needle.isEmpty, bytes.count > needle.count else { return nil }
            var foundAt: Int?
            outer: for i in 0...(bytes.count - needle.count) {
                for j in 0..<needle.count {
                    if bytes[i + j] != needle[j] { continue outer }
                }
                foundAt = i + needle.count
                break
            }
            guard var pos = foundAt else { return nil }
            // Skip protobuf field tags & length bytes (e.g. 0x12 0x06 0x0a 0x04) until base64 token begins.
            let scanLimit = min(bytes.count, pos + 24)
            while pos < scanLimit && !isBase64Byte(bytes[pos]) {
                pos += 1
            }
            var end = pos
            while end < bytes.count && isBase64Byte(bytes[end]) {
                end += 1
            }
            guard end - pos >= 4 else { return nil }
            let b64 = String(bytes: bytes[pos..<end], encoding: .ascii) ?? ""
            guard let decoded = Data(base64Encoded: b64), !decoded.isEmpty else { return nil }
            let d = [UInt8](decoded)
            // Inner payload is usually a single protobuf varint field (e.g. [0x10, 0xE8, 0x07] => field 2 = 1000).
            if d.count >= 2, (d[0] & 0x07) == 0, (d[0] >> 3) >= 1, (d[0] >> 3) <= 15 {
                if let v = decodeVarint(from: d, start: 1) { return v }
            }
            return decodeVarint(from: d, start: 0)
        }
        if let avail = decodeBase64Varint(after: "availableCreditsSentinelKey"),
           let minimum = decodeBase64Varint(after: "minimumCreditAmountForUsageKey"),
           minimum > 0, avail >= 0 {
            let fullRef = Double(max(minimum * 20, avail))
            return max(0.0, min(1.0, Double(avail) / fullRef))
        }
        return nil
    }

    // MARK: - 1. Claude Desktop Local State (~/.claude/sessions/*.json + projects/*.jsonl)

    struct ClaudeTurnEvaluation: Sendable {
        let inFlight: Bool
        let sawExplicitEnd: Bool
        let hasPendingTodos: Bool
        let turnStartedAt: Int64?
        let idleConfirmPolls: Int
    }

    /// Authoritative current-turn state evaluation for Claude Code / Claude Desktop JSONL transcripts.
    /// Shared between `AgentWatchInspector` and `AgentHubReader` so both paths agree 100%.
    static func analyzeClaudeTranscriptLines(_ lines: [String], mtime: Date, isLive: Bool, now: Date = Date()) -> ClaudeTurnEvaluation {
        let age = now.timeIntervalSince(mtime)
        var turnStart: Int64?
        var turnStartIdx = 0

        // Locate the latest genuine user prompt (excluding tool_result-only turns and meta records)
        // so todo checks and end_turn checks never bleed across previous turns.
        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            guard let data = lines[idx].data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "user",
                  obj["isMeta"] as? Bool != true,
                  obj["isCompactSummary"] as? Bool != true else { continue }
            let msg = obj["message"] as? [String: Any]
            let isToolResultOnly: Bool = {
                if let blocks = msg?["content"] as? [[String: Any]], !blocks.isEmpty {
                    return blocks.allSatisfy { ($0["type"] as? String) == "tool_result" }
                }
                return false
            }()
            if !isToolResultOnly {
                turnStart = parseISO8601Unix(obj["timestamp"] as? String)
                turnStartIdx = idx
                break
            }
        }

        // Check current-turn TodoWrite / TaskCreate / TaskUpdate checklist state.
        var latestTodosPending = false
        var taskStates: [String: String] = [:]
        if !lines.isEmpty {
            for idx in turnStartIdx..<lines.count {
                guard let data = lines[idx].data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["type"] as? String) == "assistant",
                      let msg = obj["message"] as? [String: Any],
                      let blocks = msg["content"] as? [[String: Any]] else { continue }
                for b in blocks where (b["type"] as? String) == "tool_use" {
                    let name = (b["name"] as? String) ?? ""
                    let input = b["input"] as? [String: Any] ?? [:]
                    if name == "TodoWrite", let todos = input["todos"] as? [[String: Any]] {
                        latestTodosPending = todos.contains { item in
                            let st = (item["status"] as? String ?? "").lowercased()
                            return st == "pending" || st == "in_progress"
                        }
                    } else if name == "TaskCreate" {
                        let key = (b["id"] as? String) ?? "task-\(idx)"
                        taskStates[key] = "pending"
                    } else if name == "TaskUpdate", let st = (input["status"] as? String)?.lowercased() {
                        let key = (input["taskId"] as? String) ?? (input["id"] as? String) ?? ""
                        if !key.isEmpty { taskStates[key] = st }
                    }
                }
            }
        }
        let hasPendingTodos = latestTodosPending || taskStates.values.contains { $0 == "pending" || $0 == "in_progress" }

        // Walk backward within the current turn only so a newly sent `user` or `tool_result`
        // NEVER skips past itself to match a previous turn's `end_turn`!
        var sawExplicitEnd = false
        for idx in stride(from: lines.count - 1, through: turnStartIdx, by: -1) {
            guard let data = lines[idx].data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if type == "system" {
                let sub = (obj["subtype"] as? String ?? "").lowercased()
                if sub == "stop_hook_summary" || sub == "turn_duration" {
                    sawExplicitEnd = true
                    break
                }
                continue
            }
            if type == "user" {
                guard obj["isMeta"] as? Bool != true, obj["isCompactSummary"] as? Bool != true else { continue }
                // Newest meaningful event in this turn is a user prompt or tool_result awaiting Claude's next step.
                let stillActive = isLive ? (age < 1800) : (age < 900)
                return ClaudeTurnEvaluation(inFlight: stillActive, sawExplicitEnd: false, hasPendingTodos: hasPendingTodos, turnStartedAt: turnStart, idleConfirmPolls: 3)
            }
            if type == "api-request" {
                let stillActive = age < 900
                return ClaudeTurnEvaluation(inFlight: stillActive, sawExplicitEnd: false, hasPendingTodos: hasPendingTodos, turnStartedAt: turnStart, idleConfirmPolls: 3)
            }
            if type == "assistant", let msg = obj["message"] as? [String: Any] {
                let stop = (msg["stop_reason"] as? String ?? "").lowercased()
                let blocks = msg["content"] as? [[String: Any]] ?? []
                let hasToolUse = blocks.contains { ($0["type"] as? String) == "tool_use" }
                if stop == "tool_use" || hasToolUse || stop.isEmpty {
                    // Tool/subagent execution or streaming assistant chunk — keep running up to 30 min.
                    let stillActive = age < 1800
                    return ClaudeTurnEvaluation(inFlight: stillActive, sawExplicitEnd: false, hasPendingTodos: hasPendingTodos, turnStartedAt: turnStart, idleConfirmPolls: 3)
                }
                if stop == "end_turn" || stop == "stop_sequence" || stop == "max_tokens" {
                    if hasPendingTodos && !sawExplicitEnd && age < 20.0 {
                        return ClaudeTurnEvaluation(inFlight: true, sawExplicitEnd: false, hasPendingTodos: true, turnStartedAt: turnStart, idleConfirmPolls: 5)
                    }
                    return ClaudeTurnEvaluation(inFlight: false, sawExplicitEnd: sawExplicitEnd || stop == "end_turn", hasPendingTodos: hasPendingTodos, turnStartedAt: turnStart, idleConfirmPolls: hasPendingTodos && !sawExplicitEnd ? 5 : 3)
                }
            }
        }

        if !sawExplicitEnd && isLive && age < 2.5 {
            return ClaudeTurnEvaluation(inFlight: true, sawExplicitEnd: false, hasPendingTodos: hasPendingTodos, turnStartedAt: turnStart, idleConfirmPolls: 3)
        }
        return ClaudeTurnEvaluation(inFlight: false, sawExplicitEnd: sawExplicitEnd, hasPendingTodos: hasPendingTodos, turnStartedAt: turnStart, idleConfirmPolls: hasPendingTodos ? 5 : 3)
    }

    private static func inspectClaudeLocalState(windowTitle: String) -> (state: String?, title: String, startedAt: Int64?, turnKey: String?, sessionID: String?, lastActivityAt: Int64?, idleConfirmPolls: Int) {
        let fm = FileManager.default
        let sessionsDir = URL(fileURLWithPath: realUserHome).appendingPathComponent(".claude/sessions")
        guard let urls = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return (nil, "", nil, nil, nil, nil, 3)
        }
        let jsonFiles = urls.filter { $0.pathExtension == "json" }
        struct SessionMeta {
            let pid: Int32
            let sessionId: String
            let name: String
            let status: String
            let updatedAt: Double
            let entrypoint: String
        }
        var candidates: [SessionMeta] = []
        for url in jsonFiles {
            guard let data = try? Data(contentsOf: url),
                  data.count < 16_384,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pidNum = obj["pid"] as? Int,
                  let sid = obj["sessionId"] as? String else { continue }
            let cPid = Int32(pidNum)
            if cPid > 0, kill(cPid, 0) != 0, errno == ESRCH { continue }
            // Skip pre-warmed spare pool slots and subagent/sidechain session metadata so they never hijack Dynamic Island.
            if (obj["spare"] as? Bool) == true { continue }
            if (obj["isSidechain"] as? Bool) == true { continue }
            if let parentSid = obj["parentSessionId"] as? String, !parentSid.isEmpty { continue }
            let kindStr = (obj["kind"] as? String ?? "").lowercased()
            if kindStr.contains("subagent") { continue }
            let name = (obj["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let status = (obj["status"] as? String ?? "").lowercased()
            let updated = (obj["statusUpdatedAt"] as? Double) ?? (obj["updatedAt"] as? Double) ?? 0
            let entry = (obj["entrypoint"] as? String ?? "").lowercased()
            candidates.append(SessionMeta(pid: cPid, sessionId: sid, name: name, status: status, updatedAt: updated, entrypoint: entry))
        }
        guard !candidates.isEmpty else { return (nil, "", nil, nil, nil, nil, 3) }

        let desktopFirst = candidates.sorted { a, b in
            let aMatch = !windowTitle.isEmpty && !a.name.isEmpty && (windowTitle.localizedCaseInsensitiveContains(a.name) || a.name.localizedCaseInsensitiveContains(windowTitle))
            let bMatch = !windowTitle.isEmpty && !b.name.isEmpty && (windowTitle.localizedCaseInsensitiveContains(b.name) || b.name.localizedCaseInsensitiveContains(windowTitle))
            if aMatch != bMatch { return aMatch }
            let aDesktop = a.entrypoint.contains("desktop")
            let bDesktop = b.entrypoint.contains("desktop")
            if aDesktop != bDesktop { return aDesktop }
            return a.updatedAt > b.updatedAt
        }
        guard let chosen = desktopFirst.first else { return (nil, "", nil, nil, nil, nil, 3) }
        // Require a title match when inspecting a specific named desktop window so an unrelated CLI session never hijacks it.
        if !windowTitle.isEmpty && !chosen.name.isEmpty &&
           !chosen.entrypoint.contains("desktop") &&
           !windowTitle.localizedCaseInsensitiveContains(chosen.name) &&
           !chosen.name.localizedCaseInsensitiveContains(windowTitle) {
            return (nil, "", nil, nil, nil, nil, 3)
        }

        let trInfo = inspectClaudeTranscript(sessionId: chosen.sessionId)
        let fallbackStart: Int64? = chosen.updatedAt > 1_000_000_000_000 ? Int64(chosen.updatedAt / 1000.0) : nil
        let startedAt = trInfo.turnStartedAt ?? fallbackStart
        let lastAct = fallbackStart ?? startedAt
        let turnKey = "\(chosen.sessionId):\(startedAt ?? 0)"

        if !chosen.status.isEmpty && chosen.status != "idle" {
            return ("running", chosen.name, startedAt, turnKey, chosen.sessionId, lastAct, trInfo.idleConfirmPolls)
        }
        if trInfo.inFlight {
            return ("running", chosen.name, startedAt, turnKey, chosen.sessionId, lastAct, trInfo.idleConfirmPolls)
        }
        if chosen.status == "idle" {
            return ("idle", chosen.name, startedAt, turnKey, chosen.sessionId, lastAct, trInfo.idleConfirmPolls)
        }
        return (nil, chosen.name, startedAt, turnKey, chosen.sessionId, lastAct, trInfo.idleConfirmPolls)
    }

    private static func inspectClaudeTranscript(sessionId: String) -> ClaudeTurnEvaluation {
        guard !sessionId.isEmpty else {
            return ClaudeTurnEvaluation(inFlight: false, sawExplicitEnd: false, hasPendingTodos: false, turnStartedAt: nil, idleConfirmPolls: 3)
        }
        let projectsDir = URL(fileURLWithPath: realUserHome).appendingPathComponent(".claude/projects")
        guard let subdirs = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) else {
            return ClaudeTurnEvaluation(inFlight: false, sawExplicitEnd: false, hasPendingTodos: false, turnStartedAt: nil, idleConfirmPolls: 3)
        }
        var transcriptURL: URL?
        for dir in subdirs {
            let candidate = dir.appendingPathComponent("\(sessionId).jsonl")
            if FileManager.default.fileExists(atPath: candidate.path) {
                transcriptURL = candidate
                break
            }
        }
        guard let url = transcriptURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return ClaudeTurnEvaluation(inFlight: false, sawExplicitEnd: false, hasPendingTodos: false, turnStartedAt: nil, idleConfirmPolls: 3)
        }

        let lines = readTailLines(of: url, maxBytes: 131_072)
        return analyzeClaudeTranscriptLines(lines, mtime: mtime, isLive: true)
    }

    // MARK: - 2. Codex Local State (~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl)

    /// Returns `true` when a Codex rollout JSONL belongs to a spawned child subagent (e.g. `thread_spawn`,
    /// `guardian`, `memory_consolidation`), so Dynamic Island never creates independent subagent cards or overwrites titles.
    static func isCodexSubagentRollout(_ url: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        let headData = (try? fh.read(upToCount: 8_192)) ?? Data()
        guard !headData.isEmpty else { return false }
        let headText = String(decoding: headData, as: UTF8.self)
        for line in headText.components(separatedBy: "\n").prefix(6) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "session_meta",
                  let payload = obj["payload"] as? [String: Any] else { continue }
            if let srcDict = payload["source"] as? [String: Any] {
                if srcDict["subagent"] != nil || !srcDict.isEmpty { return true }
            }
            if let srcStr = payload["source"] as? String, srcStr.lowercased().contains("subagent") {
                return true
            }
            if let nick = payload["agent_nickname"] as? String, !nick.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let role = payload["agent_role"] as? String, !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let parent = (payload["parent_thread_id"] as? String) ?? (payload["attached_thread_parent_id"] as? String),
               !parent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }
        return false
    }

    private static func codexFileMatchesWindowTitle(_ url: URL, windowTitle: String) -> Bool {
        let needle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return false }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fh.close() }
        // Check session header (first 24 KB) and tail (last 24 KB) for the desktop window title.
        let headData = (try? fh.read(upToCount: 24_576)) ?? Data()
        if String(decoding: headData, as: UTF8.self).localizedCaseInsensitiveContains(needle) {
            return true
        }
        let end = (try? fh.seekToEnd()) ?? 0
        if end > 24_576 {
            try? fh.seek(toOffset: end - 24_576)
            let tailData = (try? fh.readToEnd()) ?? Data()
            if String(decoding: tailData, as: UTF8.self).localizedCaseInsensitiveContains(needle) {
                return true
            }
        }
        return false
    }

    struct CodexTurnEvaluation: Sendable {
        let state: String?           // "running", "idle", "failed", "cancelled", nil
        let sawTerminalEvent: Bool
        let hasPendingPlan: Bool
        let turnStartedAt: Int64?
        let turnID: String
        let idleConfirmPolls: Int
    }

    /// Authoritative current-turn evaluation for Codex rollout JSONL files.
    /// Recognizes `function_call`/`function_call_output`, `commentary` messages, `update_plan` checklists,
    /// and long-running tools/subagents (>180s) without falsely emitting completion before `task_complete`.
    static func analyzeCodexRolloutLines(_ lines: [String], mtime: Date, now: Date = Date()) -> CodexTurnEvaluation {
        let age = now.timeIntervalSince(mtime)
        var turnStartIdx = 0
        var turnStart: Int64?
        var turnID = ""

        for idx in stride(from: lines.count - 1, through: 0, by: -1) {
            guard let data = lines[idx].data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let topType = obj["type"] as? String ?? ""
            let payload = obj["payload"] as? [String: Any] ?? [:]
            let pType = payload["type"] as? String ?? ""
            if turnID.isEmpty, let tid = payload["turn_id"] as? String, !tid.isEmpty {
                turnID = tid
            }
            if topType == "event_msg" && (pType == "task_started" || pType == "turn_started") {
                turnStart = parseISO8601Unix(obj["timestamp"] as? String)
                turnStartIdx = idx
                break
            }
            if turnStart == nil && topType == "event_msg" && pType == "user_message" {
                turnStart = parseISO8601Unix(obj["timestamp"] as? String)
                turnStartIdx = idx
            }
        }

        // Track unpaired tool calls and latest update_plan steps within the current turn.
        var openToolCalls = Set<String>()
        var hasPendingPlan = false
        if !lines.isEmpty {
            for idx in turnStartIdx..<lines.count {
                guard let data = lines[idx].data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                let topType = obj["type"] as? String ?? ""
                let payload = obj["payload"] as? [String: Any] ?? [:]
                let pType = payload["type"] as? String ?? ""
                if topType == "response_item" && (pType == "function_call" || pType == "custom_tool_call") {
                    if let cid = (payload["call_id"] as? String) ?? (payload["id"] as? String), !cid.isEmpty {
                        openToolCalls.insert(cid)
                    }
                    let name = payload["name"] as? String ?? ""
                    if name == "update_plan" {
                        let rawArgs = payload["arguments"] ?? payload["input"]
                        let parsedObj: [String: Any]? = {
                            if let dict = rawArgs as? [String: Any] { return dict }
                            if let str = rawArgs as? String, let d = str.data(using: .utf8) {
                                return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
                            }
                            return nil
                        }()
                        if let plan = parsedObj?["plan"] as? [[String: Any]] {
                            hasPendingPlan = plan.contains { item in
                                let st = (item["status"] as? String ?? "").lowercased()
                                return st == "in_progress" || st == "pending"
                            }
                        }
                    }
                } else if topType == "response_item" && (pType == "function_call_output" || pType == "custom_tool_call_output") {
                    if let cid = (payload["call_id"] as? String) ?? (payload["id"] as? String), !cid.isEmpty {
                        openToolCalls.remove(cid)
                    }
                }
            }
        }

        var resolvedState: String?
        var sawTerminal = false
        for idx in stride(from: lines.count - 1, through: turnStartIdx, by: -1) {
            guard let data = lines[idx].data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let topType = obj["type"] as? String ?? ""
            let payload = obj["payload"] as? [String: Any] ?? [:]
            let pType = payload["type"] as? String ?? ""

            if topType == "event_msg" && pType == "task_complete" {
                sawTerminal = true
                if let err = payload["error"], !(err is NSNull) {
                    let s = String(describing: err).trimmingCharacters(in: .whitespacesAndNewlines)
                    resolvedState = (!s.isEmpty && s != "<null>") ? "failed" : "idle"
                } else {
                    resolvedState = "idle"
                }
                break
            }
            if topType == "event_msg" && pType == "turn_aborted" {
                sawTerminal = true
                resolvedState = "cancelled"
                break
            }
            let isInFlightEvent =
                (topType == "event_msg" && ["task_started", "turn_started", "user_message", "agent_reasoning", "agent_message", "exec_command_begin", "item_completed", "token_count"].contains(pType)) ||
                topType == "token_usage_record" ||
                (topType == "response_item" && ["custom_tool_call", "custom_tool_call_output", "function_call", "function_call_output", "web_search_call", "local_shell_call", "mcp_call", "reasoning"].contains(pType)) ||
                (topType == "response_item" && pType == "message" && (payload["role"] as? String) == "assistant" && (payload["phase"] as? String)?.lowercased() == "commentary")
            if isInFlightEvent {
                // While no task_complete/turn_aborted has been emitted, allow up to 30 min for long builds or subagents.
                resolvedState = (age < 1800) ? "running" : "idle"
                break
            }
            if topType == "response_item" && pType == "message" && (payload["role"] as? String) == "assistant" && (payload["phase"] as? String)?.lowercased() == "final_answer" {
                // A final_answer is immediately followed by `task_complete`; wait briefly if fresh.
                resolvedState = (age < 12.0) ? "running" : "idle"
                break
            }
        }

        if !sawTerminal {
            if (!openToolCalls.isEmpty || hasPendingPlan) && age < 1800 {
                resolvedState = "running"
            } else if age < 10.0 {
                resolvedState = "running"
            }
        }
        return CodexTurnEvaluation(
            state: resolvedState,
            sawTerminalEvent: sawTerminal,
            hasPendingPlan: hasPendingPlan,
            turnStartedAt: turnStart,
            turnID: turnID,
            idleConfirmPolls: sawTerminal ? 3 : 5
        )
    }

    private static func inspectCodexLocalState(windowTitle: String, axState: String?) -> (state: String?, title: String, startedAt: Int64?, quotaRemaining: Double?, turnKey: String?, sessionID: String?, lastActivityAt: Int64?, idleConfirmPolls: Int) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: realUserHome).appendingPathComponent(".codex/sessions")
        guard let years = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return (nil, windowTitle, nil, nil, nil, nil, nil, 3)
        }
        let sortedYears = years.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(2)
        var recentFiles: [(mtime: Date, url: URL)] = []
        for y in sortedYears {
            let months = ((try? fm.contentsOfDirectory(at: y, includingPropertiesForKeys: nil)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
                .prefix(2)
            for m in months {
                let days = ((try? fm.contentsOfDirectory(at: m, includingPropertiesForKeys: nil)) ?? [])
                    .filter { !$0.lastPathComponent.hasPrefix(".") }
                    .sorted { $0.lastPathComponent > $1.lastPathComponent }
                    .prefix(3)
                for d in days {
                    let files = ((try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                        .filter { $0.pathExtension == "jsonl" }
                    for f in files {
                        if let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                            recentFiles.append((mtime, f))
                        }
                    }
                }
            }
        }
        recentFiles.sort { $0.mtime > $1.mtime }
        guard !recentFiles.isEmpty else {
            return (nil, windowTitle, nil, nil, nil, nil, nil, 3)
        }

        // Extract global quota from newest session even if this specific desktop window is old/idle.
        let globalQuota = extractCodexQuota(from: readTailLines(of: recentFiles[0].url, maxBytes: 131_072))

        // Exclude child subagent rollouts (thread_spawn / guardian / memory_consolidation) from window matching
        // and fallback observation so subagents never surface independently on Dynamic Island or hijack parent titles.
        let topLevelFiles = recentFiles.filter { !isCodexSubagentRollout($0.url) }
        guard !topLevelFiles.isEmpty else {
            return (nil, windowTitle, nil, globalQuota, nil, nil, nil, 3)
        }

        // CRITICAL FIX: Never attach an unrelated background Codex CLI rollout to an old finished desktop window!
        // Match the rollout JSONL strictly by window title (when present), or require axState == "running" before falling back.
        let matchedFile: (mtime: Date, url: URL)? = {
            let cleanTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                for cand in topLevelFiles.prefix(12) {
                    if codexFileMatchesWindowTitle(cand.url, windowTitle: cleanTitle) {
                        return cand
                    }
                }
                // Desktop window has an explicit title that does NOT match any recent rollout:
                // trust the desktop window's own AX tree instead of hijacking it with a background CLI file.
                return nil
            }
            if axState == "running", let newest = topLevelFiles.first, Date().timeIntervalSince(newest.mtime) < 120 {
                return newest
            }
            return nil
        }()

        guard let latest = matchedFile, Date().timeIntervalSince(latest.mtime) < 7200 else {
            return (nil, windowTitle, nil, globalQuota, nil, nil, nil, 3)
        }

        let lines = readTailLines(of: latest.url, maxBytes: 262_144)
        let fileQuota = extractCodexQuota(from: lines) ?? globalQuota
        let eval = analyzeCodexRolloutLines(lines, mtime: latest.mtime)
        let normalizedState = eval.state == "cancelled" ? "idle" : eval.state
        let sid = latest.url.lastPathComponent
        let lastAct = Int64(latest.mtime.timeIntervalSince1970)
        let turnKey = "\(sid):\(eval.turnID.isEmpty ? String(eval.turnStartedAt ?? 0) : eval.turnID)"
        return (normalizedState, windowTitle, eval.turnStartedAt, fileQuota, turnKey, sid, lastAct, eval.idleConfirmPolls)
    }

    // MARK: - 3. Antigravity Local SQLite + Brain Inspection

    private struct AntigravitySummaryRow {
        let id: String
        let title: String
        let workspaces: String
        let status: String
        let notFullyIdle: Bool
        let killed: Bool
        let hasActiveChildSubagent: Bool
        let lastModifiedUnix: Int64?
        let lastUserInputUnix: Int64?
        let transcriptMtime: Date?
    }

    struct AntigravityTurnAnalysis: Sendable {
        var hasRunningStep = false
        var lastStepAwaitingModel = false
        var hasFinalTextAnswer = false
        var sawError = false
        var pendingBackgroundTasks = 0
        var pendingExternalWorkers = 0
        var checklistTotal = 0
        var checklistPending = 0
    }

    /// Parses ONLY the current turn (after the latest `USER_INPUT`) of an Antigravity
    /// `transcript.jsonl` tail to detect unfinished todolist (`update_steps`), running steps,
    /// unpaired background tasks, and pending external subagents (`wakeArmed` / `batchId`).
    /// Strictly restricts task/worker launch matching to `GENERIC` / `SYSTEM_MESSAGE` records
    /// so model prose discussing task IDs can never cause false positives.
    static func analyzeAntigravityTurn(lines: [String]) -> AntigravityTurnAnalysis {
        var result = AntigravityTurnAnalysis()
        guard !lines.isEmpty else { return result }

        var parsed: [[String: Any]] = []
        parsed.reserveCapacity(lines.count)
        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            parsed.append(obj)
        }
        guard !parsed.isEmpty else { return result }

        // Restrict analysis strictly to the latest user turn.
        var startIdx = 0
        for idx in stride(from: parsed.count - 1, through: 0, by: -1) {
            let type = (parsed[idx]["type"] as? String ?? "").uppercased()
            let source = (parsed[idx]["source"] as? String ?? "").uppercased()
            if type == "USER_INPUT" || source == "USER_EXPLICIT" {
                startIdx = idx
                break
            }
        }

        var pendingTasks = Set<String>()
        var pendingBatches = Set<String>()
        let startMarker = "running as a background task with task id: "
        let endMarker = "Task id \""

        func extractAllJSONFields(_ text: String, key: String) -> [String] {
            let needle = "\"\(key)\""
            var found: [String] = []
            var searchStart = text.startIndex
            while searchStart < text.endIndex, let kr = text.range(of: needle, range: searchStart..<text.endIndex) {
                let afterKey = text[kr.upperBound...]
                guard let colon = afterKey.firstIndex(of: ":") else { break }
                let afterColon = afterKey[afterKey.index(after: colon)...].drop { $0.isWhitespace }
                if afterColon.first == "\"" {
                    let body = afterColon.dropFirst()
                    if let endQ = body.firstIndex(of: "\"") {
                        let val = String(body[..<endQ])
                        if !val.isEmpty { found.append(val) }
                        searchStart = body.index(after: endQ)
                        continue
                    }
                }
                searchStart = kr.upperBound
            }
            return found
        }

        func parseUpdateStepsArray(_ raw: Any?) -> [[String: Any]]? {
            if let arr = raw as? [[String: Any]] { return arr }
            if let str = raw as? String, let d = str.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
                return arr
            }
            return nil
        }

        for idx in startIdx..<parsed.count {
            let obj = parsed[idx]
            let type = (obj["type"] as? String ?? "").uppercased()
            let status = (obj["status"] as? String ?? "").uppercased()
            let content = obj["content"] as? String ?? ""

            // `transcript.jsonl` is append-only: a historical background-task `GENERIC` row keeps
            // `status == "RUNNING"` forever even after a later `SYSTEM_MESSAGE` finishes it!
            // Therefore only the LATEST step's non-terminal status sets `hasRunningStep`;
            // historical background commands & external workers are tracked strictly via open/close pairing below.
            if idx == parsed.count - 1,
               !status.isEmpty,
               !["DONE", "COMPLETED", "FAILED", "CANCELLED", "ERROR"].contains(status) {
                result.hasRunningStep = true
            }
            if type == "ERROR_MESSAGE" {
                result.sawError = true
            }

            if type == "PLANNER_RESPONSE", let toolCalls = obj["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    let name = (tc["name"] as? String) ?? (tc["tool"] as? String) ?? ""
                    if name == "update_steps" {
                        let argsDict = (tc["args"] as? [String: Any]) ?? (tc["arguments"] as? [String: Any])
                        if let steps = parseUpdateStepsArray(argsDict?["steps"]) {
                            result.checklistTotal = steps.count
                            result.checklistPending = steps.filter { step in
                                let st = (step["status"] as? String ?? "").lowercased()
                                return st == "in_progress" || st == "pending"
                            }.count
                        }
                    }
                }
            }

            // Only trust tool outputs (`GENERIC`) and host notifications (`SYSTEM_MESSAGE`) for background task pairing.
            if type == "GENERIC" {
                var startSearch = content.startIndex..<content.endIndex
                while let r = content.range(of: startMarker, range: startSearch) {
                    let rest = content[r.upperBound...]
                    let token = rest.prefix { $0 != "\\" && $0 != "\"" && !$0.isWhitespace && !$0.isNewline }
                    if !token.isEmpty { pendingTasks.insert(String(token)) }
                    startSearch = r.upperBound..<content.endIndex
                }
                if content.contains("\"wakeArmed\": true") || content.contains("\"wakeArmed\":true") {
                    let bids = extractAllJSONFields(content, key: "batchId")
                    if !bids.isEmpty {
                        for bid in bids { pendingBatches.insert(bid) }
                    } else {
                        for sid in extractAllJSONFields(content, key: "sessionId") {
                            pendingBatches.insert(sid)
                        }
                    }
                }
                if (content.contains("\"pendingCount\": 0") || content.contains("\"pendingCount\":0") ||
                    content.contains("\"status\": \"completed\"") || content.contains("\"status\":\"completed\"") ||
                    content.contains("\"status\": \"failed\"") || content.contains("\"status\":\"failed\"")) {
                    for bid in extractAllJSONFields(content, key: "batchId") {
                        pendingBatches.remove(bid)
                    }
                    for sid in extractAllJSONFields(content, key: "sessionId") {
                        pendingBatches.remove(sid)
                    }
                }
                if content.contains("killed") || content.contains("terminated") {
                    var searchRange = content.startIndex..<content.endIndex
                    while let r = content.range(of: endMarker, range: searchRange) {
                        let after = content[r.upperBound...]
                        if let endQuote = after.firstIndex(of: "\"") {
                            pendingTasks.remove(String(after[..<endQuote]))
                            searchRange = endQuote..<content.endIndex
                        } else {
                            break
                        }
                    }
                }
            } else if type == "SYSTEM_MESSAGE" {
                if content.contains("finished with result:") || content.contains("was killed") || content.contains("terminated") || content.contains("cancelled") {
                    var searchRange = content.startIndex..<content.endIndex
                    while let r = content.range(of: endMarker, range: searchRange) {
                        let after = content[r.upperBound...]
                        if let endQuote = after.firstIndex(of: "\"") {
                            pendingTasks.remove(String(after[..<endQuote]))
                            searchRange = endQuote..<content.endIndex
                        } else {
                            break
                        }
                    }
                }
                if content.contains("external_worker_ready") {
                    for bid in extractAllJSONFields(content, key: "batchId") {
                        pendingBatches.remove(bid)
                    }
                    for sid in extractAllJSONFields(content, key: "sessionId") {
                        pendingBatches.remove(sid)
                    }
                }
            }
        }

        result.pendingBackgroundTasks = pendingTasks.count
        result.pendingExternalWorkers = pendingBatches.count

        if let last = parsed.last {
            let lastType = (last["type"] as? String ?? "").uppercased()
            let lastStatus = (last["status"] as? String ?? "").uppercased()
            let lastTools = (last["tool_calls"] as? [[String: Any]]) ?? []
            let lastContent = (last["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if lastType == "USER_INPUT" || lastType == "TOOL_CALL" || lastType == "SYSTEM_MESSAGE" || lastType == "GENERIC" {
                result.lastStepAwaitingModel = true
            } else if lastType == "PLANNER_RESPONSE" {
                if !lastTools.isEmpty || (!lastStatus.isEmpty && lastStatus != "DONE" && lastStatus != "COMPLETED") {
                    result.lastStepAwaitingModel = true
                } else if !lastContent.isEmpty {
                    result.hasFinalTextAnswer = true
                }
            }
        }

        return result
    }

    static func queryActiveAntigravityParentIDs(db: OpaquePointer, now: Date = Date()) -> Set<String> {
        let sql = """
        SELECT parent_conversation_id, status, not_fully_idle, killed, last_modified_time
        FROM conversation_summaries
        WHERE COALESCE(parent_conversation_id, '') != ''
          AND killed = 0
          AND (UPPER(status) LIKE '%RUNNING%' OR not_fully_idle != 0);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var activeParents = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let parentPtr = sqlite3_column_text(stmt, 0) else { continue }
            let parentID = String(cString: parentPtr)
            guard !parentID.isEmpty else { continue }
            let modStr = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            if let modUnix = parseFlexibleUnix(modStr) {
                if now.timeIntervalSince1970 - Double(modUnix) < 2700 {
                    activeParents.insert(parentID)
                }
            } else {
                activeParents.insert(parentID)
            }
        }
        return activeParents
    }

    /// Unified authoritative state resolver for Antigravity (shared by
    /// `AgentWatchInspector` and `AgentHubReader`). Never short-circuits `IDLE` past `not_fully_idle`,
    /// active child subagents, running background tasks, external workers, or unfinished `update_steps`.
    static func resolveAntigravityAuthoritativeState(
        rawStatus: String,
        notFullyIdle: Bool,
        killed: Bool,
        hasActiveChildSubagent: Bool,
        lines: [String],
        tasksDirURL: URL?,
        transcriptMtime: Date?,
        lastModifiedUnix: Int64?,
        now: Date = Date()
    ) -> (state: String, idleConfirmPolls: Int, sawError: Bool) {
        if killed { return ("idle", 3, false) }
        let upper = rawStatus.uppercased()
        if upper.contains("WAITING_FOR_USER") || upper.contains("APPROVAL") {
            return ("approval", 3, false)
        }
        if hasActiveChildSubagent {
            return ("running", 3, false)
        }

        // Check active background task log writes inside `.system_generated/tasks/*.log`.
        if let tasksDirURL,
           let logs = try? FileManager.default.contentsOfDirectory(at: tasksDirURL, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for tf in logs where tf.pathExtension == "log" {
                if let td = (try? tf.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   now.timeIntervalSince(td) < 6.0 {
                    return ("running", 3, false)
                }
            }
        }

        let fileAge: TimeInterval = {
            if let mtime = transcriptMtime { return now.timeIntervalSince(mtime) }
            if let mod = lastModifiedUnix { return now.timeIntervalSince1970 - Double(mod) }
            return 99_999
        }()

        let analysis = analyzeAntigravityTurn(lines: lines)

        if upper.contains("RUNNING") {
            if fileAge < 2700 || (notFullyIdle && fileAge < 5400) {
                return ("running", 3, false)
            }
            return (analysis.sawError ? "failed" : "idle", 3, analysis.sawError)
        }

        // Even when SQLite status temporarily flips to `IDLE` (e.g. reactive wakeup wait on background task,
        // subagent, external worker, or mid-todolist pause), honor `not_fully_idle` and transcript in-flight signals!
        if notFullyIdle && fileAge < 1800 {
            return ("running", 3, false)
        }
        if (analysis.hasRunningStep || analysis.pendingBackgroundTasks > 0 || analysis.pendingExternalWorkers > 0) && fileAge < 2400 {
            return ("running", 3, false)
        }
        let explicitQuietIdle = upper.contains("IDLE") && !notFullyIdle
        if analysis.lastStepAwaitingModel && fileAge < (explicitQuietIdle ? 45.0 : 900.0) {
            return ("running", 3, false)
        }
        if fileAge < 2.5 {
            return ("running", 3, false)
        }

        // Todolist (`update_steps`) guard: if the current turn still has `in_progress` or `pending` steps,
        // refuse to emit completion immediately on a mid-step pause; allow a graceful quiet fallback
        // (45s when the model emitted an intermediate text update without active background tasks,
        // 60s on explicit quiet IDLE without text answer so manual Stop never gets stuck forever).
        if analysis.checklistPending > 0 {
            if !analysis.hasFinalTextAnswer && fileAge < (explicitQuietIdle ? 60.0 : 900.0) {
                return ("running", 5, false)
            }
            if fileAge < 45.0 {
                return ("running", 5, false)
            }
            return (analysis.sawError ? "failed" : "idle", 5, analysis.sawError)
        }

        return (analysis.sawError ? "failed" : "idle", 3, analysis.sawError)
    }

    private static func parseFlexibleUnix(_ raw: String?) -> Int64? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let num = Double(raw), num > 1_000_000_000 {
            return num > 1_000_000_000_000 ? Int64(num / 1000.0) : Int64(num)
        }
        return parseISO8601Unix(raw)
    }

    /// Returns `nil` when `conversation_summaries.db` exists on disk but fails transiently (e.g. WAL `SQLITE_BUSY`),
    /// distinguishing a busy lock from a genuinely empty database so callers never degrade to AX `idle`.
    private static func queryAntigravitySummaryRows(limit: Int = 16) -> [AntigravitySummaryRow]? {
        let rootPath = "\(realUserHome)/.gemini/antigravity"
        let dbPath = "\(rootPath)/conversation_summaries.db"
        let fm = FileManager.default
        guard fm.fileExists(atPath: dbPath) else { return [] }

        let sql = """
        SELECT conversation_id, title, workspace_uris, status, not_fully_idle, killed, last_modified_time, last_user_input_time
        FROM conversation_summaries
        WHERE COALESCE(parent_conversation_id, '') = ''
          AND COALESCE(nesting_depth, 0) = 0
          AND COALESCE(agent_name, '') = ''
          AND UPPER(COALESCE(source, '')) NOT LIKE '%SUBAGENT%'
        ORDER BY last_modified_time DESC
        LIMIT ?;
        """

        for attempt in 0..<3 {
            var db: OpaquePointer?
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
            let openRC = sqlite3_open_v2(dbPath, &db, flags, nil)
            guard openRC == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                if attempt < 2 { usleep(UInt32((attempt + 1) * 50_000)); continue }
                return nil
            }
            sqlite3_busy_timeout(db, 1200)

            let activeParents = queryActiveAntigravityParentIDs(db: db)

            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard prepRC == SQLITE_OK, let stmt else {
                sqlite3_close(db)
                if (prepRC == SQLITE_BUSY || prepRC == SQLITE_LOCKED) && attempt < 2 {
                    usleep(UInt32((attempt + 1) * 60_000))
                    continue
                }
                return nil
            }

            sqlite3_bind_int(stmt, 1, Int32(limit))

            func colText(_ idx: Int32) -> String {
                guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
                return String(cString: ptr)
            }

            var rows: [AntigravitySummaryRow] = []
            var stepRC: Int32 = SQLITE_OK
            while true {
                stepRC = sqlite3_step(stmt)
                if stepRC == SQLITE_ROW {
                    let cid = colText(0)
                    guard !cid.isEmpty else { continue }
                    let trPath = "\(rootPath)/brain/\(cid)/.system_generated/logs/transcript.jsonl"
                    let mtime = (try? fm.attributesOfItem(atPath: trPath))?[.modificationDate] as? Date
                    rows.append(AntigravitySummaryRow(
                        id: cid,
                        title: colText(1).trimmingCharacters(in: .whitespacesAndNewlines),
                        workspaces: colText(2),
                        status: colText(3).uppercased(),
                        notFullyIdle: sqlite3_column_int(stmt, 4) != 0,
                        killed: sqlite3_column_int(stmt, 5) != 0,
                        hasActiveChildSubagent: activeParents.contains(cid),
                        lastModifiedUnix: parseFlexibleUnix(colText(6)),
                        lastUserInputUnix: parseFlexibleUnix(colText(7)),
                        transcriptMtime: mtime
                    ))
                } else {
                    break
                }
            }
            sqlite3_finalize(stmt)
            sqlite3_close(db)

            if stepRC == SQLITE_DONE {
                return rows
            }
            if (stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED) && attempt < 2 {
                usleep(UInt32((attempt + 1) * 70_000))
                continue
            }
            return nil
        }
        return nil
    }

    private static func resolveAntigravityRowState(_ row: AntigravitySummaryRow, rootPath: String, now: Date) -> (state: String, idleConfirmPolls: Int, tailLines: [String]) {
        let brainDir = URL(fileURLWithPath: "\(rootPath)/brain/\(row.id)", isDirectory: true)
        let trURL = brainDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        let tasksDir = brainDir.appendingPathComponent(".system_generated/tasks", isDirectory: true)
        let tailLines = readTailLines(of: trURL, maxBytes: 524_288)
        let resolved = resolveAntigravityAuthoritativeState(
            rawStatus: row.status,
            notFullyIdle: row.notFullyIdle,
            killed: row.killed,
            hasActiveChildSubagent: row.hasActiveChildSubagent,
            lines: tailLines,
            tasksDirURL: tasksDir,
            transcriptMtime: row.transcriptMtime,
            lastModifiedUnix: row.lastModifiedUnix,
            now: now
        )
        return (resolved.state, resolved.idleConfirmPolls, tailLines)
    }

    private static func inspectAntigravityLocalState(windowTitle: String) -> (state: String?, title: String, startedAt: Int64?, turnKey: String?, sessionID: String?, lastActivityAt: Int64?, dbExists: Bool, idleConfirmPolls: Int) {
        let now = Date()
        let rootPath = "\(realUserHome)/.gemini/antigravity"
        let dbExists = FileManager.default.fileExists(atPath: "\(rootPath)/conversation_summaries.db")
        guard let rows = queryAntigravitySummaryRows(limit: 16) else {
            return ("__db_busy__", windowTitle, nil, nil, nil, nil, dbExists, 3)
        }
        guard !rows.isEmpty else {
            return (dbExists ? "__db_busy__" : nil, windowTitle, nil, nil, nil, nil, dbExists, 3)
        }

        let parts = windowTitle.components(separatedBy: " - ")
        let workspaceHint = (parts.count >= 2 ? parts.last ?? "" : windowTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        let titleHint = (parts.count >= 2 ? parts.dropLast().joined(separator: " - ") : windowTitle).trimmingCharacters(in: .whitespacesAndNewlines)

        func matches(_ row: AntigravitySummaryRow) -> Int {
            var score = 0
            if !titleHint.isEmpty && !row.title.isEmpty {
                if row.title.localizedCaseInsensitiveContains(titleHint) || titleHint.localizedCaseInsensitiveContains(row.title) {
                    score += 100
                }
            }
            if !workspaceHint.isEmpty && !row.workspaces.isEmpty {
                let decodedWS = row.workspaces.removingPercentEncoding ?? row.workspaces
                if decodedWS.localizedCaseInsensitiveContains(workspaceHint) {
                    score += 40
                }
            }
            return score
        }

        // Pre-resolve row states once so sorting and final selection use the exact same authoritative analysis.
        var resolvedByID: [String: (state: String, idleConfirmPolls: Int, tailLines: [String])] = [:]
        for row in rows {
            resolvedByID[row.id] = resolveAntigravityRowState(row, rootPath: rootPath, now: now)
        }

        // Prefer exact title/workspace match; among equal matches, prefer an actively running/waiting row, then newest.
        let ranked = rows.sorted { a, b in
            let sa = matches(a), sb = matches(b)
            if sa != sb { return sa > sb }
            let stA = resolvedByID[a.id]?.state ?? "idle"
            let stB = resolvedByID[b.id]?.state ?? "idle"
            let actA = (stA == "approval" || stA == "running")
            let actB = (stB == "approval" || stB == "running")
            if actA != actB { return actA }
            return (a.lastModifiedUnix ?? 0) > (b.lastModifiedUnix ?? 0)
        }

        guard let chosen = ranked.first, let chosenInfo = resolvedByID[chosen.id] else {
            return ("idle", titleHint, nil, nil, nil, nil, dbExists, 3)
        }
        let displayTitle = chosen.title.isEmpty ? titleHint : chosen.title
        let tailStart = extractAntigravityTurnStart(lines: chosenInfo.tailLines)
        let startedAt = chosen.lastUserInputUnix ?? tailStart ?? chosen.lastModifiedUnix
        let mtimeUnix = chosen.transcriptMtime.map { Int64($0.timeIntervalSince1970) }
        let lastActivityAt = max(chosen.lastModifiedUnix ?? 0, mtimeUnix ?? 0)
        let turnKey = "\(chosen.id):\(startedAt ?? 0)"
        return (chosenInfo.state, displayTitle, startedAt, turnKey, chosen.id, lastActivityAt > 0 ? lastActivityAt : nil, dbExists, chosenInfo.idleConfirmPolls)
    }

    private static func extractAntigravityTurnStart(lines: [String]) -> Int64? {
        for line in lines.reversed() {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let type = (obj["type"] as? String ?? "").uppercased()
            let source = (obj["source"] as? String ?? "").uppercased()
            if type == "USER_INPUT" || source == "USER_EXPLICIT" || source == "USER" {
                if let ts = parseISO8601Unix(obj["created_at"] as? String) {
                    return ts
                }
            }
        }
        return nil
    }

    private static func readTailLines(of url: URL, maxBytes: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        let offset = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        let raw = String(decoding: data, as: UTF8.self)
        var lines = raw.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if offset > 0, !lines.isEmpty {
            lines.removeFirst()
        }
        return lines
    }

    // MARK: - Remote Quick Approval / Deny via Accessibility

    static func performApprovalDecision(pid: pid_t, wid: CGWindowID, approve: Bool, axWindowNumber: ((AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)?) -> Bool {
        func attr(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(el, key as CFString, &v) == .success ? v : nil
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.20)
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        guard let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement] else { return false }
        let root = windows.first {
            var n: CGWindowID = 0
            return axWindowNumber?($0, &n) == .success && n == wid
        } ?? windows.first
        guard let root else { return false }

        let approvePreferred: [String] = [
            "allow once", "approve once", "allow this time", "allow for this chat",
            "允许一次", "仅允许一次", "仅本次允许", "允许本次操作", "批准执行",
            "approve", "allow", "accept", "run", "允许", "批准", "运行"
        ]
        let denyPreferred: [String] = [
            "deny", "reject", "skip command", "decline",
            "拒绝", "跳过命令", "不允许", "取消", "cancel"
        ]
        let targets = approve ? approvePreferred : denyPreferred

        var queue: [AXUIElement] = [root]
        var idx = 0
        var matchedButtons: [(rank: Int, element: AXUIElement)] = []

        while idx < queue.count && idx < 2800 {
            let el = queue[idx]
            idx += 1
            let role = attr(el, kAXRoleAttribute) as? String ?? ""
            if role == "AXButton" {
                let t1 = (attr(el, kAXTitleAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let t2 = (attr(el, kAXDescriptionAttribute) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                for (rank, candidate) in targets.enumerated() {
                    if t1 == candidate || t2 == candidate {
                        matchedButtons.append((rank, el))
                        break
                    }
                }
            } else if role != "AXTextArea" && role != "AXStaticText" && queue.count < 2800 {
                let children = (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                queue.append(contentsOf: children.prefix(2800 - queue.count))
            }
        }

        matchedButtons.sort { $0.rank < $1.rank }
        guard let best = matchedButtons.first?.element else { return false }
        if AXUIElementPerformAction(best, kAXPressAction as CFString) == .success {
            return true
        }
        // Fallback: synthesize click on the button's screen center if AXPress is ignored by Electron.
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(best, kAXPositionAttribute as CFString, &posVal) == .success,
           AXUIElementCopyAttributeValue(best, kAXSizeAttribute as CFString, &sizeVal) == .success,
           let pRef = posVal, CFGetTypeID(pRef) == AXValueGetTypeID(),
           let sRef = sizeVal, CFGetTypeID(sRef) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            var sz = CGSize.zero
            if AXValueGetValue(pRef as! AXValue, .cgPoint, &pt),
               AXValueGetValue(sRef as! AXValue, .cgSize, &sz),
               sz.width > 2, sz.height > 2 {
                let center = CGPoint(x: pt.x + sz.width / 2, y: pt.y + sz.height / 2)
                let src = CGEventSource(stateID: .hidSystemState)
                CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
                CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left)?.post(tap: .cghidEventTap)
                return true
            }
        }
        return false
    }
}
