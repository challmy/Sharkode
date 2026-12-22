import AppKit
import Darwin
import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

@_silgen_name("flock")
private func sharkodeBsdFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Official-source, strictly read-only session & message feed engine for Sharkode's no-video Agent Hub.
/// Reads native local storage directly (zero isolated copies, zero writer locks):
/// - Antigravity:                 ~/.gemini/antigravity/
/// - Codex (Desktop & CLI):       ~/.codex/ (session_index.jsonl + state_5.sqlite + sessions/**/rollout-*.jsonl)
/// - Claude (Desktop Code & CLI): ~/.claude/ (projects/*/*.jsonl + sessions/*.json)
enum AgentHubReader {
    private static let maxFeedTailBytes: UInt64 = 512 * 1024
    private static let maxOutputChars = 4000
    private static let maxListTailBytes = 512 * 1024
    private static let codexLookbackDays = 31

    struct OpenDesktopWindow: Sendable, Equatable {
        let id: String
        let appKey: String
        let title: String
        let pid: pid_t
        var windowNumber: UInt32 = 0
        var documentPath: String? = nil
        var workspaceHint: String? = nil
        var activeTabHints: [String] = []
        var isOnScreen: Bool = true
        var isMinimized: Bool = false
        var isMain: Bool = false
        var isFrontmost: Bool = false
        var zOrder: Int = Int.max
        var width: Int = 0
        var height: Int = 0
    }

    struct SessionMetaLookup: Sendable {
        let title: String
        let workspace: String?
        let workspacePath: String?
    }

    struct CodexLockHolder: Sendable, Equatable {
        let threadID: String
        let pid: pid_t
        let kind: AgentOccupancyKind
        let hostApp: String
        let lockedByFlock: Bool
    }

    struct LiveClaudeSession: Sendable, Equatable {
        let pid: pid_t
        let cwd: String?
        let startedAt: Int64?
        let entrypoint: String
        let kind: String
        let status: String
        let name: String?
        let jobID: String?
        let occupancyKind: AgentOccupancyKind
        let hostApp: String
    }

    private static var realHome: String {
        let user = NSUserName()
        if !user.isEmpty, FileManager.default.fileExists(atPath: "/Users/\(user)") {
            return "/Users/\(user)"
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// Expands `~` / `~/...` against the real macOS user home directory rather than any sandboxed `$HOME`.
    static func expandUserPath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed == "~" {
            return realHome
        }
        if trimmed.hasPrefix("~/") {
            return realHome + "/" + String(trimmed.dropFirst(2))
        }
        return trimmed
    }

    private static var antigravityRoot: URL {
        URL(fileURLWithPath: "\(realHome)/.gemini/antigravity", isDirectory: true)
    }

    private static var codexRoot: URL {
        URL(fileURLWithPath: "\(realHome)/.codex", isDirectory: true)
    }

    private static var claudeRoot: URL {
        URL(fileURLWithPath: "\(realHome)/.claude", isDirectory: true)
    }

    // MARK: - Public API

    /// Lists unified sessions across all 3 official native clients (or a single filtered `provider`),
    /// sorted by active priority + most recently updated first.
    static func listSessions(
        provider filter: String? = nil,
        limit: Int = 40,
        openWindows: [OpenDesktopWindow] = []
    ) async -> [AgentSessionSummary] {
        let clampedLimit = max(1, min(100, limit))
        let normalizedFilter = filter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wants: (String) -> Bool = { p in
            guard let f = normalizedFilter, !f.isEmpty, f != "all" else { return true }
            return f == p
        }

        return await Task.detached(priority: .userInitiated) {
            var all: [AgentSessionSummary] = []
            let perProviderCap = max(15, min(40, clampedLimit))
            if wants("antigravity") {
                all.append(contentsOf: listAntigravitySessions(limit: perProviderCap, openWindows: openWindows))
            }
            if wants("codex") {
                all.append(contentsOf: listCodexSessions(limit: perProviderCap, openWindows: openWindows))
            }
            if wants("claude") {
                all.append(contentsOf: listClaudeSessions(limit: perProviderCap, openWindows: openWindows))
            }

            all.sort { lhs, rhs in
                let lActive = (lhs.status == .running || lhs.status == .approval || lhs.status == .waitingForUser)
                let rActive = (rhs.status == .running || rhs.status == .approval || rhs.status == .waitingForUser)
                if lActive != rActive { return lActive }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
            MacAgentAttentionTracker.shared.pollMacReadState()
            let limited = all.count > clampedLimit ? Array(all.prefix(clampedLimit)) : all
            return limited.map { item in
                var enriched = item
                enriched.macFocused = MacAgentAttentionTracker.shared.isFocusedOn(appKey: item.provider)
                enriched.readOnMac = MacAgentAttentionTracker.shared.isReadOnMac(turnKey: item.turnKey)
                return enriched
            }
        }.value
    }

    /// Reads either the recent full feed (`fromOffset == 0`) or incremental tail updates (`fromOffset > 0`)
    /// for a specific native session.
    static func readFeed(
        provider: String,
        sessionID: String,
        fromOffset: UInt64 = 0,
        openWindows: [OpenDesktopWindow] = []
    ) async throws -> AgentFeedSnapshot {
        let p = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sid = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, !sid.contains("/"), !sid.contains("..") else {
            throw LinkError("无效的会话 ID。")
        }
        return try await Task.detached(priority: .userInitiated) {
            switch p {
            case "antigravity":
                return try readAntigravityFeed(sessionID: sid, fromOffset: fromOffset, openWindows: openWindows)
            case "codex":
                return try readCodexFeed(sessionID: sid, fromOffset: fromOffset, openWindows: openWindows)
            case "claude":
                return try readClaudeFeed(sessionID: sid, fromOffset: fromOffset, openWindows: openWindows)
            default:
                throw LinkError("暂不支持的 Agent 平台：\(provider)")
            }
        }.value
    }

    // MARK: - 1. Antigravity

    private static func listAntigravitySessions(
        limit: Int,
        openWindows: [OpenDesktopWindow]
    ) -> [AgentSessionSummary] {
        let root = antigravityRoot
        let provider = "antigravity"
        let providerName = "Antigravity"
        let fm = FileManager.default
        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        let matchingWindows = openWindows.filter { $0.appKey == provider }
        let appRunning = !matchingWindows.isEmpty
        let daemonAlive = isAntigravityDaemonAlive()

        var results: [AgentSessionSummary] = []
        if fm.fileExists(atPath: dbURL.path) {
            results = queryAntigravitySummariesSQLite(
                dbURL: dbURL,
                brainRoot: root.appendingPathComponent("brain"),
                provider: provider,
                providerName: providerName,
                limit: limit,
                appRunning: appRunning,
                daemonAlive: daemonAlive,
                matchingWindows: matchingWindows
            )
        }
        if results.isEmpty {
            results = scanAntigravityBrainFallback(
                brainRoot: root.appendingPathComponent("brain"),
                provider: provider,
                providerName: providerName,
                limit: limit,
                appRunning: appRunning,
                daemonAlive: daemonAlive,
                matchingWindows: matchingWindows
            )
        }
        return results
    }

    private static func queryAntigravitySummariesSQLite(
        dbURL: URL,
        brainRoot: URL,
        provider: String,
        providerName: String,
        limit: Int,
        appRunning: Bool,
        daemonAlive: Bool,
        matchingWindows: [OpenDesktopWindow]
    ) -> [AgentSessionSummary] {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        var opened = false
        for attempt in 0..<3 {
            if sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, db != nil {
                opened = true
                break
            }
            if let db { sqlite3_close(db) }
            db = nil
            if attempt < 2 { usleep(UInt32((attempt + 1) * 50_000)) }
        }
        guard opened, let db else { return [] }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1200)

        let activeParents = AgentWatchInspector.queryActiveAntigravityParentIDs(db: db)

        let sql = """
        SELECT conversation_id, title, preview, last_modified_time, workspace_uris, status, not_fully_idle, killed, last_user_input_time
        FROM conversation_summaries
        WHERE COALESCE(parent_conversation_id, '') = ''
          AND COALESCE(nesting_depth, 0) = 0
          AND COALESCE(agent_name, '') = ''
          AND UPPER(COALESCE(source, '')) NOT LIKE '%SUBAGENT%'
        ORDER BY last_modified_time DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        let fm = FileManager.default
        var out: [AgentSessionSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let cid = sqliteText(stmt, 0)
            guard !cid.isEmpty else { continue }
            let transcriptURL = brainRoot.appendingPathComponent("\(cid)/.system_generated/logs/transcript.jsonl")
            guard fm.fileExists(atPath: transcriptURL.path) else { continue }

            let rawTitle = sqliteText(stmt, 1)
            let rawPreview = sqliteText(stmt, 2)
            let rawModified = sqliteText(stmt, 3)
            let rawWorkspaces = sqliteText(stmt, 4)
            let rawStatus = sqliteText(stmt, 5).uppercased()
            let notFullyIdle = sqlite3_column_int(stmt, 6) != 0
            let killed = sqlite3_column_int(stmt, 7) != 0
            let rawLastInput = sqliteText(stmt, 8)

            let fileMtime = (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let updatedAt = max(
                parseFlexibleTimestamp(rawModified) ?? 0,
                Int64((fileMtime?.timeIntervalSince1970 ?? 0).rounded())
            )
            let workspacePath = extractPrimaryWorkspacePath(fromURIs: rawWorkspaces)
            let workspace = extractPrimaryWorkspaceName(fromURIs: rawWorkspaces)
            let brainDir = brainRoot.appendingPathComponent(cid)
            let tailLines = readTailLines(of: transcriptURL, maxBytes: maxListTailBytes)
            let tail = readTailInfoAntigravity(lines: tailLines)
            let rawModifiedUnix = parseFlexibleTimestamp(rawModified)

            let status: AgentRunStatus
            if killed {
                status = .cancelled
            } else {
                let resolved = AgentWatchInspector.resolveAntigravityAuthoritativeState(
                    rawStatus: rawStatus,
                    notFullyIdle: notFullyIdle,
                    killed: false,
                    hasActiveChildSubagent: activeParents.contains(cid),
                    lines: tailLines,
                    tasksDirURL: brainDir.appendingPathComponent(".system_generated/tasks"),
                    transcriptMtime: fileMtime,
                    lastModifiedUnix: rawModifiedUnix
                )
                switch resolved.state {
                case "approval": status = .approval
                case "running": status = .running
                case "failed": status = .failed
                default: status = .idle
                }
            }

            let title = cleanSummaryText(rawTitle.isEmpty ? (tail.fallbackTitle.isEmpty ? "未命名会话" : tail.fallbackTitle) : rawTitle, maxChars: 64)
            let preview = cleanSummaryText(rawPreview.isEmpty ? tail.preview : rawPreview, maxChars: 120)
            let bound = matchWindow(
                provider: provider,
                sessionID: cid,
                title: title,
                workspace: workspace,
                workspacePath: workspacePath,
                candidates: matchingWindows,
                allowUniqueAppFallback: false
            )
            let providerQuota = AgentWatchInspector.quotaRemaining(forProvider: provider)
            let occupancy = buildAntigravityOccupancy(
                providerName: providerName,
                workspacePath: workspacePath,
                bound: bound,
                daemonAlive: daemonAlive
            )

            out.append(AgentSessionSummary(
                id: "\(provider):\(cid)",
                provider: provider,
                providerName: providerName,
                sessionID: cid,
                title: title,
                preview: preview,
                workspace: workspace,
                workspacePath: workspacePath,
                model: tail.model,
                status: status,
                updatedAt: updatedAt,
                startedAt: parseFlexibleTimestamp(rawLastInput) ?? tail.turnStartedAt,
                turnKey: "\(cid):\(parseFlexibleTimestamp(rawLastInput) ?? tail.turnStartedAt ?? updatedAt)",
                contextUsedTokens: tail.contextUsed,
                contextWindowTokens: tail.contextUsed != nil ? 1_048_576 : nil,
                quotaRemaining: providerQuota,
                isLiveDesktopHosted: bound != nil || (appRunning && status == .running),
                boundWindowID: bound?.id,
                occupancy: occupancy
            ))
        }
        return out
    }

    private static func scanAntigravityBrainFallback(
        brainRoot: URL,
        provider: String,
        providerName: String,
        limit: Int,
        appRunning: Bool,
        daemonAlive: Bool,
        matchingWindows: [OpenDesktopWindow]
    ) -> [AgentSessionSummary] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: brainRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        let knownSubagents = queryAntigravitySubagentIDsSQLite(
            dbURL: brainRoot.deletingLastPathComponent().appendingPathComponent("conversation_summaries.db")
        )
        var candidates: [(id: String, dir: URL, transcript: URL, mtime: Date)] = []
        for dir in dirs {
            let cid = dir.lastPathComponent
            guard cid.count >= 32, !cid.hasPrefix("."), !knownSubagents.contains(cid) else { continue }
            let tr = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let mtime = (try? tr.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            candidates.append((cid, dir, tr, mtime))
        }
        candidates.sort { $0.mtime > $1.mtime }
        var out: [AgentSessionSummary] = []
        for c in candidates {
            let headLines = readHeadLines(of: c.transcript, maxBytes: 12 * 1024)
            if isAntigravityFallbackSubagentTranscript(headLines: headLines) { continue }
            let tailLines = readTailLines(of: c.transcript, maxBytes: maxListTailBytes)
            let tail = readTailInfoAntigravity(lines: tailLines)
            let title = cleanSummaryText(tail.fallbackTitle.isEmpty ? "会话 \(c.id.prefix(8))" : tail.fallbackTitle, maxChars: 64)
            let resolved = AgentWatchInspector.resolveAntigravityAuthoritativeState(
                rawStatus: "",
                notFullyIdle: false,
                killed: false,
                hasActiveChildSubagent: false,
                lines: tailLines,
                tasksDirURL: c.dir.appendingPathComponent(".system_generated/tasks"),
                transcriptMtime: c.mtime,
                lastModifiedUnix: Int64(c.mtime.timeIntervalSince1970)
            )
            let status: AgentRunStatus = {
                switch resolved.state {
                case "approval": return .approval
                case "running": return .running
                case "failed": return .failed
                default: return .idle
                }
            }()
            let bound = matchWindow(
                provider: provider,
                sessionID: c.id,
                title: title,
                workspace: nil,
                workspacePath: nil,
                candidates: matchingWindows,
                allowUniqueAppFallback: false
            )
            let occupancy = buildAntigravityOccupancy(
                providerName: providerName,
                workspacePath: nil,
                bound: bound,
                daemonAlive: daemonAlive
            )
            out.append(AgentSessionSummary(
                id: "\(provider):\(c.id)",
                provider: provider,
                providerName: providerName,
                sessionID: c.id,
                title: title,
                preview: cleanSummaryText(tail.preview, maxChars: 120),
                workspace: nil,
                workspacePath: nil,
                model: tail.model,
                status: status,
                updatedAt: Int64(c.mtime.timeIntervalSince1970),
                startedAt: tail.turnStartedAt,
                turnKey: "\(c.id):\(tail.turnStartedAt ?? Int64(c.mtime.timeIntervalSince1970))",
                contextUsedTokens: tail.contextUsed,
                contextWindowTokens: tail.contextUsed != nil ? 1_048_576 : nil,
                quotaRemaining: AgentWatchInspector.quotaRemaining(forProvider: provider),
                isLiveDesktopHosted: bound != nil || (appRunning && status == .running),
                boundWindowID: bound?.id,
                occupancy: occupancy
            ))
            if out.count >= limit { break }
        }
        return out
    }

    private static func queryAntigravitySubagentIDsSQLite(dbURL: URL) -> Set<String> {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)
        let sql = """
        SELECT conversation_id
        FROM conversation_summaries
        WHERE COALESCE(parent_conversation_id, '') <> ''
           OR COALESCE(nesting_depth, 0) <> 0
           OR COALESCE(agent_name, '') <> ''
           OR UPPER(COALESCE(source, '')) LIKE '%SUBAGENT%';
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var ids = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            let cid = sqliteText(stmt, 0)
            if !cid.isEmpty { ids.insert(cid) }
        }
        return ids
    }

