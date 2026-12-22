import AppKit
import CFNetwork
import Darwin
import Foundation
import Network
import OSLog

/// Lightweight desktop bridge so AgentHubController can drive live desktop windows without tight coupling to MacDesktop.
@MainActor
protocol AgentHubDesktopBridge: AnyObject {
    func openAgentWindowsSnapshot(fresh: Bool) async -> [AgentHubReader.OpenDesktopWindow]
    func executeWatchAction(window: String, action: String, text: String?) async throws
    func sendStopEscape(window: String) async throws
}

extension AgentHubDesktopBridge {
    func openAgentWindowsSnapshot() async -> [AgentHubReader.OpenDesktopWindow] {
        await openAgentWindowsSnapshot(fresh: false)
    }
}

/// Official-source, occupancy-aware write/approval/stop controller for Sharkode's no-video Agent Hub (v2).
///
/// Core architectural invariant ("Single Source of Truth"):
/// - Never maintains isolated shadow session stores. Every created or continued message lands directly
///   in the official desktop client's own backend/store so opening the desktop App shows the exact conversation
///   inside the right project list.
/// - Occupancy-based split routing:
///   1. Antigravity:
///      - Active matching desktop window -> silent GUI delivery (with automatic fallback to official RPC);
///      - Closed / historical session -> official `language_server` Connect RPC (`LoadTrajectory` +
///        `SendUserCascadeMessage`) and `CancelCascadeInvocation` for stop.
///      - New session -> `CreateConversation` with matched `projectId` from `conversation_summaries.db`.
///   2. Codex:
///      - Physical writer-lock check on `~/.codex/thread-writer-locks/<id>.lock` (`flock` + Darwin `libproc` FD owner):
///        * Held by Codex Desktop -> deep-link `codex://threads/<sid>` (`activates=false`) + precision desktop GUI delivery;
///        * Held by terminal CLI -> fork/lock-safe rejection with clear host/PID guidance (`/exit` to release);
///        * Idle / brand-new -> official `codex app-server` Unix-Socket WebSocket daemon (`thread/start` or
///          `thread/resume` + `turn/start` with `thread_unload_delay_secs: 0` + auto `thread/unsubscribe` on finish),
///          producing `source = "vscode"` threads that natively appear in Codex Desktop's project list (with `codex exec` fallback).
///   3. Claude:
///      - Strict fork-prevention guard: never spawns a second `claude --resume` against a session held by a live terminal/desktop process.
///      - New / idle resume / fork (`--fork-session`): prefers `claude --bg` so transcripts carry `entrypoint: "cli"` +
///        `custom-title` and appear immediately in Claude Desktop's project sidebar (avoiding `-p`'s hidden `sdk-cli` filter).
///      - Auto-release lock on turn completion (matching Codex `app-server`'s `thread/unsubscribe`): once the current turn
///        reaches explicit end (`end_turn`/`turn_duration`/`stop_hook_summary`) and `status == "idle"`, Sharkode automatically
///        calls `claude stop <jobId>` to release `~/.claude/sessions/<pid>.json`, immediately clearing Claude Desktop's
///        "running in your terminal" lock banner while preserving the transcript in Desktop's project list.
///      - Any legacy idle `claude --bg` daemon session is also cleanly stopped via `claude stop <jobId>` before same-ID resume (zero fork).
/// - Strict submissionID idempotency protects 5G weak-network retries from executing prompts twice.
@MainActor
final class AgentHubController {
    private let log = Logger(subsystem: "org.example.community.host", category: "AgentHub")

    private struct ActiveBackgroundRun {
        let key: String
        let provider: String
        let sessionID: String
        let process: Process
        let startedAt: Date
    }

    private struct ActiveCodexAppTurn {
        let key: String
        let threadID: String
        var turnID: String?
        let client: CodexAppServerClient
        let task: Task<Void, Never>
    }

    private struct ActiveClaudeBgJob {
        let key: String
        let sessionID: String
        let jobID: String
        let binary: String
        let startedAt: Date
        let baselineOffset: UInt64
    }

    private var receipts: [UUID: AgentActionReceipt] = [:]
    private var receiptOrder: [UUID] = []
    private var activeRuns: [String: ActiveBackgroundRun] = [:]
    private var activeCodexAppTurns: [String: ActiveCodexAppTurn] = [:]
    private var activeClaudeBgJobs: [String: ActiveClaudeBgJob] = [:]
    private var stoppingClaudeBgJobs = Set<String>()
    private var pendingQueues: [String: [AgentSendRequest]] = [:]
    private weak var lastDesktopBridge: AgentHubDesktopBridge?

