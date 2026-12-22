import AppKit
import Foundation

// Minimal stub for AgentControls (defined in Mac/Desktop.swift) so this standalone test runner
// links directly against Shared/Protocol.swift, Shared/AgentHubProtocol.swift,
// Mac/AgentWatchInspector.swift, Mac/AgentHubReader.swift, and Mac/AgentHubController.swift.
enum AgentControls {
    static func watchIdentityTitle(name: String, bundleID: String, title: String) -> String {
        title.isEmpty ? name : title
    }
    static func agentName(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if lower.contains("antigravity") || lower.contains("codex") || lower.contains("claude") { return raw }
        return nil
    }
}

// Standalone, zero-privacy synthetic verification suite for the No-Video Official-Source Agent Hub.
// Runs cleanly on any developer Mac with zero hardcoded user paths, local session IDs, or private endpoints.

private var passed = 0
private var failed = 0

private func check(_ condition: @autoclosure () -> Bool, _ name: String, detail: String = "") {
    if condition() {
        passed += 1
        print("[PASS] \(name)")
    } else {
        failed += 1
        print("[FAIL] \(name)\(detail.isEmpty ? "" : " :: \(detail)")")
    }
}

@MainActor
private final class MockDesktopBridge: AgentHubDesktopBridge {
    var windows: [AgentHubReader.OpenDesktopWindow]
    var actions: [(window: String, action: String, text: String?)] = []
    var stopEscapes: [String] = []

    init(windows: [AgentHubReader.OpenDesktopWindow]) {
        self.windows = windows
    }

    func openAgentWindowsSnapshot(fresh: Bool) async -> [AgentHubReader.OpenDesktopWindow] {
        windows
    }

    func executeWatchAction(window: String, action: String, text: String?) async throws {
        actions.append((window, action, text))
    }

    func sendStopEscape(window: String) async throws {
        stopEscapes.append(window)
    }
}