    private static func isAntigravityFallbackSubagentTranscript(headLines: [String]) -> Bool {
        for line in headLines.prefix(6) {
            guard let obj = parseJSONObject(line) else { continue }
            let source = (obj["source"] as? String ?? "").uppercased()
            if source.contains("SUBAGENT") { return true }
            if let parent = obj["parent_conversation_id"] as? String, !parent.isEmpty { return true }
            if let agentName = obj["agent_name"] as? String, !agentName.isEmpty { return true }
            if (obj["type"] as? String ?? "").uppercased() == "USER_INPUT" {
                let raw = obj["content"] as? String ?? ""
                if raw.contains("<SUBAGENT_TASK>") || raw.contains("你是会话任务状态分析器") {
                    return true
                }
                return false
            }
        }
        return false
    }

    private struct AntigravityTailMeta {
        var sawError = false
        var model: String?
        var contextUsed: Int?
        var turnStartedAt: Int64?
        var fallbackTitle = ""
        var preview = ""
    }

    private struct AntigravitySingleDBRow {
        let title: String
        let preview: String
        let workspace: String?
        let workspacePath: String?
        let rawStatus: String
        let notFullyIdle: Bool
        let killed: Bool
        let hasActiveChildSubagent: Bool
        let lastModifiedUnix: Int64?
        let lastUserInputUnix: Int64?
    }