    fileprivate nonisolated static var realHome: String {
        let user = NSUserName()
        if !user.isEmpty, FileManager.default.fileExists(atPath: "/Users/\(user)") {
            return "/Users/\(user)"
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    // MARK: - Public Entry Points

    func send(_ request: AgentSendRequest, desktop: AgentHubDesktopBridge?) async throws -> AgentActionReceipt {
        if let desktop { lastDesktopBridge = desktop }
        if let existing = receipts[request.submissionID] {
            return AgentActionReceipt(
                submissionID: existing.submissionID,
                ok: existing.ok,
                route: "idempotent_replay",
                sessionID: existing.sessionID,
                queued: existing.queued,
                note: existing.note
            )
        }

        let cleanText = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else {
            throw LinkError("发送内容不能为空。")
        }
        let provider = request.provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let receipt: AgentActionReceipt
        switch provider {
        case "antigravity":
            receipt = try await sendAntigravity(request, text: cleanText, desktop: desktop)
        case "codex":
            receipt = try await sendCodex(request, text: cleanText, desktop: desktop)
        case "claude":
            receipt = try await sendClaude(request, text: cleanText, desktop: desktop)
        default:
            throw LinkError("暂不支持向该平台发送消息：\(request.provider)")
        }

        recordReceipt(receipt)
        log.info("agent_hub_send provider=\(provider, privacy: .public) route=\(receipt.route, privacy: .public) session=\(receipt.sessionID ?? "new", privacy: .public) queued=\(receipt.queued)")
        return receipt
    }

    func control(_ request: AgentControlRequest, desktop: AgentHubDesktopBridge?) async throws -> AgentActionReceipt {
        if let desktop { lastDesktopBridge = desktop }
        if let existing = receipts[request.submissionID] {
            return AgentActionReceipt(
                submissionID: existing.submissionID,
                ok: existing.ok,
                route: "idempotent_replay",
                sessionID: existing.sessionID,
                queued: false,
                note: existing.note
            )
        }

        let provider = request.provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let action = request.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = "\(provider):\(request.sessionID)"
        let receipt: AgentActionReceipt

        switch action {
        case "approve", "deny":
            guard let desktop else { throw LinkError("当前宿主机不支持桌面审批操作。") }
            guard let winID = await resolveBoundWindowID(
                provider: provider,
                sessionID: request.sessionID,
                titleHint: nil,
                workspacePathHint: nil,
                windowHint: request.boundWindowID,
                allowUniqueFallback: true,
                allowDeepLinkFallback: provider == "codex",
                desktop: desktop
            ) else {
                throw LinkError("未找到对应的活跃桌面窗口，无法执行远程审批。")
            }
            try await desktop.executeWatchAction(window: winID, action: action, text: nil)
            receipt = AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "desktop_gui",
                sessionID: request.sessionID,
                queued: false,
                note: action == "approve" ? "已批准本次操作。" : "已拒绝本次操作。"
            )

        case "stop":
            if let run = activeRuns[key], run.process.isRunning {
                pendingQueues.removeValue(forKey: key)
                terminateProcessGracefully(run.process)
                activeRuns.removeValue(forKey: key)
                receipt = AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "\(provider)_native_cli",
                    sessionID: request.sessionID,
                    queued: false,
                    note: "已中断正在运行的同源会话轮次。"
                )
            } else if provider == "codex", let activeTurn = activeCodexAppTurns.removeValue(forKey: key) {
                pendingQueues.removeValue(forKey: key)
                activeTurn.task.cancel()
                if let tid = activeTurn.turnID, !tid.isEmpty {
                    await CodexAppServerClient.interruptBestEffort(threadID: activeTurn.threadID, turnID: tid)
                }
                await CodexAppServerClient.unsubscribeBestEffort(threadID: activeTurn.threadID)
                receipt = AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "codex_app_server",
                    sessionID: request.sessionID,
                    queued: false,
                    note: "已通过 Codex 官方服务中断当前轮次并释放线程锁。"
                )
            } else if provider == "antigravity",
                      let daemon = Self.discoverAntigravityDaemon() {
                try await Self.cancelAntigravityCascade(daemon: daemon, cascadeID: request.sessionID)
                receipt = AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "antigravity_ls_api",
                    sessionID: request.sessionID,
                    queued: false,
                    note: "已通过官方本地服务停止该会话轮次。"
                )
            } else if provider == "claude",
                      let bgJob = resolveActiveClaudeBgJob(sessionID: request.sessionID) {
                pendingQueues.removeValue(forKey: key)
                activeClaudeBgJobs.removeValue(forKey: key)
                _ = await Self.stopClaudeBackgroundJob(binary: bgJob.binary, jobID: bgJob.jobID, pid: bgJob.pid)
                receipt = AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "claude_bg_cli",
                    sessionID: request.sessionID,
                    queued: false,
                    note: "已停止 Claude 后台会话（对话记录完整保留）。"
                )
            } else if let desktop,
                      let winID = await resolveBoundWindowID(
                          provider: provider,
                          sessionID: request.sessionID,
                          titleHint: nil,
                          workspacePathHint: nil,
                          windowHint: request.boundWindowID,
                          allowUniqueFallback: true,
                          allowDeepLinkFallback: provider == "codex",
                          desktop: desktop
                      ) {
                try await desktop.sendStopEscape(window: winID)
                receipt = AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "desktop_gui",
                    sessionID: request.sessionID,
                    queued: false,
                    note: "已向桌面窗口发送停止指令。"
                )
            } else {
                throw LinkError("未发现可停止的活跃轮次或桌面窗口。")
            }

        default:
            throw LinkError("不支持的控制指令：\(request.action)")
        }

        recordReceipt(receipt)
        log.info("agent_hub_control provider=\(provider, privacy: .public) action=\(action, privacy: .public) route=\(receipt.route, privacy: .public) session=\(request.sessionID, privacy: .public)")
        return receipt
    }

    func stopAllBackgroundRuns() {
        pendingQueues.removeAll()
        for run in activeRuns.values where run.process.isRunning {
            terminateProcessGracefully(run.process)
        }
        activeRuns.removeAll()
        for turn in activeCodexAppTurns.values {
            turn.task.cancel()
        }
        activeCodexAppTurns.removeAll()
        activeClaudeBgJobs.removeAll()
    }

    // MARK: - 1. Antigravity

    private func sendAntigravity(
        _ request: AgentSendRequest,
        text: String,
        desktop: AgentHubDesktopBridge?
    ) async throws -> AgentActionReceipt {
        let provider = "antigravity"
        let displayName = "Antigravity"

        // Case A: New conversation -> official running language_server Connect HTTP+JSON API
        if request.sessionID == nil || request.sessionID?.isEmpty == true {
            guard let daemon = Self.discoverAntigravityDaemon() else {
                throw LinkError("未检测到运行中的 \(displayName) 后台服务，请先打开客户端。")
            }
            let projectID = AgentHubReader.lookupAntigravityProjectID(
                workspacePath: AgentHubReader.expandUserPath(request.workspacePath)
            )
            let newID = try await Self.createAntigravityConversation(
                daemon: daemon,
                title: request.title,
                projectID: projectID,
                prompt: text
            )
            return AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "antigravity_ls_api",
                sessionID: newID,
                queued: false,
                note: projectID != nil
                    ? "已通过官方服务在对应项目下创建新会话并发送消息，桌面端侧边栏立即可见。"
                    : "已通过官方服务创建新会话并发送消息，桌面端侧边栏立即可见。"
            )
        }

        let sid = request.sessionID!.trimmingCharacters(in: .whitespacesAndNewlines)

        // Case B: Session is actively displayed in a matched desktop window -> silent GUI delivery first
        // (ensures zero visual tearing on live active tabs), falling back to official RPC if GUI injection fails.
        if let desktop,
           let winID = await resolveBoundWindowID(
               provider: provider,
               sessionID: sid,
               titleHint: request.title,
               workspacePathHint: request.workspacePath,
               windowHint: request.boundWindowID,
               allowUniqueFallback: false,
               allowDeepLinkFallback: false,
               desktop: desktop
           ) {
            do {
                try await desktop.executeWatchAction(window: winID, action: "reply", text: text)
                return AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "desktop_gui",
                    sessionID: sid,
                    queued: false,
                    note: "已静默投递至 \(displayName) 活跃桌面窗口。"
                )
            } catch {
                log.debug("Antigravity desktop_gui fallback to LS API for \(sid, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        // Case C: Historical / closed session (not open in any desktop window) -> official Connect RPC
        // `LoadTrajectory` (warm cold disk transcript) + `SendUserCascadeMessage` (writes directly to official store).
        guard let daemon = Self.discoverAntigravityDaemon() else {
            throw LinkError("该会话未在桌面窗口打开，且未检测到运行中的 \(displayName) 本地服务。请先启动 \(displayName)。")
        }
        await Self.warmAntigravityTrajectoryBestEffort(daemon: daemon, cascadeID: sid)
        try await Self.sendAntigravityCascadeMessage(
            daemon: daemon,
            cascadeID: sid,
            text: text,
            clientMessageID: request.submissionID.uuidString
        )
        return AgentActionReceipt(
            submissionID: request.submissionID,
            ok: true,
            route: "antigravity_ls_api",
            sessionID: sid,
            queued: false,
            note: "已通过 \(displayName) 官方服务后台续发，打开桌面端侧边栏即可同步查看。"
        )
    }

    struct AntigravityDaemonInfo: Sendable {
        let pid: pid_t
        let httpPort: Int
        let csrfToken: String
    }

    nonisolated static func discoverAntigravityDaemon() -> AntigravityDaemonInfo? {
        let daemonDir = "\(realHome)/.gemini/antigravity/daemon"
        let dirURL = URL(fileURLWithPath: daemonDir, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        let sorted = files
            .filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
            .sorted {
                let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d0 > d1
            }

        for file in sorted {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pidInt = obj["pid"] as? Int, pidInt > 1,
                  let port = obj["httpPort"] as? Int, port > 0,
                  let csrf = obj["csrfToken"] as? String, !csrf.isEmpty else { continue }
            let pid = pid_t(pidInt)
            if AgentHubReader.isProcessAliveNonZombie(pid) {
                return AntigravityDaemonInfo(pid: pid, httpPort: port, csrfToken: csrf)
            }
        }
        return nil
    }

    private nonisolated static func postAntigravityConnectRPC(
        daemon: AntigravityDaemonInfo,
        path: String,
        body: [String: Any],
        timeout: TimeInterval = 15
    ) async throws -> Data {
        guard let url = URL(string: "http://127.0.0.1:\(daemon.httpPort)\(path)") else {
            throw LinkError("Antigravity 本地服务地址无效。")
        }
        let jsonBody = try JSONSerialization.data(withJSONObject: body)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(daemon.csrfToken, forHTTPHeaderField: "x-antigravity-csrf-token")
        req.httpBody = jsonBody

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let errDetail: String = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msg = obj["message"] as? String, !msg.isEmpty {
                    return "（\(msg)）"
                }
                return ""
            }()
            throw LinkError("Antigravity 官方服务返回 HTTP \(code)\(errDetail)。")
        }
        return data
    }

    private nonisolated static func createAntigravityConversation(
        daemon: AntigravityDaemonInfo,
        title: String?,
        projectID: String?,
        prompt: String
    ) async throws -> String {
        var body: [String: Any] = [
            "prompt": [["text": prompt]],
        ]
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            body["title"] = title
        }
        if let projectID = projectID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectID.isEmpty, projectID != "outside-of-project" {
            body["projectId"] = projectID
        }
        let data = try await postAntigravityConnectRPC(
            daemon: daemon,
            path: "/product.v1.ConversationService/CreateConversation",
            body: body
        )
        let parsed = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let conv = parsed["conversation"] as? [String: Any]
        guard let id = conv?["id"] as? String, !id.isEmpty else {
            throw LinkError("Antigravity 服务未返回新会话 ID。")
        }
        return id
    }

    private nonisolated static func warmAntigravityTrajectoryBestEffort(
        daemon: AntigravityDaemonInfo,
        cascadeID: String
    ) async {
        _ = try? await postAntigravityConnectRPC(
            daemon: daemon,
            path: "/exa.language_server_pb.LanguageServerService/LoadTrajectory",
            body: ["cascadeId": cascadeID],
            timeout: 8
        )
    }

    nonisolated static func sendAntigravityCascadeMessage(
        daemon: AntigravityDaemonInfo,
        cascadeID: String,
        text: String,
        clientMessageID: String
    ) async throws {
        let body: [String: Any] = [
            "cascadeId": cascadeID,
            "items": [["text": text]],
            "clientMessageId": clientMessageID,
        ]
        // Brief backoff retry when the executor is still finalizing a just-cancelled or just-submitted turn.
        let delaysMs: [UInt64] = [450, 750, 1100]
        var lastError: Error?
        for attempt in 0...delaysMs.count {
            do {
                _ = try await postAntigravityConnectRPC(
                    daemon: daemon,
                    path: "/exa.language_server_pb.LanguageServerService/SendUserCascadeMessage",
                    body: body,
                    timeout: 15
                )
                return
            } catch {
                lastError = error
                let msg = error.localizedDescription.lowercased()
                let transient = msg.contains("has not processed the previous input")
                    || msg.contains("still cancelling")
                    || msg.contains("busy")
                guard transient, attempt < delaysMs.count else { throw error }
                try? await Task.sleep(for: .milliseconds(delaysMs[attempt]))
            }
        }
        if let lastError { throw lastError }
    }

    nonisolated static func cancelAntigravityCascade(
        daemon: AntigravityDaemonInfo,
        cascadeID: String
    ) async throws {
        let body: [String: Any] = [
            "cascadeId": cascadeID,
            "killBackgroundTasks": true,
        ]
        _ = try await postAntigravityConnectRPC(
            daemon: daemon,
            path: "/exa.language_server_pb.LanguageServerService/CancelCascadeInvocation",
            body: body,
            timeout: 10
        )
    }

    // MARK: - 2. Codex (Writer-Lock Aware + Official app-server Daemon -> Visible in Desktop Project List)

    private func sendCodex(
        _ request: AgentSendRequest,
        text: String,
        desktop: AgentHubDesktopBridge?
    ) async throws -> AgentActionReceipt {
        let sid = request.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isResume = (sid?.isEmpty == false)

        if isResume, let sid {
            let lockHolder = AgentHubReader.inspectSingleCodexThreadLock(threadID: sid)

            // Guard 1: Held by a live terminal Codex CLI or unknown process -> refuse to race writer lock!
            if let holder = lockHolder, holder.kind == .terminalCLI || holder.kind == .subagentOrOrphan {
                if holder.kind == .terminalCLI {
                    throw LinkError("该 Codex 会话正由 \(holder.hostApp)（PID \(holder.pid)）中的 CLI 持有写锁。请在终端输入 /exit 退出释放后再远程续聊，或基于同目录新建会话。")
                }
                throw LinkError("该 Codex 会话正由本机进程 \(holder.hostApp)\(holder.pid > 0 ? "（PID \(holder.pid)）" : "") 持有写锁，暂不可并发写入。")
            }

            // Guard 2: STRICTLY route to Codex Desktop GUI ONLY when Codex Desktop physically holds
            // the thread writer lock (`flock`). Whenever the lock is free (including brand-new or
            // Sharkode-created threads even while a same-workspace Desktop window is open), stay
            // 100% headless on `codex app-server` without touching the GUI.
            let desktopHoldsLock = (lockHolder?.kind == .desktopBackground || lockHolder?.kind == .desktopWindow)
            if desktopHoldsLock {
                if let desktop,
                   let winID = await resolveBoundWindowID(
                       provider: "codex",
                       sessionID: sid,
                       titleHint: request.title,
                       workspacePathHint: request.workspacePath,
                       windowHint: request.boundWindowID,
                       allowUniqueFallback: true,
                       allowDeepLinkFallback: true,
                       desktop: desktop
                   ) {
                    return try await deliverCodexViaDesktopWindow(
                        submissionID: request.submissionID,
                        sessionID: sid,
                        windowID: winID,
                        text: text,
                        desktop: desktop
                    )
                }
                let pidText = lockHolder.map { $0.pid > 0 ? "（PID \($0.pid)）" : "" } ?? ""
                throw LinkError("该 Codex 会话正被桌面端进程\(pidText)持有写锁，但未找到可投递的 Codex 窗口。请先在 Mac 上打开 Codex 窗口后重试。")
            }
        }

        // Case B: Completely idle thread, brand-new session, or active Sharkode headless app-server turn.
        let runKey = isResume ? "codex:\(sid!)" : "codex:new-\(request.submissionID.uuidString)"
        if isResume, let sid, let activeTurn = activeCodexAppTurns[runKey] {
            // Prefer official mid-turn `turn/steer` over the live app-server connection before falling back to queueing.
            if let tid = activeTurn.turnID, !tid.isEmpty {
                do {
                    try await activeTurn.client.steerTurn(threadID: sid, expectedTurnID: tid, prompt: text)
                    return AgentActionReceipt(
                        submissionID: request.submissionID,
                        ok: true,
                        route: "codex_app_server_steer",
                        sessionID: sid,
                        queued: false,
                        note: "已通过 Codex 官方服务实时追问当前执行轮次（无头直连）。"
                    )
                } catch {
                    log.debug("Codex turn/steer fell back to queue for \(sid, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            pendingQueues[runKey, default: []].append(request)
            return AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "codex_app_server",
                sessionID: sid,
                queued: true,
                note: "当前 Codex 会话正在执行，已自动排入下一轮发送队列。"
            )
        }
        if isResume, activeRuns[runKey]?.process.isRunning == true {
            pendingQueues[runKey, default: []].append(request)
            return AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "codex_native_cli",
                sessionID: sid,
                queued: true,
                note: "当前 Codex 会话正在执行，已自动排入下一轮发送队列。"
            )
        }

        let meta = isResume ? AgentHubReader.lookupSessionMeta(provider: "codex", sessionID: sid!) : nil
        let cwd = resolveWorkspaceDirectory(hint: request.workspacePath ?? meta?.workspacePath)
        let codexBin = Self.resolveCodexBinary()

        // Prefer official `codex app-server` daemon (Unix-Socket WebSocket JSON-RPC 2.0):
        // - New threads are persisted with `source = "vscode"`, appearing immediately in Codex Desktop's project list
        //   (unlike `codex exec`, which writes `source = "exec"` and is filtered out by Desktop's interactive index!).
        // - `thread_unload_delay_secs: 0` + automatic `thread/unsubscribe` releases the writer lock as soon as the turn ends.
        do {
            let launched = try await launchCodexViaAppServer(
                codexBinary: codexBin,
                existingThreadID: isResume ? sid : nil,
                cwd: cwd,
                title: request.title,
                prompt: text,
                runKey: runKey
            )
            return AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "codex_app_server",
                sessionID: launched,
                queued: false,
                note: isResume
                    ? "已通过 Codex 官方服务同源续发，完成后自动释放线程锁。"
                    : "已通过 Codex 官方服务创建新会话，桌面端对应项目列表立即可见。"
            )
        } catch let appServerErr {
            let errText = appServerErr.localizedDescription.lowercased()
            // If Codex Desktop claimed the lock right between our check and `thread/resume`, route seamlessly to Desktop GUI!
            if isResume, let sid, let desktop,
               (errText.contains("lock") || errText.contains("already") || errText.contains("loaded") || errText.contains("in use")),
               let winID = await resolveBoundWindowID(
                   provider: "codex",
                   sessionID: sid,
                   titleHint: request.title,
                   workspacePathHint: cwd,
                   windowHint: request.boundWindowID,
                   allowUniqueFallback: true,
                   allowDeepLinkFallback: true,
                   desktop: desktop
               ) {
                return try await deliverCodexViaDesktopWindow(
                    submissionID: request.submissionID,
                    sessionID: sid,
                    windowID: winID,
                    text: text,
                    desktop: desktop
                )
            }
            log.debug("Codex app-server unavailable, falling back to codex exec: \(appServerErr.localizedDescription, privacy: .public)")
        }

        // Fallback: native `codex exec` against real `~/.codex` when daemon cannot be reached.
        guard let codexBin else {
            throw LinkError("本机未找到 codex 可执行文件。")
        }

        var args = ["exec"]
        if isResume {
            args += ["resume", "--json", "--skip-git-repo-check", sid!, "-"]
        } else {
            args += ["--json", "--skip-git-repo-check", "-"]
        }

        let launched = try await launchCodexNativeTurn(
            binary: codexBin,
            args: args,
            cwd: cwd,
            prompt: text,
            knownSessionID: isResume ? sid : nil,
            runKey: runKey
        )
        return AgentActionReceipt(
            submissionID: request.submissionID,
            ok: true,
            route: "codex_native_cli",
            sessionID: launched,
            queued: false,
            note: isResume ? "已写入官方 Codex 会话并开始执行。" : "已创建官方 Codex 新会话并开始执行。"
        )
    }

    private func deliverCodexViaDesktopWindow(
        submissionID: UUID,
        sessionID: String,
        windowID: String,
        text: String,
        desktop: AgentHubDesktopBridge
    ) async throws -> AgentActionReceipt {
        if let deepLink = URL(string: "codex://threads/\(sessionID)") {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try? await NSWorkspace.shared.open(deepLink, configuration: cfg)
            try? await Task.sleep(for: .milliseconds(320))
        }
        try await desktop.executeWatchAction(window: windowID, action: "reply", text: text)
        return AgentActionReceipt(
            submissionID: submissionID,
            ok: true,
            route: "desktop_gui",
            sessionID: sessionID,
            queued: false,
            note: "已通过 Codex 官方桌面端静默发送（无写锁冲突）。"
        )
    }

    private func launchCodexViaAppServer(
        codexBinary: String?,
        existingThreadID: String?,
        cwd: String,
        title: String?,
        prompt: String,
        runKey: String
    ) async throws -> String {
        let client = CodexAppServerClient(codexBinary: codexBinary)
        let started = try await client.startOrResumeAndRunTurn(
            existingThreadID: existingThreadID,
            cwd: cwd,
            title: title,
            prompt: prompt
        )
        let finalKey = "codex:\(started.threadID)"
        let monitorTask = Task { @MainActor [weak self] in
            await client.waitForTurnCompletionAndRelease(threadID: started.threadID, expectedTurnID: started.turnID)
            guard let self else { return }
            self.activeCodexAppTurns.removeValue(forKey: finalKey)
            self.log.debug("Codex app-server turn completed & released lock key=\(finalKey, privacy: .public)")
            self.drainNextQueuedSend(forKey: finalKey, desktop: self.lastDesktopBridge)
        }
        activeCodexAppTurns[finalKey] = ActiveCodexAppTurn(
            key: finalKey,
            threadID: started.threadID,
            turnID: started.turnID,
            client: client,
            task: monitorTask
        )
        return started.threadID
    }

    private func launchCodexNativeTurn(
        binary: String,
        args: [String],
        cwd: String,
        prompt: String,
        knownSessionID: String?,
        runKey: String
    ) async throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        proc.environment = Self.buildCleanNativeEnvironment(stripClaudeHost: false)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        if let promptData = prompt.data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: promptData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        // For new threads, briefly wait (up to 6s) for `thread.started` JSONL line to capture the official thread_id.
        let resolvedID: String
        if let knownSessionID, !knownSessionID.isEmpty {
            resolvedID = knownSessionID
            drainPipeSilently(stdoutPipe)
            drainPipeSilently(stderrPipe)
        } else {
            drainPipeSilently(stderrPipe)
            resolvedID = await readCodexThreadIDFromStdout(stdoutPipe, timeoutSeconds: 6.0) ?? ""
        }

        let finalKey = resolvedID.isEmpty ? runKey : "codex:\(resolvedID)"
        activeRuns[finalKey] = ActiveBackgroundRun(
            key: finalKey,
            provider: "codex",
            sessionID: resolvedID,
            process: proc,
            startedAt: Date()
        )
        proc.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeRuns[finalKey]?.process === finished {
                    self.activeRuns.removeValue(forKey: finalKey)
                }
                self.log.debug("Codex native turn finished key=\(finalKey, privacy: .public) code=\(code)")
                self.drainNextQueuedSend(forKey: finalKey, desktop: self.lastDesktopBridge)
            }
        }
        return resolvedID
    }

    private final class LockedThreadIDScanner: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        private var buffer = Data()

        func settle() -> Bool {
            lock.withLock {
                guard !settled else { return false }
                settled = true
                return true
            }
        }

        func appendAndExtractThreadID(_ chunk: Data) -> String? {
            lock.withLock {
                guard !settled else { return nil }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = Data(buffer[..<nl])
                    buffer.removeSubrange(...nl)
                    if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                       (obj["type"] as? String) == "thread.started",
                       let tid = obj["thread_id"] as? String, !tid.isEmpty {
                        return tid
                    }
                }
                return nil
            }
        }
    }

    private nonisolated func readCodexThreadIDFromStdout(_ pipe: Pipe, timeoutSeconds: Double) async -> String? {
        await withCheckedContinuation { continuation in
            let scanner = LockedThreadIDScanner()
            let finish: @Sendable (String?) -> Void = { value in
                if scanner.settle() {
                    continuation.resume(returning: value)
                }
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                finish(nil)
            }

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    finish(nil)
                    return
                }
                if let tid = scanner.appendAndExtractThreadID(chunk) {
                    finish(tid)
                }
            }
        }
    }

    // MARK: - 3. Claude Desktop (Code) & Claude Code (Fork-Safe + `claude --bg` Desktop-Visible Creation)

    private func sendClaude(
        _ request: AgentSendRequest,
        text: String,
        desktop: AgentHubDesktopBridge?
    ) async throws -> AgentActionReceipt {
        let forkFrom = request.forkFromSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sid = request.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFork = (forkFrom?.isEmpty == false)
        let isResume = !isFork && (sid?.isEmpty == false)

        guard let claudeBin = Self.resolveBinary("claude", extraCandidates: []) else {
            throw LinkError("本机未找到 claude 可执行文件。")
        }

        // Case 0: Fork an occupied or historical Claude session safely (`--resume <id> --fork-session`)
        // so the original live terminal transcript is never touched or corrupted.
        if isFork, let sourceID = forkFrom {
            let sourceCWD = Self.claudeTranscriptCWD(sessionID: sourceID)
                ?? AgentHubReader.lookupSessionMeta(provider: "claude", sessionID: sourceID)?.workspacePath
            let cwd = resolveWorkspaceDirectory(hint: request.workspacePath ?? sourceCWD)
            let launched = try await launchClaudeBackgroundSession(
                binary: claudeBin,
                cwd: cwd,
                title: request.title,
                resumeSessionID: sourceID,
                forkSession: true,
                prompt: text
            )
            return AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "claude_bg_cli",
                sessionID: launched.sessionID,
                queued: false,
                note: "已从原会话安全复制分支并开始续聊，回复完成后将自动释放占用（原终端不受影响）。"
            )
        }

        // Case 1: Resume an existing Claude session (strict fork-prevention guard).
        if isResume, let sid {
            let runKey = "claude:\(sid)"
            if stoppingClaudeBgJobs.contains(runKey) || activeClaudeBgJobs[runKey] != nil {
                pendingQueues[runKey, default: []].append(request)
                return AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "claude_bg_cli",
                    sessionID: sid,
                    queued: true,
                    note: stoppingClaudeBgJobs.contains(runKey)
                        ? "上一轮回复已完成并正在释放后台占用，已自动排入下一轮发送队列。"
                        : "当前 Claude 首轮建档正在执行，已自动排入下一轮无占用队列。"
                )
            }

            let openWins = await desktop?.openAgentWindowsSnapshot(fresh: true) ?? []
            let inspection = AgentHubReader.inspectClaudeSessionOccupancy(sessionID: sid, openWindows: openWins)

            // 1A: Hosted by Claude Desktop -> silent desktop GUI delivery (never spawn a second writer!).
            if inspection.occupancy.kind == .desktopWindow {
                let targetWinID: String?
                if let bound = inspection.boundWindow {
                    targetWinID = bound.id
                } else if let desktop {
                    targetWinID = await resolveBoundWindowID(
                        provider: "claude",
                        sessionID: sid,
                        titleHint: request.title,
                        workspacePathHint: request.workspacePath,
                        windowHint: request.boundWindowID,
                        allowUniqueFallback: true,
                        allowDeepLinkFallback: false,
                        desktop: desktop
                    )
                } else {
                    targetWinID = nil
                }
                if let targetWinID, let desktop {
                    try await desktop.executeWatchAction(window: targetWinID, action: "reply", text: text)
                    return AgentActionReceipt(
                        submissionID: request.submissionID,
                        ok: true,
                        route: "desktop_gui",
                        sessionID: sid,
                        queued: false,
                        note: "已静默投递至 Claude 官方桌面窗口。"
                    )
                }
                throw LinkError(inspection.occupancy.readOnlyReason ?? "该会话由 Claude Desktop 持有，但未找到可投递的桌面窗口。")
            }

            // 1B: Held by Desktop without matched window, or live terminal CLI, or subagent/orphan -> STRICT FORK GUARD!
            if !inspection.occupancy.writable {
                throw LinkError(
                    inspection.occupancy.readOnlyReason
                        ?? "该 Claude 会话正被本机进程占用。为防止官方会话文件分叉，请在该终端继续或一键复制分支续聊。"
                )
            }

            // 1C: Held by an idle `claude --bg` background daemon process -> cleanly stop it first so `--bg --resume`
            // continues under the EXACT same session ID instead of auto-forking!
            if let live = inspection.live, live.occupancyKind == .backgroundDaemon {
                let runKey = "claude:\(sid)"
                if live.status == "busy" {
                    if activeClaudeBgJobs[runKey] != nil {
                        pendingQueues[runKey, default: []].append(request)
                        return AgentActionReceipt(
                            submissionID: request.submissionID,
                            ok: true,
                            route: "claude_bg_cli",
                            sessionID: sid,
                            queued: true,
                            note: "当前 Claude 后台会话正在执行，已自动排入下一轮队列。"
                        )
                    }
                    throw LinkError("该 Claude 后台会话（PID \(live.pid)）正在执行中，请等待完成或先点击停止后再续发。")
                }
                if let jobID = live.jobID, !jobID.isEmpty {
                    let stopped = await Self.stopClaudeBackgroundJob(binary: claudeBin, jobID: jobID, pid: live.pid)
                    guard stopped else {
                        throw LinkError("无法平滑释放空闲的 Claude 后台进程（PID \(live.pid)），为防分叉已中止写入。")
                    }
                } else {
                    throw LinkError("该 Claude 后台进程（PID \(live.pid)）缺少任务 ID，为防分叉暂不可续写。")
                }
            }
        }

        let runKey = isResume ? "claude:\(sid!)" : "claude:new-\(request.submissionID.uuidString)"
        if isResume, activeRuns[runKey]?.process.isRunning == true {
            pendingQueues[runKey, default: []].append(request)
            return AgentActionReceipt(
                submissionID: request.submissionID,
                ok: true,
                route: "claude_native_cli",
                sessionID: sid,
                queued: true,
                note: "当前 Claude 会话正在执行，已自动排入下一轮发送队列。"
            )
        }

        let cwd = (isResume ? Self.claudeTranscriptCWD(sessionID: sid!) : nil)
            ?? resolveWorkspaceDirectory(hint: request.workspacePath)

        // Zero-lock split routing aligned with Claude Desktop's `CliLivenessRegistry` + `scanTranscriptHead`:
        // 1) Resuming an existing session (`isResume == true`):
        //    Claude Desktop only checks the FIRST `entrypoint` in the transcript head (first 50 lines) for sidebar
        //    visibility, and marks a session "running in your terminal" whenever `~/.claude/sessions/<pid>.json` has
        //    a live PID. Therefore resuming via one-shot `claude -p --resume <sid>` creates ZERO background daemons,
        //    ZERO `~/.claude/sessions/<pid>.json` lock files, ZERO `~/.claude/jobs/` entries, exits immediately on
        //    turn completion, and keeps the session 100% visible & unlocked in Claude Desktop!
        // 2) Creating a brand-new session (`isResume == false`):
        //    Bootstrap turn 1 via `claude --bg` so the official CLI stamps `entrypoint: "cli"` in the transcript head
        //    (visible in Claude Desktop's project sidebar), then immediately release via `claude stop` + `claude rm`
        //    as soon as turn 1 completes so zero background occupancy remains.
        if !isResume {
            do {
                let launched = try await launchClaudeBackgroundSession(
                    binary: claudeBin,
                    cwd: cwd,
                    title: request.title,
                    resumeSessionID: nil,
                    forkSession: false,
                    prompt: text
                )
                return AgentActionReceipt(
                    submissionID: request.submissionID,
                    ok: true,
                    route: "claude_bg_cli",
                    sessionID: launched.sessionID,
                    queued: false,
                    note: "已创建官方 Claude 会话，首轮回复完成后将自动停退并彻底释放占用，桌面端项目列表立即可见。"
                )
            } catch let bgErr {
                let msg = bgErr.localizedDescription
                // For brand-new sessions in an untrusted workspace, surface the explicit trust instruction
                // rather than silently falling back to `-p` (which writes hidden `sdk-cli` and disappears from Desktop).
                if msg.contains("Workspace not trusted") {
                    throw LinkError("目录 \(cwd) 尚未在 Claude CLI 中授权信任。请先在 Mac 终端进入该目录执行一次 `claude` 并确认信任，即可创建同步至桌面端的会话。")
                }
                log.debug("Claude --bg fallback to -p: \(msg, privacy: .public)")
            }
        }

        let targetSessionID = isResume ? sid! : UUID().uuidString.lowercased()
        let fallbackKey = "claude:\(targetSessionID)"
        var args = ["-p", "--verbose", "--output-format", "stream-json"]
        if isResume {
            args += ["--resume", targetSessionID]
        } else {
            args += ["--session-id", targetSessionID]
            if let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                args += ["-n", title]
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: claudeBin)
        proc.arguments = args
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        // OKtaMind O8 fix: strip inherited CLAUDECODE / CLAUDE_* / ANTHROPIC_* host variables.
        proc.environment = Self.buildCleanNativeEnvironment(stripClaudeHost: true)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        if let promptData = text.data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: promptData)
        }
        try? stdinPipe.fileHandleForWriting.close()
        drainPipeSilently(stdoutPipe)
        drainPipeSilently(stderrPipe)

        activeRuns[fallbackKey] = ActiveBackgroundRun(
            key: fallbackKey,
            provider: "claude",
            sessionID: targetSessionID,
            process: proc,
            startedAt: Date()
        )
        proc.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeRuns[fallbackKey]?.process === finished {
                    self.activeRuns.removeValue(forKey: fallbackKey)
                }
                self.log.debug("Claude native turn finished key=\(fallbackKey, privacy: .public) code=\(code)")
                self.drainNextQueuedSend(forKey: fallbackKey, desktop: self.lastDesktopBridge)
            }
        }

        return AgentActionReceipt(
            submissionID: request.submissionID,
            ok: true,
            route: "claude_native_cli",
            sessionID: targetSessionID,
            queued: false,
            note: isResume ? "已通过无常驻进程模式续聊官方 Claude 会话，回复完成后零占用、桌面端随时可继续。" : "已新建官方 Claude 会话（同源写回 ~/.claude）。"
        )
    }

    struct ClaudeBgJobState: Equatable, Sendable {
        let state: String
        let inFlightTasks: Int
        let tokens: Int
        let timelineLines: Int
        let sessionID: String?
        let hasMCPApprovalBlock: Bool
    }

    nonisolated static func inspectClaudeBgJobState(jobID: String, claudeDir: URL? = nil) -> ClaudeBgJobState? {
        guard !jobID.isEmpty else { return nil }
        let root = claudeDir ?? URL(fileURLWithPath: "\(realHome)/.claude", isDirectory: true)
        let jobDir = root.appendingPathComponent("jobs/\(jobID)", isDirectory: true)
        let stateURL = jobDir.appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: stateURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let state = (obj["state"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let inFlightDict = obj["inFlight"] as? [String: Any]
        let inFlightTasks = (inFlightDict?["tasks"] as? Int) ?? (inFlightDict?["queued"] as? Int) ?? 0
        let tokens = (obj["tokens"] as? Int) ?? 0
        let sid = (obj["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMCPBlock = obj["mcpApprovalBlock"] != nil
        let timelineURL = jobDir.appendingPathComponent("timeline.jsonl")
        let timelineLines: Int = {
            guard let raw = try? String(contentsOf: timelineURL, encoding: .utf8) else { return 0 }
            return raw.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        }()
        return ClaudeBgJobState(
            state: state,
            inFlightTasks: inFlightTasks,
            tokens: tokens,
            timelineLines: timelineLines,
            sessionID: (sid?.isEmpty == false) ? sid : nil,
            hasMCPApprovalBlock: hasMCPBlock
        )
    }

    nonisolated static func shouldReleaseClaudeBgJob(
        jobState: ClaudeBgJobState?,
        liveStatus: String?,
        turnFinishedOnDisk: Bool,
        sawBusyOrWorking: Bool,
        idleAfterBusyPolls: Int,
        elapsedSeconds: Int
    ) -> Bool {
        // Never kill mid-turn while daemon or session explicitly reports active execution.
        if liveStatus == "busy" || jobState?.state == "working" || (jobState?.inFlightTasks ?? 0) > 0 {
            return false
        }
        // Signal 1: Official `~/.claude/jobs/<jobID>/state.json` confirms turn produced output and settled.
        if let js = jobState {
            let settled = (js.state == "done" || js.state == "blocked" || js.state == "failed")
            let producedOutput = (js.tokens > 0 || js.timelineLines > 0)
            if settled && producedOutput && js.inFlightTasks == 0 {
                return true
            }
            // Release quickly if an interactive project MCP approval dialog is blocking the headless daemon forever.
            if js.hasMCPApprovalBlock && elapsedSeconds >= 8 {
                return true
            }
        }
        // Signal 2: Newly appended `.jsonl` lines show explicit turn end (`end_turn`/`turn_duration`/`stop_hook_summary`).
        if turnFinishedOnDisk {
            return true
        }
        // Signal 3: Observed active work followed by 3 consecutive idle polls (handles aborted/empty turns).
        if sawBusyOrWorking && idleAfterBusyPolls >= 3 {
            return true
        }
        return false
    }

    private func launchClaudeBackgroundSession(
        binary: String,
        cwd: String,
        title: String?,
        resumeSessionID: String?,
        forkSession: Bool,
        prompt: String
    ) async throws -> (sessionID: String, jobID: String) {
        let baselineOffset: UInt64 = (!forkSession ? resumeSessionID : nil)
            .flatMap { Self.claudeTranscriptFileSize(sessionID: $0) } ?? 0

        var args = ["--bg"]
        if let resumeSessionID, !resumeSessionID.isEmpty {
            args += ["--resume", resumeSessionID]
            if forkSession {
                args.append("--fork-session")
            }
        }
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            args += ["-n", title]
        }
        args += ["--", prompt]

        let output = try await Self.runShortCommand(
            binary: binary,
            args: args,
            cwd: cwd,
            environment: Self.buildCleanNativeEnvironment(stripClaudeHost: true),
            timeoutSeconds: 15
        )
        guard output.exitCode == 0 else {
            let reason = output.stderr.isEmpty ? output.stdout : output.stderr
            throw LinkError(reason.isEmpty ? "claude --bg 启动失败（退出码 \(output.exitCode)）。" : reason)
        }

        let jobID = Self.extractClaudeBgJobID(from: output.stdout + "\n" + output.stderr) ?? ""
        var resolvedSessionID = (!forkSession ? resumeSessionID : nil) ?? ""

        // Poll both `~/.claude/jobs/<jobID>/state.json` and `~/.claude/sessions/*.json` (up to 3.0s)
        // to map the 8-char jobId to the full 36-char official sessionId without failing during spare-slot claim.
        if !jobID.isEmpty && (resolvedSessionID.isEmpty || forkSession) {
            for _ in 0..<30 {
                if let jobSID = Self.inspectClaudeBgJobState(jobID: jobID)?.sessionID, !jobSID.isEmpty {
                    resolvedSessionID = jobSID
                    break
                }
                let live = AgentHubReader.inspectClaudeLiveSessions()
                if let match = live.first(where: { $0.value.jobID == jobID || $0.key.hasPrefix(jobID) }) {
                    resolvedSessionID = match.key
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        if resolvedSessionID.isEmpty {
            resolvedSessionID = jobID
        }

        let finalKey = "claude:\(resolvedSessionID)"
        if !jobID.isEmpty {
            activeClaudeBgJobs[finalKey] = ActiveClaudeBgJob(
                key: finalKey,
                sessionID: resolvedSessionID,
                jobID: jobID,
                binary: binary,
                startedAt: Date(),
                baselineOffset: baselineOffset
            )
            // Monitor turn completion via both `jobs/<jobID>/state.json` and transcript lines, then immediately
            // execute `claude stop <jobID>` + `claude rm <jobID>` so Desktop never shows "running in your terminal".
            Task { @MainActor [weak self] in
                await self?.watchClaudeBgJobAndAutoRelease(
                    key: finalKey,
                    sessionID: resolvedSessionID,
                    jobID: jobID,
                    binary: binary,
                    baselineOffset: baselineOffset
                )
            }
        }
        return (resolvedSessionID, jobID)
    }

    private func watchClaudeBgJobAndAutoRelease(
        key: String,
        sessionID: String,
        jobID: String,
        binary: String,
        baselineOffset: UInt64
    ) async {
        // Watch up to 60 minutes (1s cadence for first 60s, 2s thereafter).
        // CRITICAL: Never abort early during the first 20s startup grace window just because `inspectClaudeLiveSessions()`
        // returns nil while the daemon transitions a `spare: true` slot into the claimed session.
        var sawBusyOrWorking = false
        var idleAfterBusyPolls = 0
        var elapsedSeconds = 0
        var resolvedSID = sessionID

        while elapsedSeconds < 3600 {
            let sleepSec = elapsedSeconds < 60 ? 1 : 2
            try? await Task.sleep(for: .seconds(sleepSec))
            elapsedSeconds += sleepSec

            guard activeClaudeBgJobs[key]?.jobID == jobID else { return }

            let jobState = Self.inspectClaudeBgJobState(jobID: jobID)
            if let jsID = jobState?.sessionID, !jsID.isEmpty, jsID.count > resolvedSID.count {
                resolvedSID = jsID
            }
            let liveMap = AgentHubReader.inspectClaudeLiveSessions()
            let live = liveMap[resolvedSID]
                ?? liveMap.values.first(where: { $0.jobID == jobID })

            if live == nil && jobState == nil {
                // Only assume the job already vanished after the startup grace window.
                if elapsedSeconds >= 20 {
                    activeClaudeBgJobs.removeValue(forKey: key)
                    drainNextQueuedSend(forKey: key, desktop: lastDesktopBridge)
                    return
                }
                continue
            }

            if live?.status == "busy" || jobState?.state == "working" || (jobState?.inFlightTasks ?? 0) > 0 {
                sawBusyOrWorking = true
                idleAfterBusyPolls = 0
                continue
            }

            let turnFinishedOnDisk = Self.hasClaudeTurnFinishedSince(
                sessionID: resolvedSID,
                baselineOffset: baselineOffset
            )
            if sawBusyOrWorking {
                idleAfterBusyPolls += 1
            }

            let readyToRelease = Self.shouldReleaseClaudeBgJob(
                jobState: jobState,
                liveStatus: live?.status,
                turnFinishedOnDisk: turnFinishedOnDisk,
                sawBusyOrWorking: sawBusyOrWorking,
                idleAfterBusyPolls: idleAfterBusyPolls,
                elapsedSeconds: elapsedSeconds
            )
            guard readyToRelease else { continue }

            stoppingClaudeBgJobs.insert(key)
            let stopped = await Self.stopClaudeBackgroundJob(binary: binary, jobID: jobID, pid: live?.pid)
            stoppingClaudeBgJobs.remove(key)

            if activeClaudeBgJobs[key]?.jobID == jobID {
                activeClaudeBgJobs.removeValue(forKey: key)
            }
            log.info("claude_bg_auto_released sid=\(resolvedSID, privacy: .public) job=\(jobID, privacy: .public) stopped=\(stopped)")
            if !(pendingQueues[key]?.isEmpty ?? true) {
                drainNextQueuedSend(forKey: key, desktop: lastDesktopBridge)
            }
            return
        }
    }

    nonisolated static func claudeTranscriptFileSize(sessionID: String) -> UInt64? {
        guard !sessionID.isEmpty else { return nil }
        let projectsDir = URL(fileURLWithPath: "\(realHome)/.claude/projects", isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        for folder in folders {
            let candidate = folder.appendingPathComponent("\(sessionID).jsonl")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value {
                return size
            }
        }
        return nil
    }

    nonisolated static func hasClaudeTurnFinishedSince(sessionID: String, baselineOffset: UInt64) -> Bool {
        guard !sessionID.isEmpty else { return false }
        let projectsDir = URL(fileURLWithPath: "\(realHome)/.claude/projects", isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) else {
            return false
        }
        var transcriptURL: URL?
        for folder in folders {
            let candidate = folder.appendingPathComponent("\(sessionID).jsonl")
            if FileManager.default.fileExists(atPath: candidate.path) {
                transcriptURL = candidate
                break
            }
        }
        guard let url = transcriptURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              let mtime = attrs[.modificationDate] as? Date,
              fileSize > baselineOffset,
              let fh = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? fh.close() }

        let maxWindow: UInt64 = 262_144
        let startOffset = fileSize > baselineOffset + maxWindow ? (fileSize - maxWindow) : baselineOffset
        do {
            try fh.seek(toOffset: startOffset)
            guard let data = try fh.readToEnd(), !data.isEmpty else { return false }
            var lines = String(decoding: data, as: UTF8.self)
                .components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if startOffset > baselineOffset && !lines.isEmpty {
                lines.removeFirst()
            }
            guard !lines.isEmpty else { return false }
            // Confirm at least one new assistant reply or explicit turn termination arrived after `baselineOffset`.
            let sawNewReplyOrEnd = lines.contains {
                $0.contains("\"type\":\"assistant\"")
                    || $0.contains("\"subtype\":\"turn_duration\"")
                    || $0.contains("\"subtype\":\"stop_hook_summary\"")
            }
            guard sawNewReplyOrEnd else { return false }
            let eval = AgentWatchInspector.analyzeClaudeTranscriptLines(lines, mtime: mtime, isLive: true)
            // Do not hold the background lock open simply because a planning turn emitted pending todos;
            // once the model explicitly ended the turn (`end_turn`/`turn_duration`/`stop_hook_summary`), release at once.
            return !eval.inFlight && eval.sawExplicitEnd
        } catch {
            return false
        }
    }

    private func resolveActiveClaudeBgJob(sessionID: String) -> (binary: String, jobID: String, pid: pid_t?)? {
        let key = "claude:\(sessionID)"
        if let tracked = activeClaudeBgJobs[key] {
            let pid = AgentHubReader.inspectClaudeLiveSessions()[sessionID]?.pid
            return (tracked.binary, tracked.jobID, pid)
        }
        if let live = AgentHubReader.inspectClaudeLiveSessions()[sessionID],
           live.occupancyKind == .backgroundDaemon,
           let jobID = live.jobID, !jobID.isEmpty,
           let bin = Self.resolveBinary("claude", extraCandidates: []) {
            return (bin, jobID, live.pid)
        }
        return nil
    }

    private nonisolated static func stopClaudeBackgroundJob(
        binary: String,
        jobID: String,
        pid: pid_t?
    ) async -> Bool {
        let env = buildCleanNativeEnvironment(stripClaudeHost: true)
        _ = try? await runShortCommand(
            binary: binary,
            args: ["stop", jobID],
            cwd: realHome,
            environment: env,
            timeoutSeconds: 10
        )
        var processStopped = true
        if let pid, pid > 1 {
            processStopped = false
            for _ in 0..<25 {
                if !AgentHubReader.isProcessAliveNonZombie(pid) {
                    processStopped = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if !processStopped {
                // Escalate cleanly with SIGTERM so no lingering `--bg` process keeps `~/.claude/sessions/<pid>.json` locked.
                _ = Darwin.kill(pid, SIGTERM)
                for _ in 0..<15 {
                    if !AgentHubReader.isProcessAliveNonZombie(pid) {
                        processStopped = true
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        // Remove the stopped background entry from `~/.claude/jobs/<jobID>` (`claude rm` strictly preserves the `.jsonl` transcript).
        _ = try? await runShortCommand(
            binary: binary,
            args: ["rm", jobID],
            cwd: realHome,
            environment: env,
            timeoutSeconds: 8
        )
        return processStopped
    }

    nonisolated static func extractClaudeBgJobID(from output: String) -> String? {
        // Matches e.g. `backgrounded · 5f4ed8cc · Title` or `claude attach 5f4ed8cc`
        let patterns = [
            #"backgrounded\s*[·•-]\s*([0-9a-fA-F]{8})\b"#,
            #"claude\s+attach\s+([0-9a-fA-F]{8})\b"#,
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
               match.numberOfRanges >= 2,
               let range = Range(match.range(at: 1), in: output) {
                return String(output[range]).lowercased()
            }
        }
        return nil
    }

    // MARK: - Helpers

    private func drainNextQueuedSend(forKey key: String, desktop: AgentHubDesktopBridge?) {
        guard var queue = pendingQueues[key], !queue.isEmpty else { return }
        let next = queue.removeFirst()
        if queue.isEmpty { pendingQueues.removeValue(forKey: key) } else { pendingQueues[key] = queue }
        // Remove the queued receipt so the actual execution runs cleanly.
        receipts.removeValue(forKey: next.submissionID)
        Task { @MainActor [weak self] in
            _ = try? await self?.send(next, desktop: desktop)
        }
    }

    /// Precision multi-window resolver backed by `AgentHubReader.matchWindow` scoring engine.
    /// Eliminates the v1 failure where opening 2+ windows of the same client unconditionally returned `nil`,
    /// while refusing to misroute closed historical sessions onto an unrelated open window.
    private func resolveBoundWindowID(
        provider: String,
        sessionID: String,
        titleHint: String?,
        workspacePathHint: String?,
        windowHint: String?,
        allowUniqueFallback: Bool,
        allowDeepLinkFallback: Bool,
        desktop: AgentHubDesktopBridge
    ) async -> String? {
        let open = await desktop.openAgentWindowsSnapshot(fresh: true)
        let matching = open.filter { $0.appKey == provider }
        guard !matching.isEmpty else { return nil }

        let meta = AgentHubReader.lookupSessionMeta(provider: provider, sessionID: sessionID)
        let resolvedTitle = (titleHint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? titleHint! : nil)
            ?? meta?.title
            ?? ""
        let resolvedWorkspacePath: String? = {
            if let hint = workspacePathHint?.trimmingCharacters(in: .whitespacesAndNewlines),
               hint.hasPrefix("/") {
                return hint
            }
            return meta?.workspacePath
        }()
        let resolvedWorkspace = meta?.workspace
            ?? resolvedWorkspacePath.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? workspacePathHint

        let matched = AgentHubReader.matchWindow(
            provider: provider,
            sessionID: sessionID,
            title: resolvedTitle,
            workspace: resolvedWorkspace,
            workspacePath: resolvedWorkspacePath,
            hintWindowID: windowHint,
            candidates: matching,
            allowUniqueAppFallback: allowUniqueFallback,
            allowDeepLinkPrimaryFallback: allowDeepLinkFallback
        )
        return matched?.id
    }

    private func resolveWorkspaceDirectory(hint: String?) -> String {
        if let expanded = AgentHubReader.expandUserPath(hint), !expanded.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return expanded
            }
        }
        return Self.realHome
    }

    private func recordReceipt(_ receipt: AgentActionReceipt) {
        receipts[receipt.submissionID] = receipt
        receiptOrder.append(receipt.submissionID)
        if receiptOrder.count > 256 {
            let evicted = receiptOrder.removeFirst()
            receipts.removeValue(forKey: evicted)
        }
    }

    private func terminateProcessGracefully(_ proc: Process) {
        guard proc.isRunning else { return }
        let pid = proc.processIdentifier
        _ = kill(pid, SIGINT)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5) {
            if proc.isRunning {
                _ = kill(pid, SIGTERM)
            }
        }
    }

    private nonisolated func drainPipeSilently(_ pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }
    }

    private nonisolated static func runShortCommand(
        binary: String,
        args: [String],
        cwd: String,
        environment: [String: String],
        timeoutSeconds: Double
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = args
            proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
            proc.environment = environment

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let gate = AgentHubOneShotGate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                if gate.claim() {
                    if proc.isRunning { proc.terminate() }
                    continuation.resume(throwing: LinkError("命令执行超时（\(Int(timeoutSeconds))s）。"))
                }
            }

            proc.terminationHandler = { finished in
                guard gate.claim() else { return }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: (
                    finished.terminationStatus,
                    String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                    String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                ))
            }

            do {
                try proc.run()
            } catch {
                if gate.claim() {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Dynamically reads the current Mac's system proxy configuration via `CFNetworkCopySystemProxySettings`
    /// (generic across any user's HTTP/HTTPS/SOCKS proxy tool and port; returns `[:]` when no system proxy is enabled).
    nonisolated static func systemProxyEnvironment(
        from settings: [AnyHashable: Any]? = nil
    ) -> [String: String] {
        let dict: [AnyHashable: Any]
        if let settings {
            dict = settings
        } else if let copied = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [AnyHashable: Any] {
            dict = copied
        } else {
            return [:]
        }

        func boolEnabled(_ key: CFString) -> Bool {
            if let num = dict[key as String] as? NSNumber { return num.intValue != 0 }
            if let num = dict[key] as? NSNumber { return num.intValue != 0 }
            return false
        }
        func stringVal(_ key: CFString) -> String? {
            let raw = (dict[key as String] as? String) ?? (dict[key] as? String)
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        func portVal(_ key: CFString) -> Int? {
            if let num = (dict[key as String] as? NSNumber) ?? (dict[key] as? NSNumber) {
                let v = num.intValue
                return (v > 0 && v <= 65535) ? v : nil
            }
            return nil
        }
        func formatProxyURL(scheme: String, host: String, port: Int) -> String {
            var cleanHost = host
            if let range = cleanHost.range(of: "://") {
                cleanHost = String(cleanHost[range.upperBound...])
            }
            if cleanHost.hasSuffix("/") { cleanHost.removeLast() }
            if cleanHost.contains(":") && !cleanHost.hasPrefix("[") {
                cleanHost = "[\(cleanHost)]"
            }
            return "\(scheme)://\(cleanHost):\(port)"
        }

        let httpURL: String? = {
            guard boolEnabled(kCFNetworkProxiesHTTPEnable),
                  let host = stringVal(kCFNetworkProxiesHTTPProxy),
                  let port = portVal(kCFNetworkProxiesHTTPPort) else { return nil }
            return formatProxyURL(scheme: "http", host: host, port: port)
        }()
        let httpsURL: String? = {
            guard boolEnabled(kCFNetworkProxiesHTTPSEnable),
                  let host = stringVal(kCFNetworkProxiesHTTPSProxy),
                  let port = portVal(kCFNetworkProxiesHTTPSPort) else { return nil }
            return formatProxyURL(scheme: "http", host: host, port: port)
        }()
        let socksURL: String? = {
            guard boolEnabled(kCFNetworkProxiesSOCKSEnable),
                  let host = stringVal(kCFNetworkProxiesSOCKSProxy),
                  let port = portVal(kCFNetworkProxiesSOCKSPort) else { return nil }
            return formatProxyURL(scheme: "socks5h", host: host, port: port)
        }()

        let resolvedHTTP = httpURL ?? httpsURL
        let resolvedHTTPS = httpsURL ?? httpURL
        let resolvedAll = resolvedHTTPS ?? resolvedHTTP ?? socksURL
        guard resolvedAll != nil else { return [:] }

        var result: [String: String] = [:]
        if let resolvedHTTP {
            result["http_proxy"] = resolvedHTTP
            result["HTTP_PROXY"] = resolvedHTTP
        }
        if let resolvedHTTPS {
            result["https_proxy"] = resolvedHTTPS
            result["HTTPS_PROXY"] = resolvedHTTPS
        }
        if let resolvedAll {
            result["all_proxy"] = resolvedAll
            result["ALL_PROXY"] = resolvedAll
        }

        var noProxyEntries = ["localhost", "127.0.0.1", "::1"]
        var seenNoProxy = Set(noProxyEntries)
        let rawExceptions = (dict[kCFNetworkProxiesExceptionsList as String] as? [String])
            ?? (dict[kCFNetworkProxiesExceptionsList] as? [String])
            ?? []
        for entry in rawExceptions {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenNoProxy.insert(trimmed).inserted else { continue }
            noProxyEntries.append(trimmed)
        }
        let noProxyJoined = noProxyEntries.joined(separator: ",")
        result["no_proxy"] = noProxyJoined
        result["NO_PROXY"] = noProxyJoined
        return result
    }

    nonisolated static func buildCleanNativeEnvironment(
        stripClaudeHost: Bool,
        baseEnv: [String: String]? = nil,
        systemProxyOverride: [String: String]? = nil
    ) -> [String: String] {
        var env = baseEnv ?? ProcessInfo.processInfo.environment
        env["HOME"] = realHome
        let pathExtras = [
            "\(realHome)/.local/bin",
            "\(realHome)/.codex/packages/standalone/current/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin",
            "/Applications/Codex.app/Contents/Resources",
        ]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged: [String] = []
        var seen = Set<String>()
        for entry in pathExtras + existing where !entry.isEmpty {
            if seen.insert(entry).inserted { merged.append(entry) }
        }
        env["PATH"] = merged.joined(separator: ":")

        // Inject macOS system proxy variables only when missing so Finder-launched Host apps and
        // headless CLI/WebSocket runtimes (such as Codex `responses_websocket`) honor the user's Mac proxy.
        let sysProxy = systemProxyOverride ?? systemProxyEnvironment()
        for (key, value) in sysProxy {
            let current = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if current.isEmpty {
                env[key] = value
            }
        }

        if stripClaudeHost && env["CLAUDECODE"] != nil {
            let exactStrip: Set<String> = [
                "CLAUDECODE",
                "MCP_CONNECTION_NONBLOCKING",
                "MCP_SERVER_CONNECTION_BATCH_SIZE",
            ]
            env = env.filter { key, _ in
                !exactStrip.contains(key) && !key.hasPrefix("CLAUDE_") && !key.hasPrefix("ANTHROPIC_")
            }
        }
        return env
    }

    private nonisolated static func resolveCodexBinary() -> String? {
        resolveBinary(
            "codex",
            extraCandidates: [
                "\(realHome)/.codex/packages/standalone/current/bin/codex",
                "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
                "/Applications/Codex.app/Contents/Resources/codex",
            ]
        )
    }

    private nonisolated static func resolveBinary(_ name: String, extraCandidates: [String]) -> String? {
        let dirs = [
            "\(realHome)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        let candidates = dirs.map { "\($0)/\(name)" } + extraCandidates
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func claudeTranscriptCWD(sessionID: String) -> String? {
        let projectsDir = URL(fileURLWithPath: "\(realHome)/.claude/projects", isDirectory: true)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) else { return nil }
        for folder in folders {
            let file = folder.appendingPathComponent("\(sessionID).jsonl")
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: 32 * 1024) else { continue }
            for line in String(decoding: data, as: UTF8.self).components(separatedBy: "\n") {
                guard let d = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let cwd = obj["cwd"] as? String, !cwd.isEmpty else { continue }
                return cwd
            }
        }
        return nil
    }
}

private final class AgentHubOneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            guard !done else { return false }
            done = true
            return true
        }
    }
}

// MARK: - Lightweight Official Codex App-Server Unix-Socket WebSocket JSON-RPC Client

/// Minimal RFC 6455 WebSocket-over-Unix-Domain-Socket JSON-RPC 2.0 client for `~/.codex/app-server-control/app-server-control.sock`.
/// Mirrors PinnaceHost's proven `CodexAppServer` handshake so Sharkode creates/resumes Codex threads with
/// `source = "vscode"` (100% visible in Codex Desktop's project sidebar) and releases writer locks immediately on turn completion.
private actor CodexAppServerClient {
    struct StartedTurn: Sendable {
        let threadID: String
        let turnID: String?
    }

    private static var defaultSocketPath: String {
        let user = NSUserName()
        let home = (!user.isEmpty && FileManager.default.fileExists(atPath: "/Users/\(user)"))
            ? "/Users/\(user)"
            : FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.codex/app-server-control/app-server-control.sock"
    }

    private static let proxyHealLock = NSLock()
    private static var lastProxyHealedSignature: String?

    private let socketPath: String
    private let codexBinary: String?
    private let queue = DispatchQueue(label: "Sharkode.CodexAppServerClient")
    private var connection: NWConnection?
    private var nextID: Int = 0
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var terminalWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var completedThreads = Set<String>()
    private var readerTask: Task<Void, Never>?

    init(codexBinary: String?, socketPath: String? = nil) {
        self.codexBinary = codexBinary
        self.socketPath = socketPath ?? Self.defaultSocketPath
    }

    func startOrResumeAndRunTurn(
        existingThreadID: String?,
        cwd: String,
        title: String?,
        prompt: String
    ) async throws -> StartedTurn {
        try await connect()
        let unloadAtOnce: [String: Any] = ["thread_unload_delay_secs": 0]
        let threadID: String

        if let existingThreadID, !existingThreadID.isEmpty {
            // When an immediately preceding turn just called `thread/unsubscribe` with
            // `thread_unload_delay_secs: 0`, the daemon may briefly reject `thread/resume`
            // with "is closing". Back off in 200 ms steps before surfacing an error.
            var lastResumeErr: Error?
            var resumed = false
            for attempt in 0..<6 {
                do {
                    _ = try await call("thread/resume", params: [
                        "threadId": existingThreadID,
                        "excludeTurns": true,
                        "config": unloadAtOnce,
                    ])
                    resumed = true
                    break
                } catch {
                    lastResumeErr = error
                    let lower = error.localizedDescription.lowercased()
                    let transientClosing = lower.contains("is closing")
                        || lower.contains("closing")
                        || lower.contains("unloading")
                        || lower.contains("shutting down")
                    guard transientClosing, attempt < 5 else { throw error }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            if !resumed, let lastResumeErr {
                throw lastResumeErr
            }
            threadID = existingThreadID
        } else {
            let started = try await call("thread/start", params: [
                "cwd": cwd,
                "config": unloadAtOnce,
            ])
            guard let threadObj = started["thread"] as? [String: Any],
                  let tid = threadObj["id"] as? String, !tid.isEmpty else {
                close()
                throw LinkError("Codex app-server 未返回新建线程 ID。")
            }
            threadID = tid
            if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanTitle.isEmpty {
                _ = try? await call("thread/name/set", params: [
                    "threadId": threadID,
                    "name": cleanTitle,
                ])
            }
        }

        do {
            let turnResp = try await call("turn/start", params: [
                "threadId": threadID,
                "input": [["type": "text", "text": prompt]],
            ])
            let turnID = ((turnResp["turn"] as? [String: Any])?["id"] as? String)
                ?? (turnResp["turnId"] as? String)
            return StartedTurn(threadID: threadID, turnID: turnID)
        } catch {
            _ = try? await call("thread/unsubscribe", params: ["threadId": threadID], timeoutSeconds: 3)
            close()
            throw error
        }
    }

    func steerTurn(threadID: String, expectedTurnID: String, prompt: String) async throws {
        _ = try await call("turn/steer", params: [
            "threadId": threadID,
            "expectedTurnId": expectedTurnID,
            "input": [["type": "text", "text": prompt]],
        ], timeoutSeconds: 10)
    }

    /// Waits for the turn on `threadID` to finish (or task cancellation), then immediately sends `thread/unsubscribe`
    /// so the daemon releases `~/.codex/thread-writer-locks/<threadID>.lock` via `thread_unload_delay_secs: 0`.
    /// If the primary WebSocket dropped mid-turn, falls back to a fresh one-shot `unsubscribeBestEffort` connection
    /// so no zombie writer lock is ever left behind.
    func waitForTurnCompletionAndRelease(threadID: String, expectedTurnID: String?) async {
        _ = expectedTurnID
        if !completedThreads.contains(threadID) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if completedThreads.contains(threadID) {
                        cont.resume()
                    } else {
                        terminalWaiters[threadID] = cont
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(threadID: threadID) }
            }
        }
        var released = false
        if connection != nil {
            if (try? await call("thread/unsubscribe", params: ["threadId": threadID], timeoutSeconds: 5)) != nil {
                released = true
            }
        }
        close()
        if !released {
            await Self.unsubscribeBestEffort(threadID: threadID)
        }
    }

    private func cancelWaiter(threadID: String) {
        terminalWaiters.removeValue(forKey: threadID)?.resume()
    }

    static func interruptBestEffort(threadID: String, turnID: String) async {
        let client = CodexAppServerClient(codexBinary: nil)
        defer { Task { await client.close() } }
        guard (try? await client.connect(allowDaemonStart: false)) != nil else { return }
        _ = try? await client.call("turn/interrupt", params: ["threadId": threadID, "turnId": turnID], timeoutSeconds: 5)
    }

    static func unsubscribeBestEffort(threadID: String) async {
        let client = CodexAppServerClient(codexBinary: nil)
        defer { Task { await client.close() } }
        guard (try? await client.connect(allowDaemonStart: false)) != nil else { return }
        _ = try? await client.call("thread/unsubscribe", params: ["threadId": threadID], timeoutSeconds: 5)
    }

    // MARK: Connection & WebSocket Framing

    private func connect(allowDaemonStart: Bool = true) async throws {
        if connection != nil { return }
        if allowDaemonStart, let codexBinary {
            await ensureDaemonProxyEnvironmentIfNeeded(binary: codexBinary)
        }
        do {
            try await handshake()
        } catch {
            guard allowDaemonStart, let codexBinary else { throw error }
            try await runDaemonControl(binary: codexBinary, subcommand: "start")
            try await handshake()
        }
    }

    /// If the user's Mac currently has a system proxy enabled (`CFNetworkCopySystemProxySettings`)
    /// while the standalone `--managed-daemon` Codex app-server was launched earlier WITHOUT any
    /// proxy env vars (which causes `responses_websocket` to time out for ~115 s before HTTP fallback),
    /// safely restart the idle managed daemon once with the system proxy environment injected.
    private func ensureDaemonProxyEnvironmentIfNeeded(binary: String) async {
        let sysProxy = AgentHubController.systemProxyEnvironment()
        guard let targetProxy = sysProxy["https_proxy"] ?? sysProxy["all_proxy"], !targetProxy.isEmpty else {
            return
        }
        guard let daemonPID = Self.findManagedCodexDaemonPID() else { return }
        let signature = "\(daemonPID)|\(targetProxy)"
        let alreadyChecked = Self.proxyHealLock.withLock { Self.lastProxyHealedSignature == signature }
        if alreadyChecked { return }

        if Self.processHasAnyProxyEnv(pid: daemonPID) {
            Self.proxyHealLock.withLock { Self.lastProxyHealedSignature = signature }
            return
        }
        // Never restart the managed daemon if it currently holds an active thread writer lock!
        if Self.managedDaemonHoldsAnyThreadLock(pid: daemonPID) {
            return
        }
        Self.proxyHealLock.withLock { Self.lastProxyHealedSignature = signature }
        try? await runDaemonControl(binary: binary, subcommand: "restart")
        try? await Task.sleep(for: .milliseconds(350))
        if let newPID = Self.findManagedCodexDaemonPID() {
            Self.proxyHealLock.withLock { Self.lastProxyHealedSignature = "\(newPID)|\(targetProxy)" }
        }
    }

    private static func findManagedCodexDaemonPID() -> pid_t? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains("app-server"),
                  trimmed.contains("--managed-daemon"),
                  !trimmed.contains("ChatGPT.app"),
                  !trimmed.contains("Codex.app") else { continue }
            if let firstToken = trimmed.split(whereSeparator: \.isWhitespace).first,
               let pidInt = Int32(firstToken), pidInt > 1 {
                return pid_t(pidInt)
            }
        }
        return nil
    }

    private static func processHasAnyProxyEnv(pid: pid_t) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["eww", "-o", "command=", "-p", "\(pid)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return true }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        let proxyKeys = ["https_proxy=", "HTTPS_PROXY=", "http_proxy=", "HTTP_PROXY=", "all_proxy=", "ALL_PROXY="]
        for token in text.split(whereSeparator: \.isWhitespace) {
            let s = String(token)
            if proxyKeys.contains(where: { s.hasPrefix($0) && s.count > $0.count }) {
                return true
            }
        }
        return false
    }

    private static func managedDaemonHoldsAnyThreadLock(pid: pid_t) -> Bool {
        let locksDir = URL(fileURLWithPath: "\(AgentHubController.realHome)/.codex/thread-writer-locks", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(at: locksDir, includingPropertiesForKeys: nil) else {
            return false
        }
        for file in files where file.pathExtension == "lock" && !file.lastPathComponent.hasPrefix(".") {
            let tid = file.deletingPathExtension().lastPathComponent
            if let holder = AgentHubReader.inspectSingleCodexThreadLock(threadID: tid),
               holder.pid == pid {
                return true
            }
        }
        return false
    }

    private func runDaemonControl(binary: String, subcommand: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binary)
            proc.arguments = ["app-server", "daemon", subcommand]
            proc.environment = AgentHubController.buildCleanNativeEnvironment(stripClaudeHost: false)
            let gate = AgentHubOneShotGate()
            let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                guard gate.claim() else { return }
                cont.resume(with: result)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8) {
                if proc.isRunning { proc.terminate() }
                finish(.success(()))
            }
            proc.terminationHandler = { _ in finish(.success(())) }
            do {
                try proc.run()
            } catch {
                finish(.failure(error))
            }
        }
    }

    private func handshake() async throws {
        let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.stateUpdateHandler = nil
                    cont.resume()
                case .waiting(let err), .failed(let err):
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }

        let wsKey = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let upgrade = "GET /rpc HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(wsKey)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { _ in })

        var head: [UInt8] = []
        let separator: [UInt8] = [13, 10, 13, 10]
        while head.firstRange(of: separator) == nil {
            head += try await Self.receiveChunk(conn)
        }
        let end = head.firstRange(of: separator)!.upperBound
        let headerText = String(decoding: head[..<end], as: UTF8.self)
        guard headerText.hasPrefix("HTTP/1.1 101") else {
            conn.cancel()
            throw LinkError("Codex app-server 拒绝 WebSocket 握手。")
        }

        connection = conn
        let trailing = Array(head[end...])
        readerTask = Task { [weak self] in
            await self?.readLoop(conn, initialBuffer: trailing)
        }

        _ = try await call("initialize", params: [
            "clientInfo": ["name": "sharkode", "version": "2"],
            "capabilities": ["experimentalApi": true],
        ], timeoutSeconds: 10)
        try sendRawJSON(["method": "initialized"], on: conn)
    }

    private func call(
        _ method: String,
        params: [String: Any],
        timeoutSeconds: Double = 15
    ) async throws -> [String: Any] {
        guard let conn = connection else {
            throw LinkError("Codex app-server 未连接。")
        }
        nextID += 1
        let reqID = nextID
        let payload: [String: Any] = ["id": reqID, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: payload)

        Task {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            self.expireRequest(reqID)
        }

        return try await withCheckedThrowingContinuation { cont in
            pending[reqID] = cont
            conn.send(content: Self.encodeClientFrame(opcode: 0x1, payload: Array(data)), completion: .contentProcessed { _ in })
        }
    }

    private func sendRawJSON(_ object: [String: Any], on conn: NWConnection) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        conn.send(content: Self.encodeClientFrame(opcode: 0x1, payload: Array(data)), completion: .contentProcessed { _ in })
    }

    private func expireRequest(_ id: Int) {
        pending.removeValue(forKey: id)?.resume(throwing: LinkError("Codex app-server 响应超时。"))
    }

    private func close() {
        readerTask?.cancel()
        readerTask = nil
        connection?.cancel()
        connection = nil
        for (_, cont) in pending {
            cont.resume(throwing: LinkError("Codex app-server 连接已关闭。"))
        }
        pending.removeAll()
        for (_, waiter) in terminalWaiters {
            waiter.resume()
        }
        terminalWaiters.removeAll()
    }

    private func readLoop(_ conn: NWConnection, initialBuffer: [UInt8]) async {
        var buffer = initialBuffer
        var fragments: [UInt8] = []
        do {
            while !Task.isCancelled {
                while let frame = Self.popFrame(from: &buffer, fragments: &fragments) {
                    switch frame {
                    case .text(let bytes):
                        handleMessage(Data(bytes))
                    case .ping(let bytes):
                        conn.send(content: Self.encodeClientFrame(opcode: 0xA, payload: bytes), completion: .contentProcessed { _ in })
                    case .close:
                        throw LinkError("Codex app-server 主动关闭连接。")
                    }
                }
                buffer += try await Self.receiveChunk(conn)
            }
        } catch {
            close()
        }
    }

    private func handleMessage(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        // JSON-RPC response to our call
        if let reqID = obj["id"] as? Int, obj["method"] == nil {
            let cont = pending.removeValue(forKey: reqID)
            if let errObj = obj["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? "Codex app-server 返回错误。"
                cont?.resume(throwing: LinkError(msg))
            } else {
                let result = (obj["result"] as? [String: Any]) ?? [:]
                cont?.resume(returning: result)
            }
            return
        }

        // Server-initiated RPC request (has both `id` and `method`) -> reject promptly so daemon never stalls waiting.
        if let serverReqID = obj["id"], obj["method"] is String, let conn = connection {
            let reply: [String: Any] = [
                "id": serverReqID,
                "error": ["code": -32603, "message": "Sharkode headless turn does not handle interactive daemon callbacks"],
            ]
            try? sendRawJSON(reply, on: conn)
            return
        }

        // Server-initiated notification -> watch for terminal turn events to release lock promptly
        if let method = obj["method"] as? String {
            let params = obj["params"] as? [String: Any]
            let tid = (params?["threadId"] as? String)
                ?? ((params?["thread"] as? [String: Any])?["id"] as? String)
                ?? ""
            let isTerminal = method == "turn/completed"
                || method == "turn/failed"
                || method == "turn/cancelled"
                || method == "thread/closed"
                || method == "error"
            if isTerminal && !tid.isEmpty {
                completedThreads.insert(tid)
                terminalWaiters.removeValue(forKey: tid)?.resume()
            }
        }
    }

    private enum WSFrame {
        case text([UInt8])
        case ping([UInt8])
        case close
    }

    private static func popFrame(from buffer: inout [UInt8], fragments: inout [UInt8]) -> WSFrame? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[0]
        let b1 = buffer[1]
        let shortLen = Int(b1 & 0x7F)
        let extraLenBytes = shortLen == 126 ? 2 : (shortLen == 127 ? 8 : 0)
        let masked = (b1 & 0x80) != 0
        let headerLen = 2 + extraLenBytes + (masked ? 4 : 0)
        guard buffer.count >= headerLen else { return nil }

        let payloadLen: Int = {
            if extraLenBytes == 0 { return shortLen }
            return buffer[2..<(2 + extraLenBytes)].reduce(0) { ($0 << 8) | Int($1) }
        }()
        guard buffer.count >= headerLen + payloadLen else { return nil }

        let rawPayload = Array(buffer[headerLen..<(headerLen + payloadLen)])
        let payload: [UInt8]
        if masked {
            let maskStart = headerLen - 4
            let mask = Array(buffer[maskStart..<headerLen])
            payload = rawPayload.enumerated().map { $1 ^ mask[$0 % 4] }
        } else {
            payload = rawPayload
        }
        let opcode = b0 & 0x0F
        let isFinal = (b0 & 0x80) != 0
        buffer.removeFirst(headerLen + payloadLen)

        switch opcode {
        case 0x8: return .close
        case 0x9: return .ping(payload)
        case 0xA: return popFrame(from: &buffer, fragments: &fragments)
        case 0x0, 0x1, 0x2:
            fragments.append(contentsOf: payload)
            guard isFinal else { return popFrame(from: &buffer, fragments: &fragments) }
            let out = fragments
            fragments.removeAll(keepingCapacity: true)
            return .text(out)
        default:
            return popFrame(from: &buffer, fragments: &fragments)
        }
    }

    private static func encodeClientFrame(opcode: UInt8, payload: [UInt8]) -> Data {
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        let lenBytes: [UInt8]
        if payload.count < 126 {
            lenBytes = [UInt8(0x80 | payload.count)]
        } else if payload.count < 65536 {
            lenBytes = [UInt8(0x80 | 126), UInt8((payload.count >> 8) & 0xFF), UInt8(payload.count & 0xFF)]
        } else {
            let n = UInt64(payload.count)
            var bytes: [UInt8] = [UInt8(0x80 | 127)]
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8((n >> shift) & 0xFF))
            }
            lenBytes = bytes
        }
        let masked = payload.enumerated().map { $1 ^ mask[$0 % 4] }
        return Data([0x80 | opcode] + lenBytes + mask + masked)
    }

    private static func receiveChunk(_ conn: NWConnection) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, err in
                if let err {
                    cont.resume(throwing: err)
                    return
                }
                guard let data, !data.isEmpty else {
                    cont.resume(throwing: LinkError("Codex app-server 连接已断开。"))
                    return
                }
                cont.resume(returning: Array(data))
            }
        }
    }
}