@main
struct AgentHubTestRunner {
    @MainActor
    static func main() async {
        print("=== Sharkode Agent Hub Upstream Verification Suite ===")

        // 1. Dynamic home path expansion (zero hardcoded usernames)
        do {
            let expandedHome = AgentHubReader.expandUserPath("~")
            let expandedSub = AgentHubReader.expandUserPath("~/Projects/Alpha")
            check(expandedHome?.hasPrefix("/") == true && expandedHome != "~", "expandUserPath(~) resolves dynamically to absolute home")
            check(expandedSub == (expandedHome ?? "") + "/Projects/Alpha", "expandUserPath(~/...) expands prefix cleanly")
            check(AgentHubReader.expandUserPath("   ") == nil, "expandUserPath(whitespace) returns nil")
        }

        // 2. Multi-window precision scoring & zero cross-window misrouting
        do {
            let winAlpha = AgentHubReader.OpenDesktopWindow(
                id: "21292/101",
                appKey: "antigravity",
                title: "Agent Hub V2 — ProjectAlpha — Antigravity",
                pid: 21292,
                windowNumber: 101,
                documentPath: "/workspace/ProjectAlpha",
                workspaceHint: "ProjectAlpha",
                activeTabHints: ["Agent Hub V2"],
                isOnScreen: true,
                isMinimized: false,
                isMain: true,
                isFrontmost: true,
                zOrder: 1,
                width: 1480,
                height: 874
            )
            let winBeta = AgentHubReader.OpenDesktopWindow(
                id: "21292/102",
                appKey: "antigravity",
                title: "Layout Polish… — Antigravity",
                pid: 21292,
                windowNumber: 102,
                documentPath: "/workspace/ProjectBeta",
                workspaceHint: "ProjectBeta",
                activeTabHints: ["Layout Polish and Motion"],
                isOnScreen: true,
                isMinimized: false,
                isMain: false,
                isFrontmost: false,
                zOrder: 3,
                width: 1400,
                height: 860
            )
            let winGamma = AgentHubReader.OpenDesktopWindow(
                id: "21292/103",
                appKey: "antigravity",
                title: "Antigravity",
                pid: 21292,
                windowNumber: 103,
                documentPath: "/workspace/SandboxTool",
                workspaceHint: "SandboxTool",
                activeTabHints: ["Run Local Service"],
                isOnScreen: false,
                isMinimized: false,
                isMain: false,
                isFrontmost: false,
                zOrder: 7,
                width: 1280,
                height: 800
            )
            let allThree = [winAlpha, winBeta, winGamma]

            let m1 = AgentHubReader.matchWindow(
                provider: "antigravity",
                sessionID: "11111111-1111-4111-8111-111111111111",
                title: "Agent Hub V2",
                workspace: "ProjectAlpha",
                workspacePath: "/workspace/ProjectAlpha",
                candidates: allThree
            )
            check(m1?.id == "21292/101", "Multi-window (3 Antigravity): exact title + workspace matches win 101")

            let m2 = AgentHubReader.matchWindow(
                provider: "antigravity",
                sessionID: "22222222-2222-4222-8222-222222222222",
                title: "Layout Polish and Motion",
                workspace: "ProjectBeta",
                workspacePath: "/workspace/ProjectBeta",
                candidates: allThree
            )
            check(m2?.id == "21292/102", "Multi-window (3 Antigravity): truncated title + AX tab matches win 102")

            let m3 = AgentHubReader.matchWindow(
                provider: "antigravity",
                sessionID: "33333333-3333-4333-8333-333333333333",
                title: "Run Local Service",
                workspace: "SandboxTool",
                workspacePath: "/workspace/SandboxTool",
                candidates: allThree
            )
            check(m3?.id == "21292/103", "Multi-window (3 Antigravity): generic title disambiguated via AX tab + documentPath")

            let mStaleHint = AgentHubReader.matchWindow(
                provider: "antigravity",
                sessionID: "22222222-2222-4222-8222-222222222222",
                title: "Layout Polish and Motion",
                workspace: "ProjectBeta",
                workspacePath: "/workspace/ProjectBeta",
                hintWindowID: "21292/101",
                candidates: allThree
            )
            check(mStaleHint?.id == "21292/102", "Stale hintWindowID refreshes automatically to newly matched window")

            let mCold = AgentHubReader.matchWindow(
                provider: "antigravity",
                sessionID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                title: "Unrelated Historical Session",
                workspace: "ArchiveRepo",
                workspacePath: "/workspace/ArchiveRepo",
                candidates: [winAlpha],
                allowUniqueAppFallback: false
            )
            check(mCold == nil, "Cold unrelated session refuses to misroute onto active window")

            let dupA = AgentHubReader.OpenDesktopWindow(id: "7273/201", appKey: "claude", title: "ProjectAlpha — Claude", pid: 7273, isOnScreen: true, isMain: false, zOrder: 1, width: 1200, height: 800)
            let dupB = AgentHubReader.OpenDesktopWindow(id: "7273/202", appKey: "claude", title: "ProjectAlpha — Claude", pid: 7273, isOnScreen: true, isMain: false, zOrder: 2, width: 1200, height: 800)
            check(AgentHubReader.matchWindow(provider: "claude", title: "New Unmatched Topic", workspace: "ProjectAlpha", candidates: [dupA, dupB]) == nil, "Ambiguous same-workspace tie without hint returns nil")
            check(AgentHubReader.matchWindow(provider: "claude", title: "New Unmatched Topic", workspace: "ProjectAlpha", hintWindowID: "7273/202", candidates: [dupA, dupB])?.id == "7273/202", "Ambiguous same-workspace tie preserves valid hintWindowID")
        }

        // 3. submissionID idempotency (send & control)
        do {
            let controller = AgentHubController()
            let win = AgentHubReader.OpenDesktopWindow(
                id: "9999/501",
                appKey: "antigravity",
                title: "Idempotent Session — Antigravity",
                pid: 9999,
                isOnScreen: true,
                isMain: true,
                zOrder: 0,
                width: 1400,
                height: 860
            )
            let bridge = MockDesktopBridge(windows: [win])
            let subID = UUID()
            let req = AgentSendRequest(
                submissionID: subID,
                provider: "antigravity",
                sessionID: "11111111-2222-3333-4444-555555555555",
                text: "Hello idempotent",
                title: "Idempotent Session",
                boundWindowID: "9999/501"
            )
            let r1 = try? await controller.send(req, desktop: bridge)
            let r2 = try? await controller.send(req, desktop: bridge)
            check(r1?.ok == true && r1?.route == "desktop_gui", "First send routes to matched desktop_gui")
            check(r2?.ok == true && r2?.route == "idempotent_replay", "Duplicate submissionID returns idempotent_replay")
            check(bridge.actions.count == 1, "Idempotent replay executes action strictly once")

            let ctrlReq = AgentControlRequest(submissionID: UUID(), provider: "claude", sessionID: "22222222-3333-4444-5555-666666666666", action: "approve")
            let claudeBridge = MockDesktopBridge(windows: [
                AgentHubReader.OpenDesktopWindow(id: "7273/999", appKey: "claude", title: "Claude", pid: 7273, isOnScreen: true, isMain: true, zOrder: 0, width: 1200, height: 800)
            ])
            let c1 = try? await controller.control(ctrlReq, desktop: claudeBridge)
            let c2 = try? await controller.control(ctrlReq, desktop: claudeBridge)
            check(c1?.ok == true && c2?.route == "idempotent_replay" && claudeBridge.actions.count == 1, "Control submissionID idempotency executes once")
        }

        // 4. Claude --bg jobId extraction & 5x5 terminal state machine
        do {
            let parsedJob = AgentHubController.extractClaudeBgJobID(from: "backgrounded · 5f4ed8cc · ProjectAlpha\n  claude attach 5f4ed8cc")
            check(parsedJob == "5f4ed8cc", "Claude --bg stdout jobId extraction")

            check(AgentRunStatusMachine.apply(current: .completed, next: .running, sameTurn: true) == .completed, "5x5 state machine blocks completed -> running within same turn")
            check(AgentRunStatusMachine.apply(current: .completed, next: .waitingForUser, sameTurn: true) == .waitingForUser, "5x5 state machine allows completed -> waitingForUser refinement")
            check(AgentRunStatusMachine.apply(current: .completed, next: .running, sameTurn: false) == .running, "5x5 state machine allows new turn transition")
            check(AgentRunStatusMachine.apply(current: .failed, next: .completed, sameTurn: true) == .failed, "5x5 state machine protects failed terminal state")
        }

        // 5. Subagent filtering across Codex, Antigravity, and Claude
        do {
            check(
                AgentHubReader.isCodexSubagent(
                    dbSource: #"{"subagent":{"thread_spawn":{"parent_thread_id":"00000000-0000-4000-8000-000000000001","depth":1,"agent_nickname":"WorkerA"}}}"#,
                    attachedParentID: nil,
                    agentNickname: "WorkerA",
                    agentRole: nil,
                    title: ""
                ),
                "Codex subagent filter catches thread_spawn / agent_nickname"
            )
            check(
                AgentHubReader.isCodexSubagent(dbSource: #"{"subagent":{"other":"guardian"}}"#, attachedParentID: nil, agentNickname: nil, agentRole: nil, title: "Guardian review"),
                "Codex subagent filter catches guardian review"
            )
            check(
                AgentHubReader.isCodexSubagent(
                    dbSource: nil,
                    attachedParentID: nil,
                    agentNickname: nil,
                    agentRole: nil,
                    title: nil,
                    rolloutHeadLines: [#"{"type":"session_meta","payload":{"id":"sub-1","source":{"subagent":{"thread_spawn":{"depth":1}}},"agent_nickname":"WorkerA"}}"#]
                ),
                "Codex subagent filter catches rollout session_meta dict source"
            )
            check(
                !AgentHubReader.isCodexSubagent(dbSource: "vscode", attachedParentID: nil, agentNickname: nil, agentRole: nil, title: "Root Thread", rolloutHeadLines: [#"{"type":"session_meta","payload":{"id":"root-1","source":"vscode"}}"#]),
                "Codex subagent filter preserves normal top-level vscode thread"
            )

            check(AgentHubReader.isAntigravitySubagent(parentConversationID: "parent-1", nestingDepth: 1, agentName: "browser", source: ""), "Antigravity subagent filter catches child conversation")
            check(AgentHubReader.isAntigravitySubagent(parentConversationID: "", nestingDepth: 0, agentName: "research", source: ""), "Antigravity subagent filter catches named root subagent")
            check(!AgentHubReader.isAntigravitySubagent(parentConversationID: "", nestingDepth: 0, agentName: "", source: ""), "Antigravity subagent filter preserves normal root conversation")

            check(AgentHubReader.isClaudeSubagentTranscript(filename: "agent-a1b2c3.jsonl", headLines: []), "Claude subagent filter catches agent-*.jsonl filenames")
            check(AgentHubReader.isClaudeSubagentTranscript(filename: "abc.jsonl", headLines: [#"{"type":"user","isSidechain":true,"agentId":"sub-9"}"#]), "Claude subagent filter catches isSidechain / agentId")
            check(AgentHubReader.isClaudeSystemNoisePrompt("<task-notification><task-id>t1</task-id></task-notification>"), "Claude noise filter strips <task-notification>")
            check(!AgentHubReader.isClaudeSubagentTranscript(filename: "root.jsonl", headLines: [#"{"type":"user","isSidechain":false}"#]), "Claude subagent filter preserves normal root transcript")
        }

        // 6. Image placeholder stripping, extraction, JPEG thumbnail compression & KMP timeline merge
        do {
            let tinyPNGBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2d8AAAAASUVORK5CYII="

            let cleanedClaude = AgentHubReader.cleanUserPromptImagePlaceholders(
                "<system-reminder>\nhidden\n</system-reminder>\n[Image #1] Verify clean image and text split\n[Image: source: /tmp/claude-fixture/1.png]"
            )
            check(cleanedClaude == "Verify clean image and text split", "Claude image placeholder & system-reminder stripping yields clean text")

            let cleanedPasted = AgentHubReader.cleanUserPromptImagePlaceholders("<pasted_content id=\"f1\">\nBody text\n</pasted_content>")
            check(cleanedPasted == "Body text", "Claude <pasted_content> wrapper stripped while keeping body")

            let claudeObj: [String: Any] = [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "[Image #1] Please inspect this screenshot"],
                        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": tinyPNGBase64]]
                    ]
                ]
            ]
            let claudeTurn = AgentHubReader.extractClaudeUserTurn(claudeObj)
            check(claudeTurn.text == "Please inspect this screenshot" && claudeTurn.imageSources.count == 1, "Claude user turn extracts clean text + embedded base64 image")

            let codexPayload: [[String: Any]] = [
                ["type": "input_text", "text": "\n# Files mentioned by the user:\n\n## codex-clipboard-fixture.png: /tmp/codex-clipboard-fixture.png"],
                ["type": "input_text", "text": "<image name=[Image #1] path=\"/tmp/codex-clipboard-fixture.png\">"],
                ["type": "input_image", "image_url": "data:image/png;base64,\(tinyPNGBase64)"],
                ["type": "input_text", "text": "</image>"],
                ["type": "input_text", "text": "Check this layout"]
            ]
            let codexParsed = AgentHubReader.extractCodexUserContent(codexPayload)
            check(codexParsed.text == "Check this layout" && codexParsed.imageSources.count == 1, "Codex user content extracts clean text + data-URL input_image")

            let encoded = AgentHubReader.encodeFeedImage(source: .base64(mediaType: "image/png", data: tinyPNGBase64), id: "t-img-0")
            check(encoded != nil && encoded?.mediaType == "image/jpeg" && encoded?.width == 1 && encoded?.height == 1, "ImageIO encoder produces compact JPEG AgentFeedImage from base64")

            let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("sharkode-hub-\(UUID().uuidString).png")
            if let pngData = Data(base64Encoded: tinyPNGBase64) {
                try? pngData.write(to: tmpFile)
                defer { try? FileManager.default.removeItem(at: tmpFile) }
                let fromFile = AgentHubReader.encodeFeedImage(source: .filePath(mediaType: "image/png", path: tmpFile.path), id: "t-img-file")
                check(fromFile != nil && fromFile?.mediaType == "image/jpeg", "ImageIO encoder produces JPEG AgentFeedImage from local file")
            }

            check(AgentTimelineMerger.combineText("Alpha\n\nBeta", "Beta Gamma") == "Alpha\n\nBeta Gamma", "KMP suffix-prefix overlap deduplicates replayed text")
            if let img = encoded {
                let merged = AgentTimelineMerger.merge(
                    existing: [AgentFeedItem(id: "u1", kind: "user", state: "done", text: "hi", images: [img])],
                    incoming: [AgentFeedItem(id: "u1", kind: "user", state: "done", text: "hi", images: nil)],
                    reset: false
                )
                check(merged.first?.images?.count == 1, "AgentTimelineMerger preserves existing images across incremental updates")
            }
        }

        // 7. Protocol backward compatibility & Codable round-trip
        do {
            let legacyJSON = #"{"id":"claude:abc","provider":"claude","providerName":"Claude","sessionID":"abc","title":"Legacy","preview":"Hi","status":"idle","updatedAt":1700000000,"isLiveDesktopHosted":false}"#
            let decoded = try? JSONDecoder().decode(AgentSessionSummary.self, from: Data(legacyJSON.utf8))
            check(decoded?.id == "claude:abc" && decoded?.occupancy == nil && decoded?.workspacePath == nil, "AgentSessionSummary backward-compatible decoding")

            let reqs: [Request] = [
                .agentSessions(nil, 40),
                .agentFeed("codex", "sess-1", 0),
                .agentSend(AgentSendRequest(submissionID: UUID(), provider: "claude", sessionID: nil, text: "hi", workspacePath: "/workspace/ProjectAlpha", forkFromSessionID: "00000000-1111-4222-8333-444444444444")),
                .agentControl(AgentControlRequest(submissionID: UUID(), provider: "antigravity", sessionID: "sess-1", action: "stop")),
            ]
            var allRoundTripped = true
            for r in reqs {
                guard let data = try? JSONEncoder().encode(r),
                      (try? JSONDecoder().decode(Request.self, from: data)) != nil else {
                    allRoundTripped = false
                    break
                }
            }
            check(allRoundTripped, "All 4 Agent Hub Request wire cases Codable round-trip cleanly")
        }

        // 8. Generic macOS system proxy detection & environment merging (zero hardcoded ports)
        do {
            let noProxy = AgentHubController.systemProxyEnvironment(from: [:])
            check(noProxy.isEmpty, "systemProxyEnvironment returns empty map when no macOS proxy is enabled")

            let httpProxy = AgentHubController.systemProxyEnvironment(from: [
                kCFNetworkProxiesHTTPEnable as String: 1,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: 8118,
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: 8443,
                kCFNetworkProxiesExceptionsList as String: ["localhost", "*.local"],
            ])
            check(httpProxy["HTTP_PROXY"] == "http://127.0.0.1:8118" && httpProxy["HTTPS_PROXY"] == "http://127.0.0.1:8443", "systemProxyEnvironment parses dynamic HTTP/HTTPS proxy host & port")
            check(httpProxy["ALL_PROXY"] == "http://127.0.0.1:8443", "systemProxyEnvironment populates ALL_PROXY from active HTTPS/HTTP proxy")
            check((httpProxy["NO_PROXY"] ?? "").contains("localhost") && (httpProxy["NO_PROXY"] ?? "").contains("*.local"), "systemProxyEnvironment merges system ExceptionsList into NO_PROXY")

            let socksIPv6 = AgentHubController.systemProxyEnvironment(from: [
                kCFNetworkProxiesSOCKSEnable as String: 1,
                kCFNetworkProxiesSOCKSProxy as String: "::1",
                kCFNetworkProxiesSOCKSPort as String: 1080,
            ])
            check(socksIPv6["ALL_PROXY"] == "socks5h://[::1]:1080", "systemProxyEnvironment brackets IPv6 SOCKS proxy host")

            let mergedEnv = AgentHubController.buildCleanNativeEnvironment(
                stripClaudeHost: true,
                baseEnv: [
                    "HTTPS_PROXY": "http://10.0.0.5:3128",
                    "CLAUDECODE": "1",
                    "ANTHROPIC_API_KEY": "sk-dummy",
                ],
                systemProxyOverride: httpProxy
            )
            check(
                mergedEnv["HTTPS_PROXY"] == "http://10.0.0.5:3128"
                    && mergedEnv["HTTP_PROXY"] == "http://127.0.0.1:8118"
                    && mergedEnv["CLAUDECODE"] == nil
                    && mergedEnv["ANTHROPIC_API_KEY"] == nil,
                "buildCleanNativeEnvironment respects explicit user proxy while stripping host Claude env"
            )
        }

        // 9. Claude zero-lock background bootstrap state inspection & release state machine
        do {
            let tmpClaudeDir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-bg-state-\(UUID().uuidString)", isDirectory: true)
            let jobDir = tmpClaudeDir.appendingPathComponent("jobs/abcd1234", isDirectory: true)
            try? FileManager.default.createDirectory(at: jobDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpClaudeDir) }

            let stateJSON = """
            {
              "state": "blocked",
              "inFlight": { "tasks": 0, "queued": 0 },
              "tokens": 182,
              "sessionId": "abcd1234-1111-2222-3333-444455556666"
            }
            """
            try? stateJSON.write(to: jobDir.appendingPathComponent("state.json"), atomically: true, encoding: .utf8)
            try? "{\"state\":\"blocked\",\"text\":\"ok\"}\n".write(to: jobDir.appendingPathComponent("timeline.jsonl"), atomically: true, encoding: .utf8)

            let parsed = AgentHubController.inspectClaudeBgJobState(jobID: "abcd1234", claudeDir: tmpClaudeDir)
            check(
                parsed?.state == "blocked"
                    && parsed?.inFlightTasks == 0
                    && parsed?.tokens == 182
                    && parsed?.timelineLines == 1
                    && parsed?.sessionID == "abcd1234-1111-2222-3333-444455556666"
                    && parsed?.hasMCPApprovalBlock == false,
                "inspectClaudeBgJobState parses official jobs/<id>/state.json and timeline.jsonl"
            )

            // Startup initial blocked state (0 tokens, 0 timeline) must NOT trigger premature release.
            let initialBlocked = AgentHubController.ClaudeBgJobState(
                state: "blocked", inFlightTasks: 0, tokens: 0, timelineLines: 0, sessionID: nil, hasMCPApprovalBlock: false
            )
            check(
                !AgentHubController.shouldReleaseClaudeBgJob(
                    jobState: initialBlocked, liveStatus: "idle", turnFinishedOnDisk: false,
                    sawBusyOrWorking: false, idleAfterBusyPolls: 0, elapsedSeconds: 2
                ),
                "shouldReleaseClaudeBgJob never kills initial startup blocked state before output arrives"
            )

            // Working / busy state must NOT trigger release.
            let workingState = AgentHubController.ClaudeBgJobState(
                state: "working", inFlightTasks: 1, tokens: 50, timelineLines: 1, sessionID: nil, hasMCPApprovalBlock: false
            )
            check(
                !AgentHubController.shouldReleaseClaudeBgJob(
                    jobState: workingState, liveStatus: "busy", turnFinishedOnDisk: true,
                    sawBusyOrWorking: true, idleAfterBusyPolls: 5, elapsedSeconds: 10
                ),
                "shouldReleaseClaudeBgJob refuses to release while state=working or liveStatus=busy"
            )

            // Settled state with output triggers immediate release even if liveStatus was transiently nil (spare transition).
            check(
                AgentHubController.shouldReleaseClaudeBgJob(
                    jobState: parsed, liveStatus: nil, turnFinishedOnDisk: false,
                    sawBusyOrWorking: false, idleAfterBusyPolls: 0, elapsedSeconds: 6
                ),
                "shouldReleaseClaudeBgJob releases immediately once state.json reports settled output (even if live session map lagged)"
            )

            // Interactive MCP approval block releases after grace window instead of leaking a 61-minute lock.
            let mcpBlocked = AgentHubController.ClaudeBgJobState(
                state: "blocked", inFlightTasks: 0, tokens: 0, timelineLines: 0, sessionID: nil, hasMCPApprovalBlock: true
            )
            check(
                AgentHubController.shouldReleaseClaudeBgJob(
                    jobState: mcpBlocked, liveStatus: "idle", turnFinishedOnDisk: false,
                    sawBusyOrWorking: false, idleAfterBusyPolls: 0, elapsedSeconds: 10
                ),
                "shouldReleaseClaudeBgJob releases headless daemon stuck on mcpApprovalBlock after grace window"
            )
        }

        print("=== Summary: passed=\(passed) failed=\(failed) ===")
        exit(failed == 0 ? 0 : 1)
    }
}