    private static func querySingleAntigravityRowSQLite(dbURL: URL, sessionID: String) -> AntigravitySingleDBRow? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)

        let activeParents = AgentWatchInspector.queryActiveAntigravityParentIDs(db: db)
        let sql = """
        SELECT title, preview, last_modified_time, workspace_uris, status, not_fully_idle, killed, last_user_input_time
        FROM conversation_summaries
        WHERE conversation_id = ?
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        _ = sessionID.withCString { cstr in
            sqlite3_bind_text(stmt, 1, cstr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let rawURIs = sqliteText(stmt, 3)
        return AntigravitySingleDBRow(
            title: sqliteText(stmt, 0),
            preview: sqliteText(stmt, 1),
            workspace: extractPrimaryWorkspaceName(fromURIs: rawURIs),
            workspacePath: extractPrimaryWorkspacePath(fromURIs: rawURIs),
            rawStatus: sqliteText(stmt, 4).uppercased(),
            notFullyIdle: sqlite3_column_int(stmt, 5) != 0,
            killed: sqlite3_column_int(stmt, 6) != 0,
            hasActiveChildSubagent: activeParents.contains(sessionID),
            lastModifiedUnix: parseFlexibleTimestamp(sqliteText(stmt, 2)),
            lastUserInputUnix: parseFlexibleTimestamp(sqliteText(stmt, 7))
        )
    }

    private static func readTailInfoAntigravity(lines: [String]) -> AntigravityTailMeta {
        var meta = AntigravityTailMeta()
        for line in lines.reversed() {
            guard let obj = parseJSONObject(line) else { continue }
            let type = (obj["type"] as? String ?? "").uppercased()
            if type == "ERROR_MESSAGE" && meta.preview.isEmpty {
                meta.sawError = true
                if let err = obj["error"] as? String { meta.preview = err }
            }
            if type == "PLANNER_RESPONSE" {
                if meta.model == nil, let m = obj["model"] as? String, !m.isEmpty { meta.model = m }
                if meta.contextUsed == nil {
                    let inp = (obj["input_tokens"] as? Int) ?? 0
                    let cache = (obj["cache_read_tokens"] as? Int) ?? 0
                    if inp + cache > 0 { meta.contextUsed = inp + cache }
                }
                if meta.preview.isEmpty, let content = obj["content"] as? String {
                    let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { meta.preview = cleaned }
                }
            }
            if type == "USER_INPUT" {
                let text = extractAntigravityUserText(obj["content"] as? String ?? "")
                if meta.turnStartedAt == nil { meta.turnStartedAt = parseFlexibleTimestamp(obj["created_at"] as? String) }
                if meta.fallbackTitle.isEmpty && !text.isEmpty { meta.fallbackTitle = text }
                if meta.preview.isEmpty && !text.isEmpty { meta.preview = text }
            }
        }
        return meta
    }

    private static func readAntigravityFeed(
        sessionID: String,
        fromOffset: UInt64,
        openWindows: [OpenDesktopWindow]
    ) throws -> AgentFeedSnapshot {
        let root = antigravityRoot
        let provider = "antigravity"
        let brainDir = root.appendingPathComponent("brain/\(sessionID)")
        let transcriptURL = brainDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        guard FileManager.default.fileExists(atPath: transcriptURL.path) else {
            throw LinkError("未找到该 Antigravity 会话记录。")
        }

        let slice = try readIncrementalLines(of: transcriptURL, fromOffset: fromOffset, maxInitialTailBytes: maxFeedTailBytes)
        var items: [AgentFeedItem] = []
        var pendingImageSourcesByIndex: [Int: [RawFeedImageSource]] = [:]
        var toolIDUseCount: [String: Int] = [:]
        var latestModel: String?
        var latestContextUsed: Int?
        var lastTurnStart: Int64?
        var fallbackTitle = ""
        var latestPreview = ""
        var sawError = false

        for line in slice.lines {
            guard let obj = parseJSONObject(line) else { continue }
            let stepIdx = (obj["step_index"] as? Int) ?? items.count
            let type = (obj["type"] as? String ?? "").uppercased()
            let ts = parseFlexibleTimestamp(obj["created_at"] as? String)

            switch type {
            case "USER_INPUT":
                let text = extractAntigravityUserText(obj["content"] as? String ?? "")
                let mediaSources = extractAntigravityMediaImageSources(obj["media"])
                guard !text.isEmpty || !mediaSources.isEmpty else { continue }
                let previewText = text.isEmpty ? "[图片]" : text
                if fallbackTitle.isEmpty { fallbackTitle = previewText }
                lastTurnStart = ts ?? lastTurnStart
                latestPreview = previewText
                let itemIdx = items.count
                items.append(AgentFeedItem(
                    id: "step-\(stepIdx)-user",
                    kind: "user",
                    state: "done",
                    text: text,
                    timestamp: ts
                ))
                if !mediaSources.isEmpty {
                    pendingImageSourcesByIndex[itemIdx] = mediaSources
                }
            case "PLANNER_RESPONSE":
                if let m = obj["model"] as? String, !m.isEmpty { latestModel = m }
                let inp = (obj["input_tokens"] as? Int) ?? 0
                let cache = (obj["cache_read_tokens"] as? Int) ?? 0
                if inp + cache > 0 { latestContextUsed = inp + cache }

                if let thinking = obj["thinking"] as? String {
                    let trimmed = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let firstLine = String(trimmed.prefix { !$0.isNewline })
                        items.append(AgentFeedItem(
                            id: "step-\(stepIdx)-think",
                            kind: "thinking",
                            state: "done",
                            text: clipText(firstLine, maxChars: 120),
                            output: clipText(trimmed, maxChars: maxOutputChars),
                            timestamp: ts
                        ))
                    }
                }
                let rawTools = obj["tool_calls"] as? [[String: Any]] ?? []
                let hasTools = !rawTools.isEmpty
                if let content = obj["content"] as? String {
                    let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        latestPreview = cleaned
                        items.append(AgentFeedItem(
                            id: "step-\(stepIdx)-text",
                            kind: "assistant",
                            state: "done",
                            text: clipText(cleaned, maxChars: 16_000),
                            isFinalAnswer: !hasTools,
                            timestamp: ts
                        ))
                    }
                }
                for (tIdx, tc) in rawTools.enumerated() {
                    let baseID = (tc["id"] as? String) ?? "step-\(stepIdx)-tool-\(tIdx)"
                    // Mirror OKtaMind's agyAcpExec fix: alias reused toolCallIds so cards never overwrite.
                    let count = (toolIDUseCount[baseID] ?? 0) + 1
                    toolIDUseCount[baseID] = count
                    let uniqueID = count == 1 ? baseID : "\(baseID)#\(count)"
                    let name = (tc["name"] as? String) ?? (tc["tool"] as? String) ?? "tool"
                    let argsSummary = summarizeToolArgs(tc["arguments"] ?? tc["args"])
                    items.append(AgentFeedItem(
                        id: uniqueID,
                        kind: "tool",
                        state: "done",
                        text: name,
                        detail: argsSummary,
                        timestamp: ts
                    ))
                }
            case "ERROR_MESSAGE":
                if let err = obj["error"] as? String, !err.isEmpty {
                    sawError = true
                    latestPreview = err
                    items.append(AgentFeedItem(
                        id: "step-\(stepIdx)-err",
                        kind: "error",
                        state: "failed",
                        text: clipText(err, maxChars: 800),
                        timestamp: ts
                    ))
                }
            default:
                break
            }
        }
        attachCompressedImages(into: &items, sourcesByIndex: pendingImageSourcesByIndex)

        let mtime = (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let tailLines = readTailLines(of: transcriptURL, maxBytes: maxListTailBytes)
        let tailMeta = readTailInfoAntigravity(lines: tailLines)
        let dbRow = querySingleAntigravityRowSQLite(dbURL: root.appendingPathComponent("conversation_summaries.db"), sessionID: sessionID)
        let status: AgentRunStatus = {
            if dbRow?.killed == true { return .cancelled }
            let resolved = AgentWatchInspector.resolveAntigravityAuthoritativeState(
                rawStatus: dbRow?.rawStatus ?? "",
                notFullyIdle: dbRow?.notFullyIdle ?? false,
                killed: false,
                hasActiveChildSubagent: dbRow?.hasActiveChildSubagent ?? false,
                lines: tailLines,
                tasksDirURL: brainDir.appendingPathComponent(".system_generated/tasks"),
                transcriptMtime: mtime,
                lastModifiedUnix: dbRow?.lastModifiedUnix
            )
            switch resolved.state {
            case "approval": return .approval
            case "running": return .running
            case "failed": return .failed
            default: return sawError ? .failed : .idle
            }
        }()
        let matchingWindows = openWindows.filter { $0.appKey == provider }
        let daemonAlive = isAntigravityDaemonAlive()
        let providerName = "Antigravity"
        let rawDBTitle = dbRow?.title ?? ""
        let resolvedTitle = cleanSummaryText(
            !rawDBTitle.isEmpty
                ? rawDBTitle
                : (fallbackTitle.isEmpty ? (tailMeta.fallbackTitle.isEmpty ? "会话 \(sessionID.prefix(8))" : tailMeta.fallbackTitle) : fallbackTitle),
            maxChars: 64
        )
        let boundWin = matchWindow(
            provider: provider,
            sessionID: sessionID,
            title: resolvedTitle,
            workspace: dbRow?.workspace,
            workspacePath: dbRow?.workspacePath,
            candidates: matchingWindows,
            allowUniqueAppFallback: false
        )
        let occupancy = buildAntigravityOccupancy(
            providerName: providerName,
            workspacePath: dbRow?.workspacePath,
            bound: boundWin,
            daemonAlive: daemonAlive
        )
        let resolvedStartedAt = dbRow?.lastUserInputUnix ?? lastTurnStart ?? tailMeta.turnStartedAt
        let resolvedContext = latestContextUsed ?? tailMeta.contextUsed
        let summary = AgentSessionSummary(
            id: "\(provider):\(sessionID)",
            provider: provider,
            providerName: providerName,
            sessionID: sessionID,
            title: resolvedTitle,
            preview: cleanSummaryText(latestPreview.isEmpty ? ((dbRow?.preview.isEmpty == false ? dbRow!.preview : tailMeta.preview)) : latestPreview, maxChars: 120),
            workspace: dbRow?.workspace,
            workspacePath: dbRow?.workspacePath,
            model: latestModel ?? tailMeta.model,
            status: status,
            updatedAt: Int64(mtime.timeIntervalSince1970),
            startedAt: resolvedStartedAt,
            turnKey: "\(sessionID):\(resolvedStartedAt ?? Int64(mtime.timeIntervalSince1970))",
            contextUsedTokens: resolvedContext,
            contextWindowTokens: resolvedContext != nil ? 1_048_576 : nil,
            quotaRemaining: AgentWatchInspector.quotaRemaining(forProvider: provider),
            isLiveDesktopHosted: boundWin != nil || (!matchingWindows.isEmpty && status == .running),
            boundWindowID: boundWin?.id,
            occupancy: occupancy
        )

        return AgentFeedSnapshot(session: summary, offset: slice.nextOffset, reset: slice.reset, items: items)
    }

    // MARK: - 2. Codex (Desktop & CLI Shared ~/.codex)

    private static func listCodexSessions(limit: Int, openWindows: [OpenDesktopWindow]) -> [AgentSessionSummary] {
        let indexTitles = readCodexSessionIndexTitles()
        let sqliteMeta = queryCodexThreadsSQLite(limit: max(limit * 4, 160))
        let rollouts = recentCodexRolloutFiles(limit: max(limit * 4, 120))
        let codexWindows = openWindows.filter { $0.appKey == "codex" }
        let desktopOpen = !codexWindows.isEmpty
        let lockMap = inspectCodexThreadLocks()

        var out: [AgentSessionSummary] = []
        var seenIDs = Set<String>()

        for rollout in rollouts {
            guard let threadID = extractCodexThreadID(fromFilename: rollout.url.lastPathComponent) else { continue }
            guard seenIDs.insert(threadID).inserted else { continue }
            let dbRow = sqliteMeta[threadID]
            if dbRow?.archived == true { continue }

            let indexTitle = indexTitles[threadID]
            if isCodexSubagent(
                dbSource: dbRow?.source,
                attachedParentID: dbRow?.attachedParentID,
                agentNickname: dbRow?.agentNickname,
                agentRole: dbRow?.agentRole,
                title: indexTitle ?? dbRow?.title
            ) {
                continue
            }

            let headLines = readHeadLines(of: rollout.url, maxBytes: 8 * 1024)
            if isCodexSubagent(
                dbSource: dbRow?.source,
                attachedParentID: dbRow?.attachedParentID,
                agentNickname: dbRow?.agentNickname,
                agentRole: dbRow?.agentRole,
                title: indexTitle ?? dbRow?.title,
                rolloutHeadLines: headLines
            ) {
                continue
            }

            let tail = inspectCodexRolloutSummary(url: rollout.url, mtime: rollout.mtime)
            if tail.isSubagent { continue }
            let rawTitle = indexTitle ?? dbRow?.title ?? tail.firstUserMessage
            let cleanedTitle = cleanUserPromptImagePlaceholders(rawTitle)
            let title = cleanSummaryText(cleanedTitle.isEmpty ? "Codex \(threadID.prefix(8))" : cleanedTitle, maxChars: 64)
            let workspacePath = dbRow?.cwd ?? tail.workspacePath
            let workspace = workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? tail.workspace
            let lockHolder = lockMap[threadID]
            let desktopHeld = (lockHolder?.kind == .desktopBackground || lockHolder?.kind == .desktopWindow)
            let bound = matchWindow(
                provider: "codex",
                sessionID: threadID,
                title: title,
                workspace: workspace,
                workspacePath: workspacePath,
                candidates: codexWindows,
                allowUniqueAppFallback: desktopHeld,
                allowDeepLinkPrimaryFallback: desktopHeld
            )
            let occupancy = buildCodexOccupancy(
                lockHolder: lockHolder,
                bound: bound,
                cwd: workspacePath,
                hasCodexWindows: desktopOpen
            )

            out.append(AgentSessionSummary(
                id: "codex:\(threadID)",
                provider: "codex",
                providerName: "Codex",
                sessionID: threadID,
                title: title,
                preview: cleanSummaryText(tail.preview.isEmpty ? title : tail.preview, maxChars: 120),
                workspace: workspace,
                workspacePath: workspacePath,
                model: tail.model,
                status: tail.status,
                updatedAt: Int64(rollout.mtime.timeIntervalSince1970),
                startedAt: tail.turnStartedAt,
                turnKey: "\(threadID):\(tail.turnID.isEmpty ? String(tail.turnStartedAt ?? 0) : tail.turnID)",
                contextUsedTokens: tail.contextUsed,
                contextWindowTokens: tail.contextWindow,
                quotaRemaining: tail.quotaRemaining ?? AgentWatchInspector.quotaRemaining(forProvider: "codex"),
                isLiveDesktopHosted: bound != nil || desktopHeld || (desktopOpen && tail.status == .running),
                boundWindowID: bound?.id,
                occupancy: occupancy
            ))
            if out.count >= limit { break }
        }
        return out
    }

    private struct CodexDBRow {
        let title: String
        let cwd: String?
        let archived: Bool
        var source: String = ""
        var attachedParentID: String? = nil
        var agentNickname: String? = nil
        var agentRole: String? = nil
    }

    private static func readCodexSessionIndexTitles() -> [String: String] {
        let url = codexRoot.appendingPathComponent("session_index.jsonl")
        let lines = readTailLines(of: url, maxBytes: 256 * 1024)
        var titles: [String: String] = [:]
        for line in lines {
            guard let obj = parseJSONObject(line),
                  let id = obj["id"] as? String,
                  let name = obj["thread_name"] as? String,
                  !id.isEmpty, !name.isEmpty else { continue }
            titles[id] = name
        }
        return titles
    }

    private static func queryCodexThreadsSQLite(limit: Int) -> [String: CodexDBRow] {
        let dbURL = codexRoot.appendingPathComponent("state_5.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [:] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 400)

        let fullSQL = """
        SELECT id, title, cwd, archived,
               COALESCE(source, ''),
               COALESCE(attached_thread_parent_id, ''),
               COALESCE(agent_nickname, ''),
               COALESCE(agent_role, '')
        FROM threads ORDER BY updated_at DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        var hasExtendedColumns = true
        if sqlite3_prepare_v2(db, fullSQL, -1, &stmt, nil) != SQLITE_OK {
            hasExtendedColumns = false
            let fallbackSQL = "SELECT id, title, cwd, archived FROM threads ORDER BY updated_at DESC LIMIT ?;"
            guard sqlite3_prepare_v2(db, fallbackSQL, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        }
        guard let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var out: [String: CodexDBRow] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqliteText(stmt, 0)
            guard !id.isEmpty else { continue }
            let title = sqliteText(stmt, 1)
            let cwd = sqliteText(stmt, 2)
            let archived = sqlite3_column_int(stmt, 3) != 0
            let source = hasExtendedColumns ? sqliteText(stmt, 4) : ""
            let attachedParent = hasExtendedColumns ? sqliteText(stmt, 5) : ""
            let nickname = hasExtendedColumns ? sqliteText(stmt, 6) : ""
            let role = hasExtendedColumns ? sqliteText(stmt, 7) : ""
            out[id] = CodexDBRow(
                title: title,
                cwd: cwd.isEmpty ? nil : cwd,
                archived: archived,
                source: source,
                attachedParentID: attachedParent.isEmpty ? nil : attachedParent,
                agentNickname: nickname.isEmpty ? nil : nickname,
                agentRole: role.isEmpty ? nil : role
            )
        }
        return out
    }

    private static func recentCodexRolloutFiles(limit: Int) -> [(url: URL, mtime: Date)] {
        let sessionsRoot = codexRoot.appendingPathComponent("sessions")
        let fm = FileManager.default
        let now = Date()
        let cal = Calendar(identifier: .gregorian)
        var found: [(url: URL, mtime: Date)] = []

        for offset in 0..<codexLookbackDays {
            guard let day = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            let comps = cal.dateComponents([.year, .month, .day], from: day)
            guard let y = comps.year, let m = comps.month, let d = comps.day else { continue }
            let dir = sessionsRoot.appendingPathComponent(String(format: "%04d/%02d/%02d", y, m, d))
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for f in files where f.lastPathComponent.hasPrefix("rollout-") && f.pathExtension == "jsonl" {
                if let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                    found.append((f, mtime))
                }
            }
            if found.count >= limit * 3 && offset >= 3 { break }
        }
        found.sort { $0.mtime > $1.mtime }
        return Array(found.prefix(limit))
    }

    private static func findCodexRollout(threadID: String) -> URL? {
        let sessionsRoot = codexRoot.appendingPathComponent("sessions")
        let fm = FileManager.default
        let suffix = "-\(threadID).jsonl"
        let now = Date()
        let cal = Calendar(identifier: .gregorian)
        for offset in 0..<codexLookbackDays {
            guard let day = cal.date(byAdding: .day, value: -offset, to: now) else { continue }
            let comps = cal.dateComponents([.year, .month, .day], from: day)
            guard let y = comps.year, let m = comps.month, let d = comps.day else { continue }
            let dir = sessionsRoot.appendingPathComponent(String(format: "%04d/%02d/%02d", y, m, d))
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            if let hit = names.first(where: { $0.hasPrefix("rollout-") && $0.hasSuffix(suffix) }) {
                return dir.appendingPathComponent(hit)
            }
        }
        return nil
    }

    private struct CodexSummaryMeta {
        var status: AgentRunStatus = .idle
        var model: String?
        var workspace: String?
        var workspacePath: String?
        var contextUsed: Int?
        var contextWindow: Int?
        var quotaRemaining: Double?
        var turnStartedAt: Int64?
        var turnID = ""
        var firstUserMessage = ""
        var preview = ""
        var isSubagent = false
    }

    private static func inspectCodexRolloutSummary(url: URL, mtime: Date) -> CodexSummaryMeta {
        var meta = CodexSummaryMeta()
        let lines = readTailLines(of: url, maxBytes: maxListTailBytes)

        for line in lines.reversed() {
            guard let obj = parseJSONObject(line) else { continue }
            let topType = obj["type"] as? String ?? ""
            let payload = obj["payload"] as? [String: Any]
            let pType = payload?["type"] as? String ?? ""

            if topType == "session_meta" {
                if let p = payload, isCodexSessionMetaSubagentPayload(p) {
                    meta.isSubagent = true
                }
                if meta.workspacePath == nil, let cwd = payload?["cwd"] as? String, !cwd.isEmpty {
                    meta.workspacePath = cwd
                    meta.workspace = URL(fileURLWithPath: cwd).lastPathComponent
                }
            }
            if meta.model == nil && topType == "turn_context", let m = payload?["model"] as? String, !m.isEmpty {
                meta.model = m
            }
            if topType == "event_msg" && pType == "token_count" {
                if meta.contextUsed == nil || meta.contextWindow == nil, let info = payload?["info"] as? [String: Any] {
                    if let last = info["last_token_usage"] as? [String: Any] {
                        let inp = last["input_tokens"] as? Int ?? 0
                        let tot = last["total_tokens"] as? Int ?? 0
                        meta.contextUsed = inp > 0 ? inp : (tot > 0 ? tot : nil)
                    }
                    if let win = info["model_context_window"] as? Int, win > 0 {
                        meta.contextWindow = win
                    }
                }
                if meta.quotaRemaining == nil,
                   let limits = payload?["rate_limits"] as? [String: Any],
                   let primary = limits["primary"] as? [String: Any],
                   let usedPct = primary["used_percent"] as? Double {
                    meta.quotaRemaining = max(0, min(1, 1.0 - usedPct / 100.0))
                }
            }
            if meta.turnStartedAt == nil && topType == "event_msg" && (pType == "task_started" || pType == "turn_started") {
                meta.turnStartedAt = parseFlexibleTimestamp(obj["timestamp"] as? String)
                if meta.turnID.isEmpty, let tid = payload?["turn_id"] as? String { meta.turnID = tid }
            }
            if meta.preview.isEmpty {
                if topType == "event_msg" && pType == "agent_message", let msg = payload?["message"] as? String, !msg.isEmpty {
                    meta.preview = msg
                } else if topType == "response_item" && pType == "message" && (payload?["role"] as? String) == "assistant" {
                    let txt = extractCodexContentText(payload?["content"])
                    if !txt.isEmpty { meta.preview = txt }
                }
            }
            if meta.firstUserMessage.isEmpty {
                if topType == "event_msg" && pType == "user_message", let rawMsg = payload?["message"] as? String, !isCodexSystemPreamble(rawMsg) {
                    let cleanMsg = cleanUserPromptImagePlaceholders(rawMsg)
                    if !cleanMsg.isEmpty { meta.firstUserMessage = cleanMsg }
                } else if topType == "response_item" && pType == "message" && (payload?["role"] as? String) == "user" {
                    let parsed = extractCodexUserContent(payload?["content"])
                    if !parsed.text.isEmpty && !isCodexSystemPreamble(parsed.text) {
                        meta.firstUserMessage = parsed.text
                    } else if !parsed.imageSources.isEmpty {
                        meta.firstUserMessage = "[图片]"
                    }
                }
            }
        }

        let eval = AgentWatchInspector.analyzeCodexRolloutLines(lines, mtime: mtime)
        if meta.turnStartedAt == nil { meta.turnStartedAt = eval.turnStartedAt }
        if meta.turnID.isEmpty { meta.turnID = eval.turnID }
        switch eval.state {
        case "running": meta.status = .running
        case "failed": meta.status = .failed
        case "cancelled": meta.status = .cancelled
        default: meta.status = eval.sawTerminalEvent ? .completed : .idle
        }
        return meta
    }

    private static func readCodexFeed(
        sessionID: String,
        fromOffset: UInt64,
        openWindows: [OpenDesktopWindow]
    ) throws -> AgentFeedSnapshot {
        guard let url = findCodexRollout(threadID: sessionID) else {
            throw LinkError("未找到该 Codex 会话记录。")
        }
        let slice = try readIncrementalLines(of: url, fromOffset: fromOffset, maxInitialTailBytes: maxFeedTailBytes)
        var items: [AgentFeedItem] = []
        var pendingImageSourcesByIndex: [Int: [RawFeedImageSource]] = [:]
        var toolIndexByCallID: [String: Int] = [:]

        func appendOrMergeCodexUserMessage(id: String, text: String, imageSources: [RawFeedImageSource], ts: Int64?) {
            guard !text.isEmpty || !imageSources.isEmpty else { return }
            if let lastIdx = items.indices.last, items[lastIdx].kind == "user" {
                let prevText = items[lastIdx].text
                let prevImages = pendingImageSourcesByIndex[lastIdx] ?? []
                let sameText = (!text.isEmpty && prevText == text)
                let companionImageSplit = (prevText.isEmpty && !prevImages.isEmpty && !text.isEmpty)
                    || (!prevText.isEmpty && prevImages.isEmpty && text.isEmpty && !imageSources.isEmpty)
                let sameTimestampWindow = (ts == nil || items[lastIdx].timestamp == nil || abs((ts ?? 0) - (items[lastIdx].timestamp ?? 0)) <= 3)
                if sameText || (companionImageSplit && sameTimestampWindow) {
                    if prevText.isEmpty && !text.isEmpty {
                        items[lastIdx].text = text
                    }
                    if !imageSources.isEmpty && prevImages.isEmpty {
                        pendingImageSourcesByIndex[lastIdx] = imageSources
                    }
                    return
                }
            }
            let idx = items.count
            items.append(AgentFeedItem(id: id, kind: "user", state: "done", text: text, timestamp: ts))
            if !imageSources.isEmpty {
                pendingImageSourcesByIndex[idx] = imageSources
            }
        }

        for (lineIdx, line) in slice.lines.enumerated() {
            guard let obj = parseJSONObject(line) else { continue }
            let topType = obj["type"] as? String ?? ""
            let payload = obj["payload"] as? [String: Any]
            let pType = payload?["type"] as? String ?? ""
            let ordinal = (obj["ordinal"] as? Int) ?? lineIdx
            let ts = parseFlexibleTimestamp(obj["timestamp"] as? String)

            if topType == "event_msg" && pType == "user_message" {
                let rawMsg = (payload?["message"] as? String) ?? ""
                if !rawMsg.isEmpty && isCodexSystemPreamble(rawMsg) { continue }
                let cleanMsg = cleanUserPromptImagePlaceholders(rawMsg)
                let imgSources = extractCodexEventImageSources(payload)
                appendOrMergeCodexUserMessage(id: "codex-u-\(ordinal)", text: cleanMsg, imageSources: imgSources, ts: ts)
            } else if topType == "response_item" && pType == "message" {
                let role = payload?["role"] as? String ?? ""
                let msgID = (payload?["id"] as? String) ?? "codex-m-\(ordinal)"
                if role == "user" {
                    let rawFull = extractCodexContentText(payload?["content"])
                    if isCodexSystemPreamble(rawFull) { continue }
                    let parsed = extractCodexUserContent(payload?["content"])
                    if !parsed.text.isEmpty && isCodexSystemPreamble(parsed.text) { continue }
                    appendOrMergeCodexUserMessage(id: msgID, text: parsed.text, imageSources: parsed.imageSources, ts: ts)
                } else if role == "assistant" {
                    let txt = extractCodexContentText(payload?["content"])
                    guard !txt.isEmpty else { continue }
                    items.append(AgentFeedItem(id: msgID, kind: "assistant", state: "done", text: clipText(txt, maxChars: 16_000), isFinalAnswer: true, timestamp: ts))
                }
            } else if topType == "event_msg" && pType == "agent_message",
                      let msg = payload?["message"] as? String, !msg.isEmpty {
                if items.last?.kind == "assistant" && items.last?.text == msg { continue }
                items.append(AgentFeedItem(id: "codex-a-\(ordinal)", kind: "assistant", state: "done", text: clipText(msg, maxChars: 16_000), isFinalAnswer: true, timestamp: ts))
            } else if topType == "response_item" && pType == "reasoning" {
                let rid = (payload?["id"] as? String) ?? "codex-r-\(ordinal)"
                let summaryArr = payload?["summary"] as? [[String: Any]] ?? []
                let textParts = summaryArr.compactMap { $0["text"] as? String }.filter { !$0.isEmpty }
                let strArr = payload?["summary"] as? [String] ?? []
                let combined = (textParts.isEmpty ? strArr : textParts).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !combined.isEmpty {
                    let head = String(combined.prefix { !$0.isNewline })
                    items.append(AgentFeedItem(id: rid, kind: "thinking", state: "done", text: clipText(head, maxChars: 120), output: clipText(combined, maxChars: maxOutputChars), timestamp: ts))
                }
            } else if topType == "response_item" && (pType == "function_call" || pType == "custom_tool_call") {
                let callID = (payload?["call_id"] as? String) ?? (payload?["id"] as? String) ?? "codex-t-\(ordinal)"
                let name = (payload?["name"] as? String) ?? pType
                let detail = summarizeToolArgs(payload?["arguments"] ?? payload?["input"])
                toolIndexByCallID[callID] = items.count
                items.append(AgentFeedItem(id: callID, kind: "tool", state: "running", text: name, detail: detail, timestamp: ts))
            } else if topType == "response_item" && (pType == "function_call_output" || pType == "custom_tool_call_output") {
                let callID = (payload?["call_id"] as? String) ?? (payload?["id"] as? String) ?? ""
                let outText = clipText((payload?["output"] as? String) ?? "", maxChars: maxOutputChars)
                if let idx = toolIndexByCallID[callID], items.indices.contains(idx) {
                    items[idx].state = "done"
                    if !outText.isEmpty { items[idx].output = outText }
                }
            }
        }
        attachCompressedImages(into: &items, sourcesByIndex: pendingImageSourcesByIndex)

        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let tail = inspectCodexRolloutSummary(url: url, mtime: mtime)
        let dbRow = querySingleCodexThreadSQLite(threadID: sessionID)
        let indexTitles = fromOffset == 0 ? readCodexSessionIndexTitles() : [:]
        let codexWindows = openWindows.filter { $0.appKey == "codex" }
        let title = cleanSummaryText(indexTitles[sessionID] ?? dbRow?.title ?? (tail.firstUserMessage.isEmpty ? "Codex \(sessionID.prefix(8))" : tail.firstUserMessage), maxChars: 64)
        let workspacePath = dbRow?.cwd ?? tail.workspacePath
        let workspace = workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? tail.workspace
        let lockHolder = inspectSingleCodexThreadLock(threadID: sessionID)
        let desktopHeld = (lockHolder?.kind == .desktopBackground || lockHolder?.kind == .desktopWindow)
        let bound = matchWindow(
            provider: "codex",
            sessionID: sessionID,
            title: title,
            workspace: workspace,
            workspacePath: workspacePath,
            candidates: codexWindows,
            allowUniqueAppFallback: desktopHeld,
            allowDeepLinkPrimaryFallback: desktopHeld
        )
        let occupancy = buildCodexOccupancy(
            lockHolder: lockHolder,
            bound: bound,
            cwd: workspacePath,
            hasCodexWindows: !codexWindows.isEmpty
        )
        let summary = AgentSessionSummary(
            id: "codex:\(sessionID)",
            provider: "codex",
            providerName: "Codex",
            sessionID: sessionID,
            title: title,
            preview: cleanSummaryText(tail.preview.isEmpty ? title : tail.preview, maxChars: 120),
            workspace: workspace,
            workspacePath: workspacePath,
            model: tail.model,
            status: tail.status,
            updatedAt: Int64(mtime.timeIntervalSince1970),
            startedAt: tail.turnStartedAt,
            turnKey: "\(sessionID):\(tail.turnID.isEmpty ? String(tail.turnStartedAt ?? 0) : tail.turnID)",
            contextUsedTokens: tail.contextUsed,
            contextWindowTokens: tail.contextWindow,
            quotaRemaining: tail.quotaRemaining,
            isLiveDesktopHosted: bound != nil || desktopHeld || (!codexWindows.isEmpty && tail.status == .running),
            boundWindowID: bound?.id,
            occupancy: occupancy
        )
        return AgentFeedSnapshot(session: summary, offset: slice.nextOffset, reset: slice.reset, items: items)
    }

    // MARK: - 3. Claude Desktop (Code) & Claude Code (~/.claude)

    private static func listClaudeSessions(limit: Int, openWindows: [OpenDesktopWindow]) -> [AgentSessionSummary] {
        let projectsDir = claudeRoot.appendingPathComponent("projects")
        let fm = FileManager.default
        guard let projectFolders = try? fm.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return []
        }

        let liveMap = inspectClaudeLiveSessions()
        let claudeWindows = openWindows.filter { $0.appKey == "claude" }

        var transcripts: [(url: URL, sessionID: String, mtime: Date)] = []
        for folder in projectFolders {
            guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for entry in entries where entry.pathExtension == "jsonl" {
                let stem = entry.deletingPathExtension().lastPathComponent
                if stem.lowercased().hasPrefix("agent-") { continue }
                if let mtime = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                    transcripts.append((entry, stem, mtime))
                }
            }
        }
        transcripts.sort { $0.mtime > $1.mtime }

        var out: [AgentSessionSummary] = []
        for item in transcripts {
            let liveEntry = liveMap[item.sessionID]
            let meta = inspectClaudeTranscriptSummary(url: item.url, mtime: item.mtime, isLive: liveEntry != nil)
            // Strictly exclude Claude sidechain/subagent transcripts and pure slash-command shell noise.
            guard !meta.isSubagent, meta.hasMeaningfulContent else { continue }
            let rawTitle = !meta.title.isEmpty ? meta.title : (liveEntry?.name ?? "")
            let title = cleanSummaryText(rawTitle.isEmpty ? "Claude \(item.sessionID.prefix(8))" : rawTitle, maxChars: 64)
            let cwd = meta.cwd ?? liveEntry?.cwd
            let workspace = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
            let desktopHeld = (liveEntry?.occupancyKind == .desktopWindow)
            let bound = matchWindow(
                provider: "claude",
                sessionID: item.sessionID,
                title: title,
                workspace: workspace,
                workspacePath: cwd,
                candidates: claudeWindows,
                allowUniqueAppFallback: desktopHeld
            )
            let occupancy = buildClaudeOccupancy(live: liveEntry, bound: bound, cwd: cwd)
            let isHosted = desktopHeld || bound != nil

            out.append(AgentSessionSummary(
                id: "claude:\(item.sessionID)",
                provider: "claude",
                providerName: "Claude",
                sessionID: item.sessionID,
                title: title,
                preview: cleanSummaryText(meta.preview.isEmpty ? title : meta.preview, maxChars: 120),
                workspace: workspace,
                workspacePath: cwd,
                model: meta.model,
                status: meta.status,
                updatedAt: Int64(item.mtime.timeIntervalSince1970),
                startedAt: meta.turnStartedAt ?? liveEntry?.startedAt,
                turnKey: "\(item.sessionID):\(meta.turnStartedAt ?? Int64(item.mtime.timeIntervalSince1970))",
                contextUsedTokens: meta.contextUsed,
                contextWindowTokens: meta.contextUsed != nil ? inferredClaudeContextWindow(model: meta.model) : nil,
                quotaRemaining: AgentWatchInspector.quotaRemaining(forProvider: "claude"),
                isLiveDesktopHosted: isHosted,
                boundWindowID: bound?.id,
                occupancy: occupancy
            ))
            if out.count >= limit { break }
        }
        return out
    }

    static func inspectClaudeLiveSessions() -> [String: LiveClaudeSession] {
        let dir = claudeRoot.appendingPathComponent("sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [:] }
        var map: [String: LiveClaudeSession] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sid = obj["sessionId"] as? String, !sid.isEmpty,
                  let pid = (obj["pid"] as? Int).map(pid_t.init), pid > 1 else { continue }
            // Ignore pre-warmed bg-spare slots (`"spare": true`) so idle pool processes never falsely mark sessions occupied.
            if (obj["spare"] as? Bool) == true { continue }
            // Exclude dead and zombie (`SZOMB`) processes.
            guard isProcessAliveNonZombie(pid) else { continue }
            let startedMs = (obj["startedAt"] as? Double) ?? Double(obj["startedAt"] as? Int64 ?? 0)
            let startedSec = startedMs > 10_000_000_000 ? Int64(startedMs / 1000.0) : (startedMs > 0 ? Int64(startedMs) : nil)
            let entry = (obj["entrypoint"] as? String ?? "").lowercased()
            let kind = (obj["kind"] as? String ?? "").lowercased()
            let status = (obj["status"] as? String ?? "idle").lowercased()
            let name = obj["name"] as? String
            let jobID = obj["jobId"] as? String
            let classified = classifyProcessHost(pid: pid, explicitEntrypoint: entry, kind: kind)
            map[sid] = LiveClaudeSession(
                pid: pid,
                cwd: obj["cwd"] as? String,
                startedAt: startedSec,
                entrypoint: entry,
                kind: kind,
                status: status,
                name: name,
                jobID: jobID,
                occupancyKind: classified.kind,
                hostApp: classified.hostApp
            )
        }
        return map
    }

    static func inspectClaudeSessionOccupancy(
        sessionID: String,
        openWindows: [OpenDesktopWindow]
    ) -> (live: LiveClaudeSession?, boundWindow: OpenDesktopWindow?, occupancy: AgentOccupancyInfo) {
        let live = inspectClaudeLiveSessions()[sessionID]
        let meta = lookupSessionMeta(provider: "claude", sessionID: sessionID)
        let cwd = meta?.workspacePath ?? live?.cwd
        let workspace = meta?.workspace ?? cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        let title = meta?.title ?? live?.name ?? ""
        let claudeWindows = openWindows.filter { $0.appKey == "claude" }
        let desktopHeld = (live?.occupancyKind == .desktopWindow)
        let bound = matchWindow(
            provider: "claude",
            sessionID: sessionID,
            title: title,
            workspace: workspace,
            workspacePath: cwd,
            candidates: claudeWindows,
            allowUniqueAppFallback: desktopHeld
        )
        let occupancy = buildClaudeOccupancy(live: live, bound: bound, cwd: cwd)
        return (live, bound, occupancy)
    }

    private static func findClaudeTranscript(sessionID: String) -> URL? {
        let projectsDir = claudeRoot.appendingPathComponent("projects")
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) else { return nil }
        for folder in folders {
            let candidate = folder.appendingPathComponent("\(sessionID).jsonl")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private struct ClaudeSummaryMeta {
        var title = ""
        var preview = ""
        var cwd: String?
        var model: String?
        var contextUsed: Int?
        var turnStartedAt: Int64?
        var status: AgentRunStatus = .idle
        var hasMeaningfulContent = false
        var isSubagent = false
    }

    private static func inspectClaudeTranscriptSummary(url: URL, mtime: Date, isLive: Bool) -> ClaudeSummaryMeta {
        var meta = ClaudeSummaryMeta()
        let headLines = readHeadLines(of: url, maxBytes: 48 * 1024)
        if isClaudeSubagentTranscript(filename: url.lastPathComponent, headLines: headLines) {
            meta.isSubagent = true
            return meta
        }
        let tailLines = readTailLines(of: url, maxBytes: maxListTailBytes)

        var customTitle: String?
        var agentName: String?
        var firstPrompt: String?

        for line in headLines {
            guard let obj = parseJSONObject(line) else { continue }
            if meta.cwd == nil, let c = obj["cwd"] as? String, !c.isEmpty { meta.cwd = c }
            let t = obj["type"] as? String ?? ""
            if t == "custom-title", let ct = obj["customTitle"] as? String, !ct.isEmpty {
                customTitle = ct
                meta.hasMeaningfulContent = true
            }
            if t == "agent-name", let an = obj["agentName"] as? String, !an.isEmpty { agentName = an }
            if firstPrompt == nil && t == "user" && (obj["isMeta"] as? Bool) != true {
                let turn = extractClaudeUserTurn(obj)
                if !turn.text.isEmpty && !isClaudeSystemNoisePrompt(turn.text) {
                    firstPrompt = turn.text
                    meta.hasMeaningfulContent = true
                } else if !turn.imageSources.isEmpty {
                    firstPrompt = "[图片]"
                    meta.hasMeaningfulContent = true
                }
            }
            if t == "assistant", let msg = obj["message"] as? [String: Any],
               let blocks = msg["content"] as? [[String: Any]],
               blocks.contains(where: { ($0["type"] as? String) == "text" && !(($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }) {
                meta.hasMeaningfulContent = true
            }
        }

        for line in tailLines {
            guard let obj = parseJSONObject(line) else { continue }
            let t = obj["type"] as? String ?? ""
            if t == "custom-title", let ct = obj["customTitle"] as? String, !ct.isEmpty {
                customTitle = ct
                meta.hasMeaningfulContent = true
            }
            if t == "agent-name", let an = obj["agentName"] as? String, !an.isEmpty { agentName = an }
            if t == "user" && (obj["isMeta"] as? Bool) != true {
                let turn = extractClaudeUserTurn(obj)
                let hasValidText = !turn.text.isEmpty && !isClaudeSystemNoisePrompt(turn.text)
                if hasValidText || !turn.imageSources.isEmpty {
                    let previewText = hasValidText
                        ? (turn.imageSources.isEmpty ? turn.text : "[图片] \(turn.text)")
                        : "[图片]"
                    if firstPrompt == nil { firstPrompt = hasValidText ? turn.text : "[图片]" }
                    meta.preview = previewText
                    meta.hasMeaningfulContent = true
                    meta.turnStartedAt = parseFlexibleTimestamp(obj["timestamp"] as? String) ?? meta.turnStartedAt
                }
            } else if t == "assistant", let msg = obj["message"] as? [String: Any] {
                if let m = msg["model"] as? String, m != "<synthetic>", !m.isEmpty { meta.model = m }
                if let usage = msg["usage"] as? [String: Any] {
                    let total = (usage["input_tokens"] as? Int ?? 0)
                        + (usage["cache_creation_input_tokens"] as? Int ?? 0)
                        + (usage["cache_read_input_tokens"] as? Int ?? 0)
                    if total > 0 { meta.contextUsed = total }
                }
                if let blocks = msg["content"] as? [[String: Any]] {
                    for b in blocks where (b["type"] as? String) == "text" {
                        if let txt = b["text"] as? String, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            meta.preview = txt
                            meta.hasMeaningfulContent = true
                        }
                    }
                }
            }
        }

        meta.title = customTitle ?? agentName ?? firstPrompt ?? ""
        let eval = AgentWatchInspector.analyzeClaudeTranscriptLines(tailLines, mtime: mtime, isLive: isLive)
        if let ts = eval.turnStartedAt { meta.turnStartedAt = ts }
        meta.status = eval.inFlight ? .running : (eval.sawExplicitEnd ? .completed : .idle)
        return meta
    }

    private static func readClaudeFeed(
        sessionID: String,
        fromOffset: UInt64,
        openWindows: [OpenDesktopWindow]
    ) throws -> AgentFeedSnapshot {
        guard let url = findClaudeTranscript(sessionID: sessionID) else {
            throw LinkError("未找到该 Claude 会话记录。")
        }
        let slice = try readIncrementalLines(of: url, fromOffset: fromOffset, maxInitialTailBytes: maxFeedTailBytes)
        var items: [AgentFeedItem] = []
        var pendingImageSourcesByIndex: [Int: [RawFeedImageSource]] = [:]
        var toolIndexByID: [String: Int] = [:]

        for (lineIdx, line) in slice.lines.enumerated() {
            guard let obj = parseJSONObject(line) else { continue }
            let t = obj["type"] as? String ?? ""
            let uuid = (obj["uuid"] as? String) ?? "claude-\(lineIdx)"
            let ts = parseFlexibleTimestamp(obj["timestamp"] as? String)

            if t == "user" {
                guard (obj["isMeta"] as? Bool) != true, (obj["isCompactSummary"] as? Bool) != true else { continue }
                if let msg = obj["message"] as? [String: Any], let blocks = msg["content"] as? [[String: Any]] {
                    for b in blocks where (b["type"] as? String) == "tool_result" {
                        if let tid = b["tool_use_id"] as? String, let idx = toolIndexByID[tid], items.indices.contains(idx) {
                            let isErr = (b["is_error"] as? Bool) == true
                            items[idx].state = isErr ? "failed" : "done"
                            let outText = extractClaudeToolResultText(b["content"])
                            if !outText.isEmpty { items[idx].output = clipText(outText, maxChars: maxOutputChars) }
                        }
                    }
                }
                let turn = extractClaudeUserTurn(obj)
                if !turn.text.isEmpty || !turn.imageSources.isEmpty {
                    if turn.text.hasPrefix("[Request interrupted") {
                        items.append(AgentFeedItem(id: uuid, kind: "notice", state: "done", text: "请求已由用户中断", timestamp: ts))
                    } else if turn.imageSources.isEmpty && isClaudeSystemNoisePrompt(turn.text) {
                        continue
                    } else {
                        let cleanText = isClaudeSystemNoisePrompt(turn.text) ? "" : turn.text
                        let itemIdx = items.count
                        items.append(AgentFeedItem(id: uuid, kind: "user", state: "done", text: cleanText, timestamp: ts))
                        if !turn.imageSources.isEmpty {
                            pendingImageSourcesByIndex[itemIdx] = turn.imageSources
                        }
                    }
                }
            } else if t == "assistant", let msg = obj["message"] as? [String: Any],
                      let blocks = msg["content"] as? [[String: Any]] {
                let stopReason = msg["stop_reason"] as? String ?? ""
                let hasToolUse = blocks.contains { ($0["type"] as? String) == "tool_use" }
                for (bIdx, b) in blocks.enumerated() {
                    let bt = b["type"] as? String ?? ""
                    if bt == "thinking", let think = b["thinking"] as? String {
                        let trimmed = think.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            let firstLine = String(trimmed.prefix { !$0.isNewline })
                            items.append(AgentFeedItem(
                                id: "\(uuid)#think-\(bIdx)",
                                kind: "thinking",
                                state: "done",
                                text: clipText(firstLine, maxChars: 120),
                                output: clipText(trimmed, maxChars: maxOutputChars),
                                timestamp: ts
                            ))
                        }
                    } else if bt == "text", let txt = b["text"] as? String {
                        let trimmed = txt.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            items.append(AgentFeedItem(
                                id: "\(uuid)#text-\(bIdx)",
                                kind: "assistant",
                                state: "done",
                                text: clipText(trimmed, maxChars: 16_000),
                                isFinalAnswer: !hasToolUse && stopReason != "tool_use",
                                timestamp: ts
                            ))
                        }
                    } else if bt == "tool_use", let tid = b["id"] as? String, let name = b["name"] as? String {
                        let detail = summarizeToolArgs(b["input"])
                        toolIndexByID[tid] = items.count
                        items.append(AgentFeedItem(
                            id: tid,
                            kind: "tool",
                            state: "running",
                            text: name,
                            detail: detail,
                            timestamp: ts
                        ))
                    }
                }
            }
        }
        attachCompressedImages(into: &items, sourcesByIndex: pendingImageSourcesByIndex)

        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let liveMap = inspectClaudeLiveSessions()
        let liveEntry = liveMap[sessionID]
        let meta = inspectClaudeTranscriptSummary(url: url, mtime: mtime, isLive: liveEntry != nil)
        let claudeWindows = openWindows.filter { $0.appKey == "claude" }
        let rawTitle = !meta.title.isEmpty ? meta.title : (liveEntry?.name ?? "")
        let title = cleanSummaryText(rawTitle.isEmpty ? "Claude \(sessionID.prefix(8))" : rawTitle, maxChars: 64)
        let cwd = meta.cwd ?? liveEntry?.cwd
        let workspace = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        let desktopHeld = (liveEntry?.occupancyKind == .desktopWindow)
        let bound = matchWindow(
            provider: "claude",
            sessionID: sessionID,
            title: title,
            workspace: workspace,
            workspacePath: cwd,
            candidates: claudeWindows,
            allowUniqueAppFallback: desktopHeld
        )
        let occupancy = buildClaudeOccupancy(live: liveEntry, bound: bound, cwd: cwd)
        let summary = AgentSessionSummary(
            id: "claude:\(sessionID)",
            provider: "claude",
            providerName: "Claude",
            sessionID: sessionID,
            title: title,
            preview: cleanSummaryText(meta.preview.isEmpty ? title : meta.preview, maxChars: 120),
            workspace: workspace,
            workspacePath: cwd,
            model: meta.model,
            status: meta.status,
            updatedAt: Int64(mtime.timeIntervalSince1970),
            startedAt: meta.turnStartedAt ?? liveEntry?.startedAt,
            turnKey: "\(sessionID):\(meta.turnStartedAt ?? Int64(mtime.timeIntervalSince1970))",
            contextUsedTokens: meta.contextUsed,
            contextWindowTokens: meta.contextUsed != nil ? inferredClaudeContextWindow(model: meta.model) : nil,
            quotaRemaining: AgentWatchInspector.quotaRemaining(forProvider: "claude"),
            isLiveDesktopHosted: desktopHeld || bound != nil,
            boundWindowID: bound?.id,
            occupancy: occupancy
        )
        return AgentFeedSnapshot(session: summary, offset: slice.nextOffset, reset: slice.reset, items: items)
    }

    // MARK: - Shared Low-Level File & Text Helpers

    private struct IncrementalSlice {
        let lines: [String]
        let nextOffset: UInt64
        let reset: Bool
    }

    private static func readIncrementalLines(
        of url: URL,
        fromOffset: UInt64,
        maxInitialTailBytes: UInt64
    ) throws -> IncrementalSlice {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize > 0 else { return IncrementalSlice(lines: [], nextOffset: 0, reset: fromOffset == 0) }

        let reset: Bool
        let startOffset: UInt64
        let dropFirstLine: Bool
        if fromOffset == 0 || fromOffset > fileSize {
            reset = true
            startOffset = fileSize > maxInitialTailBytes ? fileSize - maxInitialTailBytes : 0
            dropFirstLine = startOffset > 0
        } else {
            reset = false
            startOffset = fromOffset
            dropFirstLine = false
        }

        if startOffset >= fileSize {
            return IncrementalSlice(lines: [], nextOffset: fileSize, reset: reset)
        }
        try handle.seek(toOffset: startOffset)
        guard let data = try handle.readToEnd(), !data.isEmpty else {
            return IncrementalSlice(lines: [], nextOffset: startOffset, reset: reset)
        }
        // Only advance cursor through the last complete newline so partial in-progress JSON lines wait for the next poll.
        guard let lastNewline = data.lastIndex(of: 0x0A) else {
            return IncrementalSlice(lines: [], nextOffset: startOffset, reset: reset)
        }
        let complete = data[...lastNewline]
        let nextOffset = startOffset + UInt64(lastNewline + 1)
        var lines = String(decoding: complete, as: UTF8.self)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if dropFirstLine && !lines.isEmpty { lines.removeFirst() }
        return IncrementalSlice(lines: lines, nextOffset: nextOffset, reset: reset)
    }

    private static func readHeadLines(of url: URL, maxBytes: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return [] }
        let raw = String(decoding: data, as: UTF8.self)
        return raw.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func readTailLines(of url: URL, maxBytes: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return [] }
        var lines = String(decoding: data, as: UTF8.self)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if start > 0 && !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    private static func parseJSONObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func sqliteText(_ stmt: OpaquePointer, _ col: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, col) else { return "" }
        return String(cString: ptr)
    }

    private static func parseFlexibleTimestamp(_ raw: String?) -> Int64? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return Int64(d.timeIntervalSince1970) }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: raw) { return Int64(d.timeIntervalSince1970) }
        // SQLite datetime format: "2026-12-20 15:38:15+00:00" or "2026-12-20 15:38:15"
        let normalized = raw.replacingOccurrences(of: " ", with: "T")
        if let d = f1.date(from: normalized) ?? f2.date(from: normalized) {
            return Int64(d.timeIntervalSince1970)
        }
        if let d = f2.date(from: normalized + "Z") {
            return Int64(d.timeIntervalSince1970)
        }
        return nil
    }

    private static func extractAntigravityUserText(_ raw: String) -> String {
        if let start = raw.range(of: "<USER_REQUEST>"),
           let end = raw.range(of: "</USER_REQUEST>", range: start.upperBound..<raw.endIndex) {
            return cleanUserPromptImagePlaceholders(String(raw[start.upperBound..<end.lowerBound]))
        }
        if raw.contains("<CONTEXT_SUMMARY>") || raw.contains("<SYSTEM_MESSAGE>") {
            return ""
        }
        return cleanUserPromptImagePlaceholders(raw)
    }

    private static func extractPrimaryWorkspacePath(fromURIs raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        func normalizeURI(_ value: String) -> String? {
            let cleaned = value.trimmingCharacters(in: CharacterSet(charactersIn: " \"[]"))
            guard !cleaned.isEmpty else { return nil }
            if cleaned.hasPrefix("file://"), let url = URL(string: cleaned) {
                let path = url.path
                return path.isEmpty ? nil : path
            }
            if cleaned.hasPrefix("/") {
                return cleaned.removingPercentEncoding ?? cleaned
            }
            return nil
        }
        if let data = trimmed.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = arr.compactMap(normalizeURI).first {
            return first
        }
        let parts = trimmed.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        return parts.compactMap(normalizeURI).first
    }

    private static func extractPrimaryWorkspaceName(fromURIs raw: String) -> String? {
        if let path = extractPrimaryWorkspacePath(fromURIs: raw) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            if !name.isEmpty { return name }
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
           let first = arr.first {
            let url = URL(string: first) ?? URL(fileURLWithPath: first)
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            return name.isEmpty ? nil : name
        }
        let parts = trimmed.components(separatedBy: CharacterSet(charactersIn: ",;\n"))
        if let first = parts.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            let cleaned = first.trimmingCharacters(in: CharacterSet(charactersIn: " \"[]"))
            let url = URL(string: cleaned) ?? URL(fileURLWithPath: cleaned)
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            return name.isEmpty ? nil : name
        }
        return nil
    }

    private static func extractCodexContentText(_ content: Any?) -> String {
        if let str = content as? String { return str.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let arr = content as? [[String: Any]] else { return "" }
        return arr.compactMap { item -> String? in
            let t = item["type"] as? String ?? ""
            guard t == "text" || t == "input_text" || t == "output_text" else { return nil }
            return item["text"] as? String
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCodexSystemPreamble(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("# AGENTS.md")
            || t.hasPrefix("<environment_context>")
            || t.hasPrefix("<permissions")
            || t.hasPrefix("<collaboration_mode>")
            || t.hasPrefix("<user_instructions>")
    }

    static func isClaudeSystemNoisePrompt(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        return t.hasPrefix("<command-name>")
            || t.hasPrefix("<command-message>")
            || t.hasPrefix("<command-args>")
            || t.hasPrefix("<local-command")
            || t.hasPrefix("<system-reminder>")
            || t.hasPrefix("<task-notification")
            || t.hasPrefix("<subagent")
            || t.hasPrefix("<teammate-message")
            || t.hasPrefix("<relay ")
            || t.hasPrefix("[Request interrupted")
    }

    // MARK: - Subagent Filtering (Authoritative across Antigravity, Codex, Claude)

    static func isAntigravitySubagent(
        parentConversationID: String?,
        nestingDepth: Int,
        agentName: String?,
        source: String?
    ) -> Bool {
        if let p = parentConversationID?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            return true
        }
        if nestingDepth != 0 {
            return true
        }
        if let a = agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            return true
        }
        if let s = source?.uppercased(), s.contains("SUBAGENT") {
            return true
        }
        return false
    }

    private static func isCodexSessionMetaSubagentPayload(_ payload: [String: Any]) -> Bool {
        if let srcDict = payload["source"] as? [String: Any], !srcDict.isEmpty {
            return true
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

    static func isCodexSubagent(
        dbSource: String?,
        attachedParentID: String?,
        agentNickname: String?,
        agentRole: String?,
        title: String?,
        rolloutHeadLines: [String] = []
    ) -> Bool {
        if let src = dbSource?.trimmingCharacters(in: .whitespacesAndNewlines), !src.isEmpty {
            let lower = src.lowercased()
            if lower.contains("subagent") || (src.hasPrefix("{") && lower.contains("thread_spawn")) {
                return true
            }
        }
        if let parent = attachedParentID?.trimmingCharacters(in: .whitespacesAndNewlines), !parent.isEmpty {
            return true
        }
        if let nick = agentNickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nick.isEmpty {
            return true
        }
        if let role = agentRole?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
            return true
        }
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines),
           t.caseInsensitiveCompare("Guardian review") == .orderedSame {
            return true
        }
        for line in rolloutHeadLines.prefix(6) {
            guard let obj = parseJSONObject(line),
                  (obj["type"] as? String) == "session_meta",
                  let payload = obj["payload"] as? [String: Any] else { continue }
            if isCodexSessionMetaSubagentPayload(payload) {
                return true
            }
        }
        return false
    }

    static func isClaudeSubagentTranscript(filename: String, headLines: [String]) -> Bool {
        let lowerName = URL(fileURLWithPath: filename).lastPathComponent.lowercased()
        if lowerName.hasPrefix("agent-") {
            return true
        }
        for line in headLines.prefix(12) {
            guard let obj = parseJSONObject(line) else { continue }
            if (obj["isSidechain"] as? Bool) == true {
                return true
            }
            if let agentID = obj["agentId"] as? String, !agentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let parentSid = obj["parentSessionId"] as? String, !parentSid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            let t = obj["type"] as? String ?? ""
            if t == "user" || t == "assistant" {
                return false
            }
        }
        return false
    }

    // MARK: - User Prompt Image Placeholder Stripping & Thumbnail Compression

    enum RawFeedImageSource: Equatable {
        case base64(mediaType: String, data: String)
        case filePath(mediaType: String?, path: String)
    }

    /// Strips raw client-injected image prompt wrappers (`[Image #1]`, `[Image: source: ...]`,
    /// `<image name=[Image #1] path="...">`, `</image>`, Codex clipboard file headers, `<system-reminder>`,
    /// and `<pasted_content ...>` tag shells) so bubbles display clean text alongside real images.
    static func cleanUserPromptImagePlaceholders(_ raw: String) -> String {
        var cleaned = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        // 1. Strip <system-reminder>...</system-reminder> blocks.
        cleaned = cleaned.replacingOccurrences(
            of: #"<system-reminder>[\s\S]*?</system-reminder>"#,
            with: "",
            options: .regularExpression
        )
        // 2. Unwrap <pasted_content ...>...</pasted_content> tag wrappers while keeping inner text.
        cleaned = cleaned.replacingOccurrences(
            of: #"</?pasted_content\b[^>]*>"#,
            with: "",
            options: .regularExpression
        )
        // 3. Strip Codex clipboard image file reference blocks:
        //    "# Files mentioned by the user:\n\n## codex-clipboard-...png: /var/folders/..."
        cleaned = cleaned.replacingOccurrences(
            of: #"(?:^|\n)#\s*Files mentioned by the user:\s*\n+(?:##\s+[^\n]*\.(?:png|jpe?g|webp|gif|heic)[^\n]*\n*)+"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        // 4. Strip <image ...> and </image> wrapper tags (Codex / Claude prompt markers).
        cleaned = cleaned.replacingOccurrences(
            of: #"<image\b[^>]*>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"</image>"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // 5. Strip [Image: source: /path/to/file] meta/prompt lines.
        cleaned = cleaned.replacingOccurrences(
            of: #"\[Image:\s*source:\s*[^\]]+\]"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // 6. Strip [Image #1], [Image #2], ... inline/leading placeholders plus trailing single space.
        cleaned = cleaned.replacingOccurrences(
            of: #"\[Image\s*#\d+\][ \t]*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // 7. Collapse excessive blank lines left behind by removed wrappers.
        cleaned = cleaned.replacingOccurrences(
            of: #"\n{3,}"#,
            with: "\n\n",
            options: .regularExpression
        )
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDataURLImageSource(_ dataURL: String) -> RawFeedImageSource? {
        guard dataURL.hasPrefix("data:image/"),
              let comma = dataURL.firstIndex(of: ",") else { return nil }
        let header = String(dataURL[..<comma]).lowercased()
        guard header.contains(";base64") else { return nil }
        let mime = header
            .replacingOccurrences(of: "data:", with: "")
            .components(separatedBy: ";")
            .first ?? "image/png"
        let b64 = String(dataURL[dataURL.index(after: comma)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !b64.isEmpty else { return nil }
        return .base64(mediaType: mime, data: b64)
    }

    private static func extractAntigravityMediaImageSources(_ rawMedia: Any?) -> [RawFeedImageSource] {
        guard let arr = rawMedia as? [[String: Any]] else { return [] }
        var out: [RawFeedImageSource] = []
        for entry in arr {
            let mime = (entry["mime_type"] as? String) ?? (entry["mimeType"] as? String) ?? ""
            guard mime.isEmpty || mime.lowercased().hasPrefix("image/") else { continue }
            if let uri = (entry["uri"] as? String) ?? (entry["path"] as? String), !uri.isEmpty {
                let path: String
                if uri.hasPrefix("file://"), let u = URL(string: uri) {
                    path = u.path
                } else {
                    path = uri
                }
                if path.hasPrefix("/") {
                    out.append(.filePath(mediaType: mime.isEmpty ? nil : mime, path: path))
                }
            }
        }
        return out
    }

    private static func extractCodexEventImageSources(_ payload: [String: Any]?) -> [RawFeedImageSource] {
        guard let payload else { return [] }
        var out: [RawFeedImageSource] = []
        if let imgs = payload["images"] as? [String] {
            for raw in imgs {
                if let src = parseDataURLImageSource(raw) {
                    out.append(src)
                } else if raw.hasPrefix("/") {
                    out.append(.filePath(mediaType: nil, path: raw))
                }
            }
        }
        if let locals = payload["local_images"] as? [String] {
            for p in locals where p.hasPrefix("/") {
                out.append(.filePath(mediaType: nil, path: p))
            }
        }
        return out
    }

    static func extractCodexUserContent(_ content: Any?) -> (text: String, imageSources: [RawFeedImageSource]) {
        if let str = content as? String {
            return (cleanUserPromptImagePlaceholders(str), [])
        }
        guard let arr = content as? [[String: Any]] else { return ("", []) }
        var textParts: [String] = []
        var images: [RawFeedImageSource] = []
        for item in arr {
            let t = item["type"] as? String ?? ""
            if t == "text" || t == "input_text" {
                if let raw = item["text"] as? String {
                    let clean = cleanUserPromptImagePlaceholders(raw)
                    if !clean.isEmpty {
                        textParts.append(clean)
                    }
                }
            } else if t == "input_image" || t == "image" {
                if let urlStr = (item["image_url"] as? String) ?? (item["url"] as? String) {
                    if let src = parseDataURLImageSource(urlStr) {
                        images.append(src)
                    } else if urlStr.hasPrefix("/") {
                        images.append(.filePath(mediaType: nil, path: urlStr))
                    }
                } else if let path = item["path"] as? String, path.hasPrefix("/") {
                    images.append(.filePath(mediaType: nil, path: path))
                }
            }
        }
        let combined = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (combined, images)
    }

    static func extractClaudeUserTurn(_ obj: [String: Any]) -> (text: String, imageSources: [RawFeedImageSource]) {
        guard let msg = obj["message"] as? [String: Any] else { return ("", []) }
        var rawParts: [String] = []
        var images: [RawFeedImageSource] = []
        if let str = msg["content"] as? String {
            rawParts.append(str)
        } else if let blocks = msg["content"] as? [[String: Any]] {
            for b in blocks {
                let bt = b["type"] as? String ?? ""
                if bt == "text", let txt = b["text"] as? String {
                    rawParts.append(txt)
                } else if bt == "image", let src = b["source"] as? [String: Any] {
                    let st = (src["type"] as? String ?? "").lowercased()
                    let mime = (src["media_type"] as? String) ?? "image/png"
                    if st == "base64", let b64 = src["data"] as? String, !b64.isEmpty {
                        images.append(.base64(mediaType: mime, data: b64))
                    } else if let path = (src["path"] as? String) ?? (src["file_path"] as? String), path.hasPrefix("/") {
                        images.append(.filePath(mediaType: mime, path: path))
                    }
                }
            }
        } else {
            return ("", [])
        }
        let cleaned = cleanUserPromptImagePlaceholders(rawParts.joined(separator: "\n"))
        return (cleaned, images)
    }

    private static func extractClaudeUserPrompt(_ obj: [String: Any]) -> String {
        extractClaudeUserTurn(obj).text
    }

    private static func attachCompressedImages(
        into items: inout [AgentFeedItem],
        sourcesByIndex: [Int: [RawFeedImageSource]],
        maxImagesPerItem: Int = 6,
        totalRawByteBudget: Int = 1_200_000
    ) {
        guard !sourcesByIndex.isEmpty else { return }
        var remainingBudget = totalRawByteBudget
        // Prioritize the most recent messages first so latest sent screenshots always render in full.
        for idx in sourcesByIndex.keys.sorted(by: >) {
            guard items.indices.contains(idx), remainingBudget > 4_096 else { continue }
            guard let sources = sourcesByIndex[idx], !sources.isEmpty else { continue }
            let itemID = items[idx].id
            var encoded: [AgentFeedImage] = []
            for (imgIdx, src) in sources.prefix(maxImagesPerItem).enumerated() {
                guard remainingBudget > 4_096 else { break }
                if let img = encodeFeedImage(source: src, id: "\(itemID)#img-\(imgIdx)", maxRawBytes: min(95_000, remainingBudget)) {
                    let estimatedRaw = (img.dataBase64.utf8.count * 3) / 4
                    remainingBudget -= estimatedRaw
                    encoded.append(img)
                }
            }
            if !encoded.isEmpty {
                items[idx].images = encoded
            }
        }
    }

    static func encodeFeedImage(
        source: RawFeedImageSource,
        id: String,
        maxDimension: Int = 768,
        quality: CGFloat = 0.72,
        maxRawBytes: Int = 95_000
    ) -> AgentFeedImage? {
        let rawData: Data
        switch source {
        case .base64(_, let b64):
            guard let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !d.isEmpty else { return nil }
            rawData = d
        case .filePath(_, let path):
            guard FileManager.default.fileExists(atPath: path),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.intValue,
                  size > 0, size <= 20 * 1024 * 1024,
                  let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
            rawData = d
        }

        guard let imgSource = CGImageSourceCreateWithData(rawData as CFData, nil) else { return nil }

        func renderJPEG(maxPixel: Int, compression: CGFloat) -> (data: Data, w: Int, h: Int)? {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imgSource, 0, options as CFDictionary) else {
                return nil
            }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            let props: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: compression
            ]
            CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return (out as Data, cgImage.width, cgImage.height)
        }

        var result = renderJPEG(maxPixel: maxDimension, compression: quality)
        if let r = result, r.data.count > maxRawBytes {
            if let smaller = renderJPEG(maxPixel: min(560, maxDimension), compression: min(0.58, quality)) {
                result = smaller
            }
        }
        guard let final = result, !final.data.isEmpty, final.data.count <= max(maxRawBytes * 2, 160_000) else {
            return nil
        }
        return AgentFeedImage(
            id: id,
            mediaType: "image/jpeg",
            dataBase64: final.data.base64EncodedString(),
            width: final.w,
            height: final.h
        )
    }

    private static func extractClaudeToolResultText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] {
            return arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private static func inferredClaudeContextWindow(model: String?) -> Int {
        let m = (model ?? "").lowercased()
        if m.contains("sonnet-5") || m.contains("opus-5") || m.contains("1m") {
            return 1_000_000
        }
        return 200_000
    }

    private static func summarizeToolArgs(_ raw: Any?) -> String? {
        guard let raw else { return nil }
        if let dict = raw as? [String: Any] {
            for key in ["CommandLine", "command", "Path", "file_path", "path", "query", "url", "pattern", "toolSummary", "description"] {
                if let val = dict[key] as? String, !val.isEmpty {
                    return clipText(val, maxChars: 160)
                }
            }
            if let data = try? JSONSerialization.data(withJSONObject: dict),
               let str = String(data: data, encoding: .utf8), str != "{}" {
                return clipText(str, maxChars: 160)
            }
            return nil
        }
        if let str = raw as? String, !str.isEmpty {
            return clipText(str, maxChars: 160)
        }
        return nil
    }

    private static func extractCodexThreadID(fromFilename name: String) -> String? {
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
        let stem = String(name.dropLast(6))
        // rollout-YYYY-MM-DDTHH-MM-SS-<36-char-uuid>
        guard stem.count >= 36 else { return nil }
        let candidate = String(stem.suffix(36))
        let parts = candidate.split(separator: "-")
        guard parts.count == 5,
              parts[0].count == 8, parts[1].count == 4, parts[2].count == 4, parts[3].count == 4, parts[4].count == 12 else {
            return nil
        }
        return candidate
    }

    // MARK: - Native Process / Writer-Lock Occupancy & Session Metadata Lookup

    static func isAntigravityDaemonAlive() -> Bool {
        let daemonDir = antigravityRoot.appendingPathComponent("daemon")
        guard let files = try? FileManager.default.contentsOfDirectory(at: daemonDir, includingPropertiesForKeys: nil) else {
            return false
        }
        for file in files where file.lastPathComponent.hasPrefix("hub_") && file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pidInt = obj["pid"] as? Int, pidInt > 1,
                  let port = obj["httpPort"] as? Int, port > 0,
                  let csrf = obj["csrfToken"] as? String, !csrf.isEmpty else { continue }
            if isProcessAliveNonZombie(pid_t(pidInt)) {
                return true
            }
        }
        return false
    }

    /// Resolves the official Antigravity `projectId` matching `workspacePath` from `conversation_summaries.db`
    /// so newly created conversations appear under the expected project group in the desktop sidebar.
    static func lookupAntigravityProjectID(workspacePath: String?) -> String? {
        guard let rawPath = expandUserPath(workspacePath), !rawPath.isEmpty else { return nil }
        let normalizedTarget = URL(fileURLWithPath: rawPath).standardizedFileURL.path.lowercased()
        let dbURL = antigravityRoot.appendingPathComponent("conversation_summaries.db")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)

        let sql = """
        SELECT workspace_uris, project_id
        FROM conversation_summaries
        WHERE COALESCE(project_id, '') <> ''
          AND project_id <> 'outside-of-project'
        ORDER BY last_modified_time DESC
        LIMIT 200;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let uris = sqliteText(stmt, 0)
            let projectID = sqliteText(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !projectID.isEmpty, projectID != "outside-of-project" else { continue }
            if let path = extractPrimaryWorkspacePath(fromURIs: uris) {
                let norm = URL(fileURLWithPath: path).standardizedFileURL.path.lowercased()
                if norm == normalizedTarget {
                    return projectID
                }
            }
        }
        return nil
    }

    static func lookupSessionMeta(provider: String, sessionID: String) -> SessionMetaLookup? {
        let p = provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch p {
        case "antigravity":
            let root = antigravityRoot
            if let row = querySingleAntigravityRowSQLite(dbURL: root.appendingPathComponent("conversation_summaries.db"), sessionID: sessionID) {
                let title = cleanSummaryText(row.title, maxChars: 64)
                return SessionMetaLookup(title: title, workspace: row.workspace, workspacePath: row.workspacePath)
            }
            let tr = root.appendingPathComponent("brain/\(sessionID)/.system_generated/logs/transcript.jsonl")
            guard FileManager.default.fileExists(atPath: tr.path) else { return nil }
            let tail = readTailInfoAntigravity(lines: readTailLines(of: tr, maxBytes: 128 * 1024))
            return SessionMetaLookup(title: cleanSummaryText(tail.fallbackTitle, maxChars: 64), workspace: nil, workspacePath: nil)
        case "codex":
            let indexTitles = readCodexSessionIndexTitles()
            let dbRow = querySingleCodexThreadSQLite(threadID: sessionID)
            var fallbackTitle = ""
            var rolloutCWD: String?
            if dbRow == nil || indexTitles[sessionID] == nil, let url = findCodexRollout(threadID: sessionID) {
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                let tail = inspectCodexRolloutSummary(url: url, mtime: mtime)
                fallbackTitle = tail.firstUserMessage
                rolloutCWD = tail.workspacePath
            }
            let cwd = dbRow?.cwd ?? rolloutCWD
            let title = cleanSummaryText(indexTitles[sessionID] ?? dbRow?.title ?? fallbackTitle, maxChars: 64)
            return SessionMetaLookup(
                title: title,
                workspace: cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
                workspacePath: cwd
            )
        case "claude":
            let live = inspectClaudeLiveSessions()[sessionID]
            if let url = findClaudeTranscript(sessionID: sessionID) {
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                let meta = inspectClaudeTranscriptSummary(url: url, mtime: mtime, isLive: live != nil)
                let cwd = meta.cwd ?? live?.cwd
                let title = cleanSummaryText(meta.title.isEmpty ? (live?.name ?? "") : meta.title, maxChars: 64)
                return SessionMetaLookup(
                    title: title,
                    workspace: cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
                    workspacePath: cwd
                )
            }
            if let live {
                return SessionMetaLookup(
                    title: cleanSummaryText(live.name ?? "", maxChars: 64),
                    workspace: live.cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
                    workspacePath: live.cwd
                )
            }
            return nil
        default:
            return nil
        }
    }

    private static func querySingleCodexThreadSQLite(threadID: String) -> CodexDBRow? {
        let dbURL = codexRoot.appendingPathComponent("state_5.sqlite")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)

        let fullSQL = """
        SELECT title, cwd, archived,
               COALESCE(source, ''),
               COALESCE(attached_thread_parent_id, ''),
               COALESCE(agent_nickname, ''),
               COALESCE(agent_role, '')
        FROM threads WHERE id = ? LIMIT 1;
        """
        var stmt: OpaquePointer?
        var hasExtendedColumns = true
        if sqlite3_prepare_v2(db, fullSQL, -1, &stmt, nil) != SQLITE_OK {
            hasExtendedColumns = false
            let fallbackSQL = "SELECT title, cwd, archived FROM threads WHERE id = ? LIMIT 1;"
            guard sqlite3_prepare_v2(db, fallbackSQL, -1, &stmt, nil) == SQLITE_OK else { return nil }
        }
        guard let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        _ = threadID.withCString { cstr in
            sqlite3_bind_text(stmt, 1, cstr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let title = sqliteText(stmt, 0)
        let cwd = sqliteText(stmt, 1)
        let archived = sqlite3_column_int(stmt, 2) != 0
        let source = hasExtendedColumns ? sqliteText(stmt, 3) : ""
        let attachedParent = hasExtendedColumns ? sqliteText(stmt, 4) : ""
        let nickname = hasExtendedColumns ? sqliteText(stmt, 5) : ""
        let role = hasExtendedColumns ? sqliteText(stmt, 6) : ""
        return CodexDBRow(
            title: title,
            cwd: cwd.isEmpty ? nil : cwd,
            archived: archived,
            source: source,
            attachedParentID: attachedParent.isEmpty ? nil : attachedParent,
            agentNickname: nickname.isEmpty ? nil : nickname,
            agentRole: role.isEmpty ? nil : role
        )
    }

    /// Returns `true` only when `pid` is running and is NOT a zombie (`SZOMB`).
    static func isProcessAliveNonZombie(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        var bsd = proc_bsdinfo()
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.stride))
        if got == Int32(MemoryLayout<proc_bsdinfo>.stride) {
            return bsd.pbi_status != UInt32(SZOMB)
        }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func executablePath(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var bsd = proc_bsdinfo()
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.stride))
        if got == Int32(MemoryLayout<proc_bsdinfo>.stride) {
            return pid_t(bsd.pbi_ppid)
        }
        // Fallback to sysctl KERN_PROC_PID so we can traverse through setuid-root `login` processes (e.g. zsh -> login -> iTermServer -> iTerm2).
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        if sysctl(&mib, UInt32(mib.count), &kp, &size, nil, 0) == 0 && size > 0 {
            return kp.kp_eproc.e_ppid
        }
        return nil
    }

    /// Walks the macOS process ancestry tree (pure Darwin `libproc` + `sysctl` across setuid `login`, zero subprocesses)
    /// to distinguish official Desktop Apps, background daemons, interactive terminal hosts (iTerm2/Terminal/Ghostty/IDE),
    /// and headless subagent/orphan processes.
    static func classifyProcessHost(
        pid: pid_t,
        explicitEntrypoint: String?,
        kind: String?
    ) -> (kind: AgentOccupancyKind, hostApp: String) {
        let ep = (explicitEntrypoint ?? "").lowercased()
        let kd = (kind ?? "").lowercased()

        if ep.contains("claude-desktop") {
            return (.desktopWindow, "Claude Desktop")
        }

        var hasControllingTTY = false
        var firstProcessName = "进程"
        var cur = pid
        var visited = Set<pid_t>()

        for depth in 0..<14 {
            guard cur > 1, visited.insert(cur).inserted else { break }
            var bsd = proc_bsdinfo()
            let got = proc_pidinfo(cur, PROC_PIDTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdinfo>.stride))
            if depth == 0 && got == Int32(MemoryLayout<proc_bsdinfo>.stride) {
                if bsd.e_tdev != UInt32(bitPattern: -1) && bsd.e_tdev != 0 {
                    hasControllingTTY = true
                }
            }

            let path = executablePath(of: cur) ?? ""
            let lowerPath = path.lowercased()
            let base = URL(fileURLWithPath: path).lastPathComponent
            if depth == 0 && !base.isEmpty {
                firstProcessName = base
            }

            // 1. Official Desktop apps
            if lowerPath.contains("/claude.app/") {
                return (.desktopWindow, "Claude Desktop")
            }
            if lowerPath.contains("/chatgpt.app/") || lowerPath.contains("/codex.app/") {
                return (.desktopBackground, "Codex Desktop")
            }

            // 2. Managed daemons / Claude --bg daemon
            if lowerPath.contains("/app-server-daemon/") {
                return (.backgroundDaemon, "Codex App Server")
            }
            if kd == "bg" || lowerPath.contains("bg-pty-host") {
                return (.backgroundDaemon, "Claude 后台")
            }

            // 3. Well-known interactive terminal emulators & IDE integrated terminals
            if let terminalName = matchTerminalHostName(path: lowerPath, base: base) {
                return (.terminalCLI, terminalName)
            }

            guard let next = parentPID(of: cur), next != cur, next > 1 else { break }
            cur = next
        }

        if kd == "bg" {
            return (.backgroundDaemon, "Claude 后台")
        }
        if hasControllingTTY {
            return (.terminalCLI, "终端 CLI")
        }
        return (.subagentOrOrphan, firstProcessName)
    }

    private static func matchTerminalHostName(path lowerPath: String, base: String) -> String? {
        if lowerPath.contains("iterm.app") || lowerPath.contains("iterm2") || lowerPath.contains("itermserver") {
            return "iTerm2"
        }
        if lowerPath.contains("/terminal.app/") {
            return "Terminal"
        }
        if lowerPath.contains("ghostty.app") || base.lowercased() == "ghostty" {
            return "Ghostty"
        }
        if lowerPath.contains("wezterm.app") || base.lowercased().hasPrefix("wezterm") {
            return "WezTerm"
        }
        if lowerPath.contains("kitty.app") || base.lowercased() == "kitty" {
            return "Kitty"
        }
        if lowerPath.contains("alacritty.app") || base.lowercased() == "alacritty" {
            return "Alacritty"
        }
        if lowerPath.contains("warp.app") {
            return "Warp"
        }
        if lowerPath.contains("hyper.app") {
            return "Hyper"
        }
        if lowerPath.contains("cursor.app") {
            return "Cursor 终端"
        }
        if lowerPath.contains("visual studio code.app") || lowerPath.contains("code - insiders.app") {
            return "VS Code 终端"
        }
        if lowerPath.contains("antigravity.app") {
            return "Antigravity 终端"
        }
        if lowerPath.contains("xcode") && lowerPath.contains(".app/") {
            return "Xcode 终端"
        }
        if base.lowercased() == "tmux" || base.lowercased() == "screen" {
            return base
        }
        return nil
    }

    /// Non-blocking `flock(LOCK_EX | LOCK_NB)` check against Codex's official `~/.codex/thread-writer-locks/<id>.lock`.
    static func isCodexLockFileActivelyFlocked(threadID: String) -> Bool {
        let lockPath = codexRoot.appendingPathComponent("thread-writer-locks/\(threadID).lock").path
        let fd = Darwin.open(lockPath, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if sharkodeBsdFlock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = sharkodeBsdFlock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    /// Single-pass Darwin `libproc` FD inspection of every live `codex` process on the Mac,
    /// returning authoritative writer-lock ownership per `threadID` (zero subprocesses, ~1-2ms).
    static func inspectCodexThreadLocks() -> [String: CodexLockHolder] {
        let estCount = proc_listallpids(nil, 0)
        let cap = max(Int(estCount) + 128, 2048)
        var pids = [pid_t](repeating: 0, count: cap)
        let actualCount = Int(proc_listallpids(&pids, Int32(cap * MemoryLayout<pid_t>.stride)))
        guard actualCount > 0 else { return [:] }

        var result: [String: CodexLockHolder] = [:]
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for i in 0..<min(actualCount, cap) {
            let pid = pids[i]
            guard pid > 1 else { continue }
            let len = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            guard len > 0 else { continue }
            let exePath = String(cString: pathBuf)
            let lowerExe = exePath.lowercased()
            guard lowerExe.hasSuffix("/codex") else { continue }
            guard isProcessAliveNonZombie(pid) else { continue }

            let fdBufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBufSize > 0 else { continue }
            let fdCap = Int(fdBufSize) / MemoryLayout<proc_fdinfo>.stride
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: fdCap)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, fdBufSize)
            let fdCount = Int(got) / MemoryLayout<proc_fdinfo>.stride
            guard fdCount > 0 else { continue }

            var heldThreads: [(id: String, fromLockFile: Bool)] = []
            for j in 0..<fdCount where fds[j].proc_fdtype == PROX_FDTYPE_VNODE {
                var vinfo = vnode_fdinfowithpath()
                let vsz = proc_pidfdinfo(
                    pid,
                    fds[j].proc_fd,
                    PROC_PIDFDVNODEPATHINFO,
                    &vinfo,
                    Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
                )
                guard vsz > 0 else { continue }
                let vpath = withUnsafePointer(to: &vinfo.pvip.vip_path) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if vpath.contains("/thread-writer-locks/"), vpath.hasSuffix(".lock") {
                    let name = URL(fileURLWithPath: vpath).lastPathComponent
                    if !name.hasPrefix(".") {
                        let tid = String(name.dropLast(5))
                        if tid.count == 36 {
                            heldThreads.append((tid, true))
                        }
                    }
                } else if vpath.contains("/rollout-"), vpath.hasSuffix(".jsonl") {
                    let name = URL(fileURLWithPath: vpath).lastPathComponent
                    if let tid = extractCodexThreadID(fromFilename: name) {
                        heldThreads.append((tid, false))
                    }
                }
            }
            guard !heldThreads.isEmpty else { continue }

            let classified = classifyProcessHost(pid: pid, explicitEntrypoint: nil, kind: nil)
            for item in heldThreads {
                let locked = item.fromLockFile || isCodexLockFileActivelyFlocked(threadID: item.id)
                let holder = CodexLockHolder(
                    threadID: item.id,
                    pid: pid,
                    kind: classified.kind,
                    hostApp: classified.hostApp,
                    lockedByFlock: locked
                )
                // Prefer confirmed desktop / flock holders over passive rollout readers.
                if let existing = result[item.id] {
                    if !existing.lockedByFlock && holder.lockedByFlock {
                        result[item.id] = holder
                    } else if existing.kind != .desktopBackground && holder.kind == .desktopBackground {
                        result[item.id] = holder
                    }
                } else {
                    result[item.id] = holder
                }
            }
        }
        return result
    }

    static func inspectSingleCodexThreadLock(threadID: String) -> CodexLockHolder? {
        let all = inspectCodexThreadLocks()
        if let hit = all[threadID] {
            return hit
        }
        if isCodexLockFileActivelyFlocked(threadID: threadID) {
            return CodexLockHolder(
                threadID: threadID,
                pid: 0,
                kind: .subagentOrOrphan,
                hostApp: "Codex 进程",
                lockedByFlock: true
            )
        }
        return nil
    }

    private static func buildAntigravityOccupancy(
        providerName: String,
        workspacePath: String?,
        bound: OpenDesktopWindow?,
        daemonAlive: Bool
    ) -> AgentOccupancyInfo {
        if let bound {
            return AgentOccupancyInfo(
                kind: .desktopWindow,
                hostApp: providerName,
                pid: bound.pid,
                cwd: workspacePath,
                writable: true
            )
        }
        if daemonAlive {
            return AgentOccupancyInfo(
                kind: .free,
                hostApp: "\(providerName) 本地服务",
                pid: nil,
                cwd: workspacePath,
                writable: true
            )
        }
        return AgentOccupancyInfo(
            kind: .free,
            hostApp: providerName,
            pid: nil,
            cwd: workspacePath,
            writable: false,
            readOnlyReason: "未检测到运行中的 \(providerName) 后台服务，请先在 Mac 上打开客户端。"
        )
    }

    private static func buildCodexOccupancy(
        lockHolder: CodexLockHolder?,
        bound: OpenDesktopWindow?,
        cwd: String?,
        hasCodexWindows: Bool
    ) -> AgentOccupancyInfo {
        if let holder = lockHolder {
            switch holder.kind {
            case .desktopBackground, .desktopWindow:
                if bound != nil || hasCodexWindows {
                    return AgentOccupancyInfo(
                        kind: .desktopBackground,
                        hostApp: "Codex Desktop",
                        pid: holder.pid > 0 ? holder.pid : bound?.pid,
                        cwd: cwd,
                        writable: true
                    )
                }
                return AgentOccupancyInfo(
                    kind: .desktopBackground,
                    hostApp: "Codex Desktop",
                    pid: holder.pid > 0 ? holder.pid : nil,
                    cwd: cwd,
                    writable: false,
                    readOnlyReason: "该会话正被 Codex 桌面端进程（PID \(holder.pid)）持有写锁，但当前未找到可投递的桌面窗口，请在 Mac 上打开 Codex 窗口后重试。"
                )
            case .terminalCLI:
                return AgentOccupancyInfo(
                    kind: .terminalCLI,
                    hostApp: holder.hostApp,
                    pid: holder.pid > 0 ? holder.pid : nil,
                    cwd: cwd,
                    writable: false,
                    readOnlyReason: "该 Codex 会话正由 \(holder.hostApp)（PID \(holder.pid)）中的 CLI 持有写锁。请在终端执行 /exit 释放后远程续聊，或基于同目录新建会话。"
                )
            case .backgroundDaemon:
                return AgentOccupancyInfo(
                    kind: .backgroundDaemon,
                    hostApp: holder.hostApp,
                    pid: holder.pid > 0 ? holder.pid : nil,
                    cwd: cwd,
                    writable: true
                )
            case .subagentOrOrphan, .free:
                return AgentOccupancyInfo(
                    kind: .subagentOrOrphan,
                    hostApp: holder.hostApp,
                    pid: holder.pid > 0 ? holder.pid : nil,
                    cwd: cwd,
                    writable: false,
                    readOnlyReason: "该 Codex 会话正由本机进程 \(holder.hostApp)\(holder.pid > 0 ? "（PID \(holder.pid)）" : "") 持有写锁，为防止锁冲突暂为只读。"
                )
            }
        }
        if let bound {
            return AgentOccupancyInfo(
                kind: .desktopWindow,
                hostApp: "Codex Desktop",
                pid: bound.pid,
                cwd: cwd,
                writable: true
            )
        }
        return AgentOccupancyInfo(kind: .free, hostApp: nil, pid: nil, cwd: cwd, writable: true)
    }

    private static func buildClaudeOccupancy(
        live: LiveClaudeSession?,
        bound: OpenDesktopWindow?,
        cwd: String?
    ) -> AgentOccupancyInfo {
        if let live {
            switch live.occupancyKind {
            case .desktopWindow, .desktopBackground:
                if bound != nil {
                    return AgentOccupancyInfo(
                        kind: .desktopWindow,
                        hostApp: "Claude Desktop",
                        pid: live.pid,
                        cwd: cwd ?? live.cwd,
                        writable: true
                    )
                }
                return AgentOccupancyInfo(
                    kind: .desktopBackground,
                    hostApp: "Claude Desktop",
                    pid: live.pid,
                    cwd: cwd ?? live.cwd,
                    writable: false,
                    readOnlyReason: "该会话由 Claude Desktop（PID \(live.pid)）持有，但当前未能唯一匹配到目标桌面窗口。请在桌面端切至该会话窗口，或一键复制分支续聊。"
                )
            case .terminalCLI:
                return AgentOccupancyInfo(
                    kind: .terminalCLI,
                    hostApp: live.hostApp,
                    pid: live.pid,
                    cwd: cwd ?? live.cwd,
                    writable: false,
                    readOnlyReason: "正由 \(live.hostApp)（PID \(live.pid)）中的 Claude CLI 占用。为防止官方会话文件分叉，暂为只读；可在该终端继续，或一键复制分支/同目录新建会话。"
                )
            case .backgroundDaemon:
                return AgentOccupancyInfo(
                    kind: .backgroundDaemon,
                    hostApp: "Claude 后台",
                    pid: live.pid,
                    cwd: cwd ?? live.cwd,
                    writable: true,
                    jobID: live.jobID
                )
            case .subagentOrOrphan, .free:
                return AgentOccupancyInfo(
                    kind: .subagentOrOrphan,
                    hostApp: live.hostApp,
                    pid: live.pid,
                    cwd: cwd ?? live.cwd,
                    writable: false,
                    readOnlyReason: "正由后台子进程 \(live.hostApp)（PID \(live.pid)）占用，暂为只读以防止官方会话分叉；可一键复制分支续聊。"
                )
            }
        }
        if let bound {
            return AgentOccupancyInfo(
                kind: .desktopWindow,
                hostApp: "Claude Desktop",
                pid: bound.pid,
                cwd: cwd,
                writable: true
            )
        }
        return AgentOccupancyInfo(kind: .free, hostApp: nil, pid: nil, cwd: cwd, writable: true)
    }

    // MARK: - Multi-Window Precision Scoring Matcher (Zero Cross-Window Misrouting)

    /// Scores open desktop windows for a given session using title, truncated title prefix, AX active tab hints,
    /// AX document path, workspace directory, token overlap, and window recency/Z-order.
    /// Guarantees accurate disambiguation across 2..5 concurrent windows of the same client and prevents
    /// misrouting cold/historical sessions onto an unrelated active window.
    static func matchWindow(
        provider: String,
        sessionID: String? = nil,
        title: String,
        workspace: String?,
        workspacePath: String? = nil,
        hintWindowID: String? = nil,
        candidates rawCandidates: [OpenDesktopWindow],
        allowUniqueAppFallback: Bool = false,
        allowDeepLinkPrimaryFallback: Bool = false
    ) -> OpenDesktopWindow? {
        let candidates = rawCandidates.filter { $0.appKey == provider }
        guard !candidates.isEmpty else { return nil }

        let normSessionTitle = normalizeMatchText(title)
        let normWorkspace = normalizeMatchText(workspace ?? workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "")
        let normWorkspacePath = workspacePath
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path.lowercased() } ?? ""
        let sidLower = (sessionID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sidPrefix = sidLower.count >= 8 ? String(sidLower.prefix(8)) : ""
        let titleTokens = significantTokens(normSessionTitle)

        struct ScoredWindow {
            let window: OpenDesktopWindow
            let semanticScore: Int
            let hasTitleOrTabMatch: Bool
            let tieBreaker: Int
            var total: Int { semanticScore + tieBreaker }
        }

        var scored: [ScoredWindow] = []
        scored.reserveCapacity(candidates.count)

        for win in candidates {
            let cleanedWinTitle = stripAppDecorations(win.title, provider: provider)
            let normWinTitle = normalizeMatchText(cleanedWinTitle)
            let normWinRaw = normalizeMatchText(win.title)
            let normHints = win.activeTabHints.map { normalizeMatchText(stripAppDecorations($0, provider: provider)) }.filter { !$0.isEmpty }
            let normDocPath = win.documentPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path.lowercased() } ?? ""
            let normWinWorkspace = normalizeMatchText(win.workspaceHint ?? "")

            var semantic = 0
            var titleOrTabHit = false

            // 1. Direct session ID hit (strongest signal)
            if !sidPrefix.isEmpty {
                if (!sidLower.isEmpty && (normWinRaw.contains(sidLower) || normHints.contains { $0.contains(sidLower) }))
                    || normWinRaw.contains(sidPrefix)
                    || normHints.contains(where: { $0.contains(sidPrefix) }) {
                    semantic += 1000
                    titleOrTabHit = true
                }
            }

            // 2. Window title vs session title (exact, prefix/truncated, containment)
            if normSessionTitle.count >= 2 && !normWinTitle.isEmpty {
                if normWinTitle == normSessionTitle {
                    semantic += 500
                    titleOrTabHit = true
                } else if titlesMatchWithTruncation(shown: normWinTitle, target: normSessionTitle)
                            || titlesMatchWithTruncation(shown: normSessionTitle, target: normWinTitle) {
                    let overlap = min(normWinTitle.count, normSessionTitle.count)
                    semantic += 340 + min(80, overlap * 2)
                    titleOrTabHit = true
                } else if normWinTitle.count >= 4 && normSessionTitle.contains(normWinTitle) {
                    semantic += 280 + min(60, normWinTitle.count * 2)
                    titleOrTabHit = true
                } else if normSessionTitle.count >= 4 && normWinTitle.contains(normSessionTitle) {
                    semantic += 310 + min(60, normSessionTitle.count * 2)
                    titleOrTabHit = true
                }
            }

            // 3. AX active tab / heading hints
            if normSessionTitle.count >= 2 && !normHints.isEmpty {
                var bestHint = 0
                for h in normHints {
                    if h == normSessionTitle {
                        bestHint = max(bestHint, 420)
                    } else if titlesMatchWithTruncation(shown: h, target: normSessionTitle)
                                || titlesMatchWithTruncation(shown: normSessionTitle, target: h) {
                        bestHint = max(bestHint, 300)
                    } else if (h.count >= 4 && normSessionTitle.contains(h))
                                || (normSessionTitle.count >= 4 && h.contains(normSessionTitle)) {
                        bestHint = max(bestHint, 240)
                    }
                }
                if bestHint > 0 {
                    semantic += bestHint
                    titleOrTabHit = true
                }
            }

            // 4. AX document path exact/prefix match against workspacePath
            if !normWorkspacePath.isEmpty && !normDocPath.isEmpty {
                if normDocPath == normWorkspacePath {
                    semantic += 260
                } else if normDocPath.hasPrefix(normWorkspacePath + "/") || normWorkspacePath.hasPrefix(normDocPath + "/") {
                    semantic += 190
                }
            }

            // 5. Workspace folder name match
            if normWorkspace.count >= 2 {
                if normWinWorkspace == normWorkspace {
                    semantic += 180
                } else if containsWholeTokenOrSegment(normWinTitle, needle: normWorkspace)
                            || containsWholeTokenOrSegment(normWinRaw, needle: normWorkspace) {
                    semantic += 160
                } else if normHints.contains(where: { containsWholeTokenOrSegment($0, needle: normWorkspace) }) {
                    semantic += 130
                }
            }

            // 6. Multi-token overlap for partially rewritten titles (e.g. IDE prefixes or file tabs)
            if !titleOrTabHit && titleTokens.count >= 2 {
                let winTokens = significantTokens(normWinTitle + " " + normHints.joined(separator: " "))
                let hits = titleTokens.intersection(winTokens)
                if hits.count >= 2 {
                    let ratio = Double(hits.count) / Double(titleTokens.count)
                    semantic += Int((60.0 + 90.0 * ratio).rounded())
                    titleOrTabHit = true
                }
            }

            // Tie-breaker: recency, main/on-screen status, area, and hint affinity (only boosts when semantically plausible)
            var tie = 0
            if win.isMain { tie += 18 }
            if win.isOnScreen && !win.isMinimized { tie += 14 }
            if win.isFrontmost { tie += 12 }
            if win.zOrder < 20 { tie += max(0, 12 - win.zOrder) }
            if win.width * win.height >= 900 * 600 { tie += 6 }
            if let hintWindowID, !hintWindowID.isEmpty, win.id == hintWindowID {
                tie += semantic > 0 ? 28 : 4
            }

            scored.append(ScoredWindow(
                window: win,
                semanticScore: semantic,
                hasTitleOrTabMatch: titleOrTabHit,
                tieBreaker: tie
            ))
        }

        scored.sort { lhs, rhs in
            if lhs.semanticScore != rhs.semanticScore { return lhs.semanticScore > rhs.semanticScore }
            if lhs.tieBreaker != rhs.tieBreaker { return lhs.tieBreaker > rhs.tieBreaker }
            return lhs.window.zOrder < rhs.window.zOrder
        }

        guard let best = scored.first else { return nil }

        // Single open window case:
        // Accept immediately when semantically matched; otherwise only accept if fallback is explicitly allowed
        // OR the window title is generic (empty / plain app name) and caller allowed unique fallback.
        if scored.count == 1 {
            if best.semanticScore >= 60 { return best.window }
            let cleanedBest = normalizeMatchText(stripAppDecorations(best.window.title, provider: provider))
            if allowDeepLinkPrimaryFallback { return best.window }
            if allowUniqueAppFallback && (cleanedBest.isEmpty || normSessionTitle.isEmpty) {
                return best.window
            }
            if allowUniqueAppFallback { return best.window }
            return nil
        }

        // Multi-window case (2..N windows of the same provider):
        let second = scored[1]
        if best.semanticScore >= 120 {
            if best.semanticScore - second.semanticScore >= 30 {
                return best.window
            }
            // Close tie between 2 windows (e.g. same workspace open in 2 windows):
            // 1) If one of the top-scoring tied windows matches the previously bound `hintWindowID`, keep it stable.
            if let hintWindowID, !hintWindowID.isEmpty,
               let hinted = scored.first(where: { $0.window.id == hintWindowID && best.semanticScore - $0.semanticScore < 30 }) {
                return hinted.window
            }
            // 2) If title/tab specifically matched (not just generic workspace), pick the higher-ranked active window.
            if best.hasTitleOrTabMatch && best.total > second.total {
                return best.window
            }
            // 3) For Codex deep-link capable routing, we can safely route to the most active matching workspace window.
            if allowDeepLinkPrimaryFallback {
                return best.window
            }
            // Otherwise refuse to guess across indistinguishable windows -> prevent cross-window misrouting.
            return nil
        }

        // No semantic hit across multiple windows: only allow deep-link primary fallback (Codex `codex://threads/<sid>`).
        if allowDeepLinkPrimaryFallback {
            return scored.max(by: { lhs, rhs in
                if lhs.tieBreaker != rhs.tieBreaker { return lhs.tieBreaker < rhs.tieBreaker }
                return lhs.window.zOrder > rhs.window.zOrder
            })?.window
        }
        return nil
    }

    private static func stripAppDecorations(_ raw: String, provider: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let suffixes: [String]
        switch provider {
        case "antigravity":
            suffixes = [" — Antigravity", " - Antigravity", " | Antigravity", "Antigravity"]
        case "codex":
            suffixes = [" — Codex", " - Codex", " | Codex", " — ChatGPT", " - ChatGPT", "Codex", "ChatGPT"]
        case "claude":
            suffixes = [" — Claude", " - Claude", " | Claude", "Claude"]
        default:
            suffixes = []
        }
        for s in suffixes {
            if text.caseInsensitiveCompare(s) == .orderedSame {
                return ""
            }
            if text.lowercased().hasSuffix(s.lowercased()) {
                text = String(text.dropLast(s.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if text.lowercased().hasPrefix(s.lowercased() + " ")
                || text.lowercased().hasPrefix(s.lowercased() + " —")
                || text.lowercased().hasPrefix(s.lowercased() + " -") {
                text = String(text.dropFirst(s.count)).trimmingCharacters(in: CharacterSet(charactersIn: " -—|"))
            }
        }
        return text
    }

    private static func normalizeMatchText(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("…") { s.removeLast() }
        while s.hasSuffix("...") { s = String(s.dropLast(3)) }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func titlesMatchWithTruncation(shown: String, target: String) -> Bool {
        guard shown.count >= 4, target.count >= 4 else { return false }
        return target.hasPrefix(shown)
    }

    private static func containsWholeTokenOrSegment(_ haystack: String, needle: String) -> Bool {
        guard !haystack.isEmpty, needle.count >= 2 else { return false }
        if haystack == needle { return true }
        let separators = CharacterSet(charactersIn: " -—/|\\:[]()（）【】·,.;")
        let parts = haystack.components(separatedBy: separators).filter { !$0.isEmpty }
        if parts.contains(needle) { return true }
        return needle.count >= 4 && haystack.contains(needle)
    }

    private static func significantTokens(_ normalized: String) -> Set<String> {
        let separators = CharacterSet.alphanumerics.inverted
        let stopWords: Set<String> = ["the", "and", "for", "with", "from", "this", "that", "app", "new", "chat", "session", "会话", "未命名"]
        let raw = normalized.components(separatedBy: separators)
        var out = Set<String>()
        for tok in raw where tok.count >= 2 && !stopWords.contains(tok) {
            out.insert(tok)
        }
        return out
    }

    static func cleanSummaryText(_ raw: String, maxChars: Int) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        text = text.replacingOccurrences(of: #"```[A-Za-z0-9_+\-\.]*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\(([^)]+)\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?m)^\s*#{1,6}\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?m)^\s*>\s?"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?m)^\s*[-*+]\s+\[[ xX]\]\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?m)^\s*[-*+]\s+"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\*\*\*([^*]+)\*\*\*"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\*\*([^*]+)\*\*"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"__([^_]+)__"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"~~([^~]+)~~"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return clipText(collapsed, maxChars: maxChars)
    }

    private static func clipText(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(max(1, maxChars - 1))) + "…"
    }
}
