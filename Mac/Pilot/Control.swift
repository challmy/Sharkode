import Carbon.HIToolbox
import SwiftUI

@MainActor final class LiveControl: ObservableObject {
  let manager = WindowManager()
  @Published var liveProfile: GeminiProfile?
  var usingLive: Bool { liveProfile?.enabled == true }
  private var session: GeminiLive?
  private var connecting: Task<Void, Never>?
  private var audioPipe: AsyncThrowingStream<Data, Error>.Continuation?
  @Published var liveWindow = ""
  @Published private(set) var continuous = false
  var modeTitle: String {
    if usingLive { return "实时控制 · " + (liveProfile?.model ?? "") }
    return (cloudListening ? "阿里云听写" : "本机听写") + " · " + writer.model
  }
  func checkModel() {
    guard !listening && !requesting && !active && !demo else { return }
    run {
      let start = Date()
      if let profile = self.liveProfile, profile.enabled {
        self.status = "正在测试 Live 会话…"
        let link = try GeminiLink(profile)
        defer { link.close() }
        try await link.connect()
        try Task.checkCancellation()
        self.log("Live 会话已建立。点麦克风开始。")
      } else {
        let api = try Service(
          address: self.writer.address, model: self.writer.model, key: self.writer.key,
          wire: self.writer.wire, stream: self.writer.stream)
        self.status = "正在测试视觉模型…"
        try await PilotModelProbe.check(api) { state in
          if !Task.isCancelled { self.status = state }
        }
        try Task.checkCancellation()
        self.log("识图通过 · " + String(format: "%.1f", -start.timeIntervalSinceNow) + " 秒。点麦克风开始。")
      }
    }
  }
  func configure(_ profile: PilotProfile) throws {
    try profile.apply(to: writer)
    continuous = true
    vision = true
    interpret = true
    followFront()
    status = "试着说「打开计算器」，或在输入框里打字。"
  }
  func forgetProfile() {
    stop()
    continuous = false
    interpret = false
    vision = false
    writer.key = ""
    writer.model = ""
    writer.address = ""
    writer.cloud = false
  }
  let captions = Captions()
  private let wordFlow = WordFlow()
  private let workbench = PilotWorkbench()
  private let research = ResearchSession()
  private struct WebTurn {
    let goal: String
    let brief: PilotWorkspace.Brief
    let time = ContinuousClock.now
    var pages: [PilotWorkspace.Source] = []
    var completed = false
  }
  private var webTurn: WebTurn?
  private var lastPlayer: (String, ContinuousClock.Instant)?
  private(set) var localAnswer: String?
  private var needsLevel = false
  private var systemTarget:
    (target: SystemOrder.Target, time: ContinuousClock.Instant, asking: Bool)?
  @Published var captionsOn = false
  @Published var needsAccess = false
  private var lastAudio: ContinuousClock.Instant?
  private var voice = SpokenTurn()
  private var ignoreCloudClip = false
  private var pausedPrefix: String?
  private var pausedContext: PilotTurn?
  @Published private(set) var waitingForSpeech = false
  @Published private(set) var performedSteps = 0
  @Published private(set) var startedAt: Date?
  @Published private(set) var hasResult = false
  private var resultExpiry: Task<Void, Never>?
  let badgePanel = PilotBadgePanel()
  let compact = CompactPilot()
  @Published private(set) var compactMode = false
  @Published private(set) var hasPendingSpeech = false
  func compactPanel() {
    guard !compactMode, !writing, !demo, let panel else { return }
    compactMode = true
    badgePanel.show(nil)
    compact.present(self, sheet: panel)
    if compact.window == nil { compactMode = false }
  }
  func expandPanel() {
    compact.close(restore: true)
    compactMode = false
    bringBack()
  }
  var signal: PilotSignal {
    if active || (usingLive && listening && ["正在操作", "正在思考"].contains(status)) {
      if status == "正在等模型响应" { return .waitingModel }
      if status == "正在核对结果" { return .checking }
      if status == "正在找入口" { return .exploring }
      return status == "正在操作" ? .acting : .thinking
    }
    if waitingForSpeech { return .continuing }
    if revising { return .revising }
    if !preparingName.isEmpty { return .preparing }
    if needsLevel || question != nil
      || (clarification.map { $0.at.duration(to: .now) < .seconds(60) } ?? false)
    {
      return .needsInput
    }
    if hasResult { return error ? (performedSteps > 0 ? .unverified : .failed) : .ended }
    if hearingPhase == "正在实时转写" || hearingPhase == "正在合并语音" { return .transcribing }
    return .listening
  }
  func badge(inFront: Bool, enabled: Bool) -> PilotBadge? {
    guard enabled, !compactMode, !inFront, !captionsOn, !demo, !writing,
      listening || active || hasResult
    else { return nil }
    let phase = signal
    return PilotBadge(
      signal: phase, count: active || hasResult ? performedSteps : 0,
      started: active ? startedAt : nil)
  }
  @Published private(set) var preparingName = ""
  @Published private(set) var revising = false
  private var preparation: VoicePreparation?
  private let remotePreview = SpeechPreview<VoicePreparation>()
  func previewRemoteSpeech(_ words: String) {
    captions.transcript(words)
    remotePreview.update(words) { [weak self] text in
      guard let self, self.remoteStop != nil, !self.active, self.vision, self.interpret,
        self.targetMode != .whiteboard, self.question == nil, self.clarification == nil
      else { return nil }
      let candidate = VoicePreparation(text, target: self.targetMode, pinned: self.selected, manager: self.manager)
      await candidate.driver?.prepareCapture()
      return candidate
    }
  }
  func discardRemoteSpeech() { remotePreview.cancel() }
  func commitRemoteSpeech(_ text: String) {
    if let candidate = remotePreview.consume(text), candidate.target == targetMode,
      question == nil, clarification == nil, candidate.driver?.valid() != false {
      preparation = candidate
    }
    receive(text, final: true)
  }
  private var prepareVoice: Task<Void, Never>?
  private var committedClause = ""
  private var earlyLaunch: (app: Launch, origin: WindowRef?, job: Task<Void, Error>)?
  private var runningGoal = ""
  private var plannedDriver: WindowDriver?
  private func clearPreparation() {
    remotePreview.cancel()
    prepareVoice?.cancel()
    prepareVoice = nil
    hasPendingSpeech = false
    preparation = nil
    preparingName = ""
    committedClause = ""
    earlyLaunch?.job.cancel()
    earlyLaunch = nil
    revising = false
    plannedDriver = nil
  }
  private func prepare(_ text: String, final: Bool) {
    guard continuous, !usingLive, !demo, !active, question == nil, clarification == nil,
      targetMode != .whiteboard, !text.isEmpty, text.count <= 800
    else { return }
    prepareVoice?.cancel()
    if preparation?.transcript != text { preparation = nil }
    prepareVoice = Task { [weak self] in
      if !final {
        do { try await Task.sleep(for: .milliseconds(95)) } catch { return }
      }
      guard let self, self.listening, !Task.isCancelled, self.voice.text == text else { return }
      let preview = VoicePreparation(
        text, target: self.targetMode, pinned: self.selected, manager: self.manager)
      self.preparation = preview
      self.preparingName = preview.application?.rawValue ?? preview.driver?.ref.name ?? ""
      guard self.targetMode == .automatic, self.earlyLaunch == nil, !self.revising,
        let app = VoicePreparation.launchClause(committed: self.committedClause, current: text),
        let path = app.path, let id = Bundle(path: path)?.bundleIdentifier, WindowRef.supported(id)
      else { return }
      self.earlyLaunch = (
        app, ForegroundTarget.resolve(WindowRef.list(includingProtected: true)),
        Task { [weak self] in
          try Task.checkCancellation()
          guard let self, self.listening else { throw CancellationError() }
          try await self.open(app)
        }
      )
    }
  }
  private func supersedeIfNeeded(_ value: String, final: Bool) {
    guard active, !demo, !usingLive, !spokenOnce.recentlyHeard(value),
      !Command.fragment(value), !["嗯", "啊", "呃", "那个"].contains(value)
    else { return }
    let correction = ["不对", "错了", "不是", "换成", "改成", "先别", "不要", "等等", "等一下"].contains(
      where: value.hasPrefix)
    guard correction || (final || value.count >= 3) && !runningGoal.hasPrefix(value) else { return }
    // Cancel on the first meaningful hypothesis, not after endpointing. The
    // old turn remains marked unfinished so a correction cannot replay it.
    cancelWork(keepCursor: listening)
    binding?.cancel()
    binding = nil
    pendingWindow = nil
    revising = true
    status = "已停下，正在听你的补充"
    error = false
  }
  private var commitSpeech: Task<Void, Never>?
  private func clearVoice() {
    clearPreparation()
    commitSpeech?.cancel()
    commitSpeech = nil
    waitingForSpeech = false
    voice = SpokenTurn()
    lastAudio = nil
  }
  private func heard(_ raw: String, final: Bool) {
    guard listening, !writing else { return }
    var value = Command.trim(raw)
    if ignoreCloudClip && value.hasSuffix("停止操作") {
      stop()
      return
    }
    if ignoreCloudClip {
      // Cumulative cloud ASR can extend a partial "等一下" into a correction.
      // Never treat an unrelated late transcript from a cancelled job as input.
      defer {
        if final {
          ignoreCloudClip = false
          pausedPrefix = nil
          pausedContext = nil
        }
      }
      guard let prefix = pausedPrefix, value.hasPrefix(prefix) else { return }
      value = Command.trim(String(value.dropFirst(prefix.count)))
      guard ["不对", "换成", "改成", "应该是", "我要的是"].contains(where: value.hasPrefix) else { return }
      completedTurn = pausedContext
      revising = true
    }
    if Command.stopPhrase(value) {
      if cloudListening && !final {
        ignoreCloudClip = true
        pausedPrefix = value
        pausedContext = completedTurn
      }
      receive(value, final: final)
      return
    }
    if value.isEmpty {
      if final {
        clearVoice()
        input = ""
        captions.transcript("")
      }
      return
    }
    supersedeIfNeeded(value, final: final)
    commitSpeech?.cancel()
    waitingForSpeech = false
    hasResult = false
    voice.update(value, final: final)
    input = voice.text
    hasPendingSpeech = true
    if final && committedClause.isEmpty { committedClause = value }
    prepare(input, final: final)
    captions.transcript(input)
    if cloudListening && !final { return }
    commitSpeech = Task { [weak self] in
      while let self, self.listening, !Task.isCancelled {
        let due = self.voice.deadline(lastAudio: self.lastAudio, cloud: self.cloudListening)
        if due > .now {
          do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
          continue
        }
        guard !self.voice.awaitingClip, !self.voice.text.isEmpty else { return }
        let sentence = self.voice.text
        let partial = !self.voice.finalized
        if partial { self.mic.renew() }
        if self.voice.needsContinuation {
          self.voice.holdForContinuation()
          self.waitingForSpeech = true
          // A new clip cancels this task before its first transcript arrives.
          do { try await Task.sleep(for: .seconds(6)) } catch { return }
          guard !Task.isCancelled, self.listening else { return }
          self.clearVoice()
          self.input = ""
          self.captions.transcript("")
          if !self.active { self.log("没听到后半句，刚才那句没有执行。") }
          return
        }
        self.voice = SpokenTurn()
        self.lastAudio = nil
        self.commitSpeech = nil
        if Command.fragment(sentence) {
          self.clearPreparation()
          self.status = "正在听，请继续说。"
          return
        }
        self.receive(sentence, final: true)
        return
      }
    }
  }
  let cursor = VirtualCursor()
  let pad = Pad()
  let mic = Dictation()
  private var speechDeviceToken: String?
  @Published private(set) var speechBound = false
  func syncSpeechBinding(_ account: CloudAccount?) {
    let token = SpeechGateway.deviceToken(account)
    guard speechDeviceToken != token else { return }
    if !usingLive && cloudListening && (listening || requesting) { stop() }
    speechDeviceToken = token
    speechBound = token != nil
  }
  @Published private(set) var cloudListening = false
  func setCloudListening(_ enabled: Bool) {
    guard !listening && !requesting else { return }
    cloudListening = enabled
    status = cloudListening ? "已选择阿里云实时识别，点麦克风开始。" : "已切换到本机听写。"
  }
  let writer = Workspace()
  @Published var input = ""
  @Published var listening = false {
    didSet { if listening { cursor.begin() } else if !active { cursor.stop() } }
  }
  @Published private(set) var hearingPhase = "正在听"
  @Published var requesting = false
  @Published var volume = 0.0
  @Published var vision = false
  @Published var interpret = false
  @Published var includeApps = false
  @Published private(set) var question: AppQuestion?
  private var lastChoice: Task<Void, Never>?
  private func askApp(_ choices: [Launch]) {
    let q = AppQuestion(choices)
    retainQuestion(q)
    log(q.prompt)
  }
  private func retainQuestion(_ q: AppQuestion) {
    question = q
    lastChoice?.cancel()
    lastChoice = Task { [weak self] in
      try? await Task.sleep(until: q.at.advanced(by: .seconds(25)), clock: .continuous)
      guard !Task.isCancelled, let self, self.question?.at == q.at else { return }
      self.question = nil
      if self.status == q.prompt { self.status = "可以直接说新的指令。" }
    }
  }
  func chooseApp(_ index: Int) {
    guard let q = question, q.options.indices.contains(index),
      q.at.duration(to: .now) < .seconds(25)
    else { return }
    receive("第" + String(index + 1) + "个", final: true)
  }
  @Published var status = "可以说「打开白板，输入你好」"
  @Published var error = false
  @Published var active = false
  @Published var demo = false
  @Published var selected: WindowRef?
  @Published private(set) var targetMode: PilotTarget = .automatic
  @Published private(set) var front: WindowRef?
  var targetLabel: String {
    switch targetMode {
    case .whiteboard: return "Pilot 白板"
    case .pinned: return selected?.label ?? pendingWindow?.rawValue ?? "窗口已关闭"
    case .automatic:
      if usingLive || (interpret && vision) {
        return "自动跟随 · " + ((active ? selected : front)?.name ?? front?.name ?? "等待前台窗口")
      }
      return selected?.label ?? "Pilot 白板"
    }
  }
  func followFront() {
    binding?.cancel()
    pendingWindow = nil
    clarification = nil
    completedTurn = nil
    targetMode = .automatic
    manager.remember(nil)
    selected = nil
    refresh()
  }
  @Published var windows = [WindowRef]()
  @Published var writing = false
  private var completedTurn: PilotTurn?
  private var clarification:
    (window: WindowRef, goal: String, question: String, at: ContinuousClock.Instant)?
  private func taskDriver(_ app: Launch?) async throws -> WindowDriver {
    var awaitingLaunch = pendingWindow != nil
    if let app,
      manager.recent != app
        || (pendingWindow == nil && targetMode == .automatic
          && manager.running(app)?.isActive != true)
        || (pendingWindow == nil
          && (selected == nil || (targetMode == .automatic && selected?.unchanged() == false)))
    {
      try await open(app)
      awaitingLaunch = true
    }
    if app == nil && pendingWindow == nil && targetMode == .automatic && vision {
      refresh()
      selected = front
      if let selected { manager.remember(selected) }
    }
    if !AXIsProcessTrusted() {
      needsAccess = true
      throw LabError("请在辅助功能中允许 Sharkode Host 操作目标窗口。")
    }
    if vision && !CGPreflightScreenCaptureAccess() {
      throw LabError("请在屏幕录制中允许 Sharkode Host 读取目标窗口。")
    }
    try await waitForTarget()
    try Task.checkCancellation()
    guard var ref = selected else { throw LabError("请选择要操作的窗口，或说出应用名。") }
    if let app, manager.running(app)?.processIdentifier != ref.pid { throw LabError("目标应用已变化。") }
    if awaitingLaunch && targetMode == .automatic {
      let driver = try await WindowDriver.launched(from: ref)
      try Task.checkCancellation()
      guard selected == ref, targetMode == .automatic else { throw LabError("目标窗口已切换。") }
      selected = driver.ref
      return driver
    }
    if let updated = WindowRef.list().first(where: {
      $0.id == ref.id && $0.pid == ref.pid && $0.bundle == ref.bundle
    }) {
      ref = updated
      selected = updated
    }
    if let prepared = plannedDriver, prepared.ref == ref, prepared.valid() { return prepared }
    return try WindowDriver(ref)
  }
  private var materialFolders: [String: URL] {
    ["桌面": .desktopDirectory, "文稿": .documentsDirectory, "下载": .downloadsDirectory]
  }

  private func restoreOrigin(_ origin: WindowRef, taskID: UUID) async throws -> WindowDriver {
    guard epoch == taskID, targetMode == .automatic,
      let ref = WindowRef.list().first(where: { origin.sameWindow(as: $0) }) else {
      throw LabError("原窗口已关闭或发生变化，未切换到其他同名窗口")
    }
    let next = try WindowDriver(ref)
    try await next.activate()
    try Task.checkCancellation()
    guard epoch == taskID, targetMode == .automatic, next.valid() || next.dialog() != nil else { throw CancellationError() }
    selected = next.ref
    manager.remember(next.ref)
    return next
  }

  private func desktopTools(
    _ goal: String, surface: MacSurface, taskID: UUID
  ) -> PilotWorkbench.Turn? {
    guard targetMode == .automatic, !demo, !usingLive else { return nil }
    let origin = surface.driver.ref
    var targetBundles = [String: String]()
    let targets = Launch.catalog.mentioned(in: goal).filter { name in
      guard let path = Launch.resolve(name)?.path, let bundle = Bundle(path: path)?.bundleIdentifier,
        bundle != origin.bundle, WindowRef.supported(bundle) else { return false }
      targetBundles[name] = bundle
      return true
    }
    var showCreated: ((URL) async throws -> Void)?
    let namedEditor = Launch.parse(goal)?.0 ?? VisualRoute.scopedApplication(goal)
    if let path = namedEditor?.path, let editor = Bundle(path: path),
      editor.bundleIdentifier == origin.bundle, WindowRef.supported(origin.bundle),
      let types = editor.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]],
      types.contains(where: { ($0["CFBundleTypeRole"] as? String) == "Editor" })
    {
      showCreated = { file in
        guard self.epoch == taskID, self.targetMode == .automatic,
          surface.driver.ref.sameWindow(as: origin) else { throw CancellationError() }
        let next = try await self.wordFlow.open(file, with: editor.bundleURL)
        try Task.checkCancellation()
        guard self.epoch == taskID, next.ref.bundle == origin.bundle else { throw CancellationError() }
        try surface.replaceDriver(next)
        self.selected = next.ref
        self.manager.remember(next.ref)
      }
    }
    let host = PilotWorkbench.Host(
      targets: targets, initialWindow: surface.driver.ref, targetBundles: targetBundles,
      windows: { WindowRef.list() },
      focus: { choice in
        try surface.checkWhilePlanning()
        let next = try await self.restoreOrigin(choice, taskID: taskID)
        try surface.replaceDriver(next)
      },
      native: { request in
        guard self.epoch == taskID, self.targetMode == .automatic else { throw CancellationError() }
        try surface.checkWhilePlanning()
        switch request {
        case .setting(let order): return try await self.adjust(order)
        case .lookup(let query): return try query.perform()
        }
      },
      activate: { name in
        guard self.epoch == taskID, self.targetMode == .automatic,
          let app = Launch.resolve(name), let path = app.path,
          let bundle = Bundle(path: path)?.bundleIdentifier,
          WindowRef.supported(bundle), bundle != surface.driver.ref.bundle
        else { throw LabError("应用名称不够明确或当前应用已打开，未切换") }
        let next = try await self.taskDriver(app)
        try Task.checkCancellation()
        guard self.epoch == taskID, self.targetMode == .automatic,
          next.ref.bundle == bundle, next.app.isActive
        else { throw LabError("应用已变化，未继续操作") }
        try surface.replaceDriver(next)
        self.selected = next.ref
      },
      restore: {
        let next = try await self.restoreOrigin(origin, taskID: taskID)
        try surface.replaceDriver(next)
      },
      selection: { try surface.selectedText() },
      insert: { try await surface.insertMaterial($0, in: $1) },
      folders: materialFolders,
      register: { url, bytes in
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else {
          throw LabError("文件已保存，未找到关联的打开方式")
        }
        try self.wordFlow.adoptReport(url, app: app, expected: bytes)
      }, openCreated: showCreated)
    return PilotWorkbench.Turn(session: workbench, goal: goal, host: host)
  }
  private func desktopGoal(_ goal: String, app: Launch?, mixed: Bool = false) async throws {
    guard continuous && interpret && vision else { throw LabError("请先在 Host 中配置并启用 Pilot。") }
    let service = try Service(
      address: writer.address, model: writer.model, key: writer.key, wire: writer.wire,
      stream: writer.stream)
    if app == nil, pendingWindow == nil, targetMode == .automatic, clarification == nil {
      refresh()
      if front == nil, let answer = try await researchGoal(goal) {
        localAnswer = answer
        log(answer)
        return
      }
    }
    let driver = try await taskDriver(app)
    self.status = "正在思考"
    try await driver.activate()
    if MediaActions.players.contains(driver.ref.bundle) { lastPlayer = (driver.ref.bundle, .now) }
    let context = completedTurn?.context(for: driver.ref, following: goal)
    let prior = context == nil ? nil : completedTurn
    let taskID = epoch
    let requested = VisualRoute.correctedLaunch(goal) ?? goal
    let remainder = Launch.parse(requested).flatMap { candidate, rest in
      candidate == app && !rest.isEmpty ? rest : nil
    }
    var objective = remainder ?? goal
    var inputGoal = requested
    if let previous = clarification, previous.window.sameWindow(as: driver.ref),
      previous.at.duration(to: .now) < (.seconds(60))
    {
      // Only user speech is a source of permissible query text. Never
      // include the assistant’s question, screenshot or generated prompt.
      if SearchField.requested(previous.goal) && !Spoken.negated(goal) {
        inputGoal = "搜索 " + goal
      }
      objective =
        "此前任务为「" + previous.goal + "」。刚才追问「" + previous.question + "」。最新指令优先，若是新任务则丢弃此前任务。用户说「"
        + goal + "」"
    }
    clarification = nil
    completedTurn = PilotTurn(
      window: driver.ref, goal: goal, time: .now, finished: false, previous: prior)
    defer {
      // Keep an interrupted goal for a short, same-window follow-up only
      // when an action actually ran. An explicit stop still clears it.
      if self.epoch == taskID && self.completedTurn?.finished == false && self.performedSteps == 0 {
        self.completedTurn = prior
      }
    }
    var simpleGoal = objective
    if let app, remainder == nil,
      let (subject, rest) = Launch.leadingApplication(
        Spoken.strip(Spoken.clean(goal), ["我让", "让", "在", "用", "把", "去"])), subject == app
    {
      simpleGoal = Spoken.strip(rest, ["里面", "里", "中", "上", "去"])
    }
    simpleGoal = Spoken.strip(simpleGoal, ["然后", "接着"])
    // A local shortcut may claim a single in-place action, never a task
    // that also identifies another application.
    let inPlace = !mixed && driver.dialog() == nil && !Launch.catalog.mentioned(in: inputGoal).contains { name in
      guard let path = Launch.resolve(name)?.path else { return false }
      return Bundle(path: path)?.bundleIdentifier != driver.ref.bundle
    }
    if inPlace, objective == (remainder ?? goal), let order = MediaActions.parse(simpleGoal),
      let result = try await MediaActions.perform(order, driver: driver, cursor: cursor)
    {
      completedTurn = PilotTurn(window: driver.ref, goal: goal, time: .now, previous: prior)
      performedSteps = 1
      log(result)
      return
    }
    if inPlace, MediaActions.lyricsIntent(simpleGoal), MediaActions.players.contains(driver.ref.bundle) {
      objective = MediaActions.lyricsGoal
    }
    // A correction can reuse the search intent, never the old payload or a
    // previous permission. This is scoped to the same window and a fresh turn.
    if objective == (remainder ?? goal), let replacement = prior?.correctedSearch(simpleGoal) {
      simpleGoal = replacement
      inputGoal = replacement
      objective = replacement
    }
    if inPlace, objective == (remainder ?? goal) || objective == inputGoal, !Spoken.negated(goal),
      let query = SearchField.literalQuery(simpleGoal)
    {
      let local = MacSurface(driver: driver, withImage: vision, cursor: cursor, userGoal: inputGoal)
      status = "正在操作"
      if let result = try await local.searchOnce(query) {
        completedTurn = PilotTurn(window: driver.ref, goal: goal, time: .now, previous: prior)
        performedSteps = 3
        log(result)
        return
      }
    }
    let surface = MacSurface(
      driver: driver, withImage: vision, cursor: cursor,
      followsNewWindows: targetMode == .automatic, userGoal: inputGoal
    )
    defer {
      if epoch == taskID, selected?.sameWindow(as: driver.ref) == true {
        selected = surface.driver.ref
      }
    }
    var firstObservation: PilotFrame?
    if inPlace, objective == (remainder ?? goal), !Spoken.negated(goal),
      let path = DirectNavigation.sequence(simpleGoal)
        ?? DirectNavigation(simpleGoal).map({ [(simpleGoal, $0)] })
    {
      status = "正在操作"
      let navigation = try await DirectNavigation.navigate(path, on: surface) { anchor in
        self.performedSteps += 1
        self.completedTurn?.anchor = anchor
      }
      if let result = navigation.completed {
        let anchor = completedTurn?.anchor
        completedTurn = PilotTurn(
          window: surface.driver.ref, goal: goal, time: .now, previous: prior)
        completedTurn?.anchor = anchor
        log(result)
        return
      }
      if let remaining = navigation.remaining { objective = remaining }
      firstObservation = navigation.observation
    }
    let bench = desktopTools(inputGoal, surface: surface, taskID: taskID)
    let answer = try await DesktopLoop.run(
      goal: objective, surface: surface, service: service, firstObservation: firstObservation,
      context: objective == (remainder ?? goal)
        ? context : (performedSteps > 0 ? "前面的导航已完成，只执行剩余目标，不要返回上一步。" : nil),
      afterLaunch: remainder != nil,
      clarify: { q in
        guard self.epoch == taskID, !Task.isCancelled else { return }
        self.clarification = (
          surface.driver.ref, String(objective.suffix(420)), String(q.prefix(120)), .now
        )
      },
      anchor: completedTurn?.anchor ?? prior?.anchor,
      canRecall: self.research.reader(for: goal) != nil,
      workspace: targetMode == .automatic && bench?.hasHandoff != true && PilotWorkspace.eligible(goal)
        ? { first in try await self.researchGoal(goal, first: first, expected: surface.driver) }
        : nil,
      workbench: bench,
      didPerform: { [weak self] anchor in
        guard let self, self.epoch == taskID, !Task.isCancelled else { return }
        self.performedSteps += 1
        self.completedTurn?.anchor = anchor
      },
      progress: { [weak self] step in
        guard let self, self.epoch == taskID, !Task.isCancelled, self.status != step else { return }
        self.status = step
        self.captions.answer(step)
      })
    try Task.checkCancellation()
    if inPlace, clarification == nil, MediaActions.lyricsIntent(simpleGoal),
      MediaActions.players.contains(driver.ref.bundle)
    {
      guard surface.driver.valid(),
        MediaActions.lyricsVisible(try await MediaActions.read(surface.driver))
      else { throw LabError("还没核对到歌词正文，未重复点击") }
    }
    if clarification == nil {
      let lastTarget = completedTurn?.anchor
      completedTurn = PilotTurn(window: surface.driver.ref, goal: goal, time: .now, previous: prior)
      completedTurn?.anchor = lastTarget
    }
    log(answer.hasPrefix("已在" + surface.name + "看到「") ? "操作完成" : answer)
  }
  @Published var hotkey = false
  @Published var hotkeyText = "⇧ ⌘ ."
  weak var panel: NSWindow?
  private var spokenOnce = SpokenOnce()
  private var phrase = Utterance()
  private var worker: Task<Void, Never>?
  private var replay: Task<Void, Never>?
  private var binding: Task<Void, Never>?
  private var pendingWindow: Launch?
  func chooseWindow(_ ref: WindowRef?) {
    targetMode = ref == nil ? .whiteboard : .pinned
    clarification = nil
    completedTurn = nil
    binding?.cancel()
    pendingWindow = nil
    selected = ref
    manager.remember(ref)
  }
  private func waitForTarget() async throws {
    guard let target = pendingWindow else { return }
    if let binding {
      await withTaskCancellationHandler {
        await binding.value
      } onCancel: {
        binding.cancel()
      }
    }
    try Task.checkCancellation()
    if pendingWindow != nil { throw LabError(target.rawValue + " 已运行，尚未找到可操作的窗口。") }
  }
  private var epoch = UUID()
  private var global: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private var local: Any?
  init() {
    mic.onLevel = { [weak self] level in
      guard let self else { return }
      if level > 0.13 { self.lastAudio = .now }
      if abs(self.volume - level) > 0.035 { self.volume = level }
    }
    mic.onClipStarted = { [weak self] in
      guard let self, self.listening else { return }
      self.commitSpeech?.cancel()
      self.ignoreCloudClip = false
      self.pausedPrefix = nil
      self.pausedContext = nil
      self.waitingForSpeech = false
      self.hasResult = false
      self.voice.beginClip()
    }
    mic.onCommitted = { [weak self] text in
      guard let self, self.listening, !self.ignoreCloudClip, self.committedClause.isEmpty else {
        return
      }
      self.committedClause = text
    }
    mic.onWords = { [weak self] text, final in self?.heard(text, final: final) }
    mic.onPhase = { [weak self] phase in
      guard let self, self.listening else { return }
      self.hearingPhase = phase
    }
    mic.onReady = { [weak self] in
      guard let self else { return }
      if self.requesting {
        self.requesting = false
        self.hearingPhase = "正在听"
        self.listening = true
        self.status = "正在听，可以随时说「停止操作」"
      }
    }
    mic.onError = { [weak self] message in
      self?.stop()
      self?.problem(LabError(message))
    }
  }
  var remoteStop: (() -> Void)?
  private var holdsCursor: Bool { listening || remoteStop != nil }
  func remoteDisplay(_ display: String) {
    captions.display = display
    if remoteStop != nil { cursor.begin(on: captions.screen) }
  }
  private func stopFromKeyboard() {
    if let remoteStop { remoteStop() } else { stop() }
  }
  func setup() {
    Launch.reload()
    refresh()
    if local == nil {
      local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        if let self {
          let shortcut =
            event.keyCode == UInt16(kVK_ANSI_Period)
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == [
              .command, .shift,
            ]
          if shortcut || (event.keyCode == 53 && !self.writing && self.panel?.attachedSheet == nil)
          {
            self.stopFromKeyboard()
            return nil
          }
        }
        return event
      }
    }
    guard handler == nil else { return }
    var spec = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let code = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, ctx in
        guard let event, let ctx else { return OSStatus(eventNotHandledErr) }
        var key = EventHotKeyID()
        guard
          GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr, key.signature == 0x5049_4c54
        else { return OSStatus(eventNotHandledErr) }
        MainActor.assumeIsolated {
          Unmanaged<LiveControl>.fromOpaque(ctx).takeUnretainedValue().stopFromKeyboard()
        }
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    if code == noErr {
      hotkeyText = "⇧ ⌘ ."
      hotkey =
        RegisterEventHotKey(
          UInt32(kVK_ANSI_Period), UInt32(cmdKey | shiftKey),
          EventHotKeyID(signature: 0x5049_4c54, id: 7), GetApplicationEventTarget(), 0, &global)
        == noErr
      if !hotkey {
        hotkey =
          RegisterEventHotKey(
            UInt32(kVK_ANSI_Period), UInt32(cmdKey | shiftKey | optionKey),
            EventHotKeyID(signature: 0x5049_4c54, id: 7), GetApplicationEventTarget(), 0, &global)
          == noErr
        hotkeyText = "⌥ ⇧ ⌘ ."
      }
    }
  }
  func teardown() {
    suspendControls()
    writer.key = ""
    liveProfile = nil
    speechDeviceToken = nil
    speechBound = false
    cloudListening = false
  }
  func suspendControls() {
    compact.close(restore: true)
    compactMode = false
    badgePanel.show(nil)
    stop()
    lastPlayer = nil
    research.reset()
    webTurn = nil
    wordFlow.forget()
    captions.sketch.clear()
    captions.hide()
    captionsOn = false
    pad.window.orderOut(nil)
    if let local {
      NSEvent.removeMonitor(local)
      self.local = nil
    }
    if let global {
      UnregisterEventHotKey(global)
      self.global = nil
    }
    if let handler {
      RemoveEventHandler(handler)
      self.handler = nil
    }
    hotkey = false
  }
  func refresh() {
    let all = WindowRef.list(includingProtected: true)
    windows = all.filter { WindowRef.supported($0.bundle) }
    front = ForegroundTarget.resolve(all)
  }
  func log(_ s: String) {
    PilotJournal.current?.event("反馈", localAnswer == nil ? s : "正文已隐藏")
    error = false
    status = s
    captions.answer(s)
  }
  func problem(_ e: Error) {
    if e is CancellationError && Task.isCancelled { return }
    if !holdsCursor { cursor.stop() }
    let detail =
      (e as? LabError)?.message ?? (e as? Reobserve)?.reason
      ?? (e is CancellationError ? "模型连接提前结束，请重试。" : "操作未完成，请检查目标窗口、网络及权限。")
    log(performedSteps > 0 ? "已执行 \(performedSteps) 步。" + detail : detail)
    error = true
    if !listening && !continuous { bringBack() }
  }
  func bringBack() {
    if compactMode {
      compact.close(restore: true)
      compactMode = false
    }
    NSApp.activate()
    panel?.makeKeyAndOrderFront(nil)
  }
  func toggleMic() {
    if requesting || listening {
      stop()
      return
    }
    if let profile = liveProfile, profile.enabled {
      startLive(profile)
      return
    }
    let followUp = question
    stop()
    if let followUp, followUp.at.duration(to: .now) < .seconds(25) { retainQuestion(followUp) }
    error = false
    requesting = true
    input = ""
    status = cloudListening ? "正在准备阿里云语音输入…" : "正在准备本机中文识别…"
    captions.transcript("")
    let id = epoch
    Task {
      if self.epoch == id {
        await self.mic.start(cloud: self.cloudListening, deviceToken: self.speechDeviceToken)
      }
    }
  }
  private func cancelWork(keepCursor: Bool = false) {
    epoch = UUID()
    worker?.cancel()
    worker = nil
    resultExpiry?.cancel()
    resultExpiry = nil
    startedAt = nil
    performedSteps = 0
    localAnswer = nil
    needsLevel = false
    hasResult = false
    active = false
    cursor.work(false)
    if !keepCursor { cursor.stop() }
  }
  func pauseForRemoteSpeech() {
    if active { cancelWork(keepCursor: holdsCursor) }
    clearVoice()
  }
  func interruptTask() {
    guard listening, !usingLive, !demo else {
      stop()
      return
    }
    if cloudListening && voice.awaitingClip { ignoreCloudClip = true }
    clearVoice()
    cancelWork()
    workbench.reset()
    completedTurn = nil
    question = nil
    lastChoice?.cancel()
    clarification = nil
    binding?.cancel()
    binding = nil
    pendingWindow = nil
    phrase = Utterance(previous: phrase.sentence.isEmpty ? phrase.previous : phrase.sentence)
    mic.renew()
    input = ""
    captions.transcript("")
    log("已停下，麦克风还开着。可以直接说下一句。")
  }
  func stop() {
    captions.sketch.removal.pending = nil
    workbench.reset()
    systemTarget = nil
    pausedPrefix = nil
    pausedContext = nil
    ignoreCloudClip = false
    connecting?.cancel()
    connecting = nil
    session?.close()
    session = nil
    liveWindow = ""
    audioPipe?.finish()
    audioPipe = nil
    clarification = nil
    completedTurn = nil
    clearVoice()
    spokenOnce = SpokenOnce()
    cancelWork()
    question = nil
    lastChoice?.cancel()
    replay?.cancel()
    replay = nil
    restoreDemoTarget()
    demo = false
    binding?.cancel()
    pendingWindow = nil
    binding = nil
    phrase = Utterance(previous: phrase.previous)
    mic.stop()
    volume = 0
    listening = false
    requesting = false
    writer.cancel()
    writer.approval = nil
    error = false
    status = "已停止。已经执行的操作会保留。"
    if captionsOn {
      captions.transcript("")
      captions.answer("已停止")
    }
  }
  func receive(_ text: String, final: Bool = false) {
    guard !writing, !text.isEmpty else { return }
    if Command.stopPhrase(text) {
      if ["等等", "等一下", "暂停", "停一下", "暂停操作"].contains(Command.trim(text)) && listening {
        interruptTask()
      } else {
        stop()
      }
      return
    }
    if phrase.sentence == text && !final { return }
    if phrase.sentence.isEmpty && !listening { cancelWork(keepCursor: holdsCursor) }
    input = text
    captions.transcript(text)
    error = false
    phrase.update(text)
    if final { finish() }
  }
  func send() {
    guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    if demo || listening || requesting { stop() }
    captions.transcript(input)
    phrase.update(input)
    finish()
  }
  private func adjust(_ order: SystemOrder) async throws -> String {
    try Task.checkCancellation()
    let display =
      (self.captions.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
      as? NSNumber)?.uint32Value
    let device = try order.target == .sound ? PilotHardware.sound() : PilotHardware.light(display)
    let result = try await order.execute(device)
    try Task.checkCancellation()
    self.systemTarget = (order.target, .now, false)
    return result
  }

  private func showLyrics(_ request: String) async throws {
    try Task.checkCancellation()
    let recent = self.lastPlayer.flatMap { $0.1.duration(to: .now) < .seconds(600) ? $0.0 : nil }
    let player = try MediaActions.lyricsPlayer(request, recent: recent)
    self.clarification = nil
    try await self.desktopGoal("打开歌词", app: player)
  }

  private func excerpt(_ question: String, driver: WindowDriver) async throws -> [String] {
    let surface = MacSurface(
      driver: driver, withImage: true, cursor: self.cursor, userGoal: question)
    guard driver.valid() else { throw LabError("请先确认要摘录的窗口") }
    let frame = try await surface.read()
    guard driver.valid() else { throw LabError("读取时窗口已切换") }
    let items = try EvidencePicker.candidates(frame)
    let service = try Service(
      address: self.writer.address, model: self.writer.model, key: self.writer.key,
      wire: self.writer.wire, stream: self.writer.stream)
    self.status = "正在整理要点"
    let selected = try await EvidencePicker.extract(goal: question, lines: items, service: service)
    try Task.checkCancellation()
    guard driver.valid() else { throw LabError("窗口已切换，未保存摘录") }
    let fresh = try EvidencePicker.candidates(try await surface.read())
    guard selected.allSatisfy(fresh.contains), driver.valid() else {
      throw LabError("页面正文已变化，未保存旧内容")
    }
    return selected
  }

  private func researchGoal(_ goal: String, first: String? = nil, expected: WindowDriver? = nil,
    prepared: PilotWorkspace.Brief? = nil, cached: [PilotWorkspace.Source] = [], delivery: String? = nil)
    async throws -> String?
  {
    guard targetMode == .automatic, continuous, vision, interpret, !demo,
      PilotWorkspace.eligible(goal)
    else { return nil }
    let service = try Service(
      address: writer.address, model: writer.model, key: writer.key, wire: writer.wire,
      stream: writer.stream)
    let task = epoch
    let front = NSWorkspace.shared.frontmostApplication
    if let expected, !expected.valid() || expected.ref.pid != front?.processIdentifier {
      throw LabError("目标窗口已变化，已停止读取")
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(80))
    func check() throws {
      try Task.checkCancellation()
      guard self.epoch == task, ContinuousClock.now < deadline else { throw CancellationError() }
    }
    var brief = prepared
    if brief == nil, let first, PilotJSON.flatFields(Data(first.utf8))?["tool"] as? String == "search" {
      brief = try await PilotWorkspace.brief(goal:goal,now:Date()) { prompt in
        try await ModelAPI.plan(service,prompt:prompt,until:min(deadline,.now.advanced(by:.seconds(12))))
      }
      try check()
    }
    if let brief { webTurn = WebTurn(goal:goal,brief:brief,pages:cached) }
    var inspected: WindowDriver?
    var sourceLines: [String]?
    var searched = false
    func read(_ driver: WindowDriver) async throws -> [String] {
      guard driver.valid() else { throw LabError("窗口已切换") }
      let surface = MacSurface(driver: driver, withImage: true, cursor: self.cursor, userGoal: goal)
      let lines = try EvidencePicker.candidates(try await surface.read())
      guard driver.valid() else { throw LabError("读取时窗口已切换") }
      return lines
    }
    guard
      let result = try await PilotWorkspace.run(
        goal: goal, window: brief == nil ? front?.localizedName ?? "" : "", first: brief == nil ? first : nil,
        brief: brief, cached: cached, delivery: delivery,
        recall: research.reader(for: goal),
        plan: { prompt in
          try check()
          return try await ModelAPI.plan(
            service, prompt: prompt, until: min(deadline, .now.advanced(by: .seconds(18))))
        },
        search: { query in
          try check()
          if !searched,
            front?.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier
          {
            throw CancellationError()
          }
          searched = true
          let page = try await SearchReport.collect(query)
          try check()
          if brief != nil, (self.webTurn?.pages.count ?? 4) < 4 { self.webTurn?.pages.append(page) }
          return page
        },
        observe: {
          try check()
          guard let pid = front?.processIdentifier,
            pid == NSWorkspace.shared.frontmostApplication?.processIdentifier
          else { throw LabError("当前应用已切换") }
          let driver: WindowDriver
          if let expected {
            guard expected.valid(), expected.ref.unchanged() else { throw LabError("读取前目标窗口已变化") }
            driver = expected
          } else {
            driver = try await self.taskDriver(nil)
          }
          guard driver.ref.pid == pid else { throw LabError("请先确认要读取的窗口") }
          inspected = driver
          let lines = try await read(driver)
          sourceLines = lines
          return .init(name: driver.ref.name, lines: lines)
        }, progress: { self.status = $0 })
    else {
      try check()
      guard front?.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier
      else { throw LabError("当前应用已切换") }
      return nil
    }
    if !searched, let driver = inspected, try await read(driver) != sourceLines {
      throw LabError("页面已变化，未保存")
    }
    var receipts = [String]()
    for (index, out) in (result.outputs.isEmpty ? [.preview] : result.outputs).enumerated() {
      try check()
      do {
        receipts.append(
          try await buildReport(
            .init(
              source: index == 0 ? .composed(result.draft, sources: result.sources) : .previous,
              output: out)))
      } catch is CancellationError { throw CancellationError() } catch {
        throw LabError((receipts + ["未完成：" + error.localizedDescription]).joined(separator: "，"))
      }
    }
    if brief != nil { webTurn?.completed = true }
    if result.outputs.isEmpty {
      return String(result.draft.body.components(separatedBy: "\n\n")[0].prefix(240))
    }
    return receipts.joined(separator: "，")
  }

  private func buildReport(_ plan: ResearchPlan) async throws -> String {
    self.status = "正在查询"
    let result = try await self.research.run(
      plan,
      loadFile: { request in
        self.status = "正在核对近期文件"
        return try await request.load(self.wordFlow) { field, names in
          let service = try Service(
            address: self.writer.address, model: self.writer.model, key: self.writer.key,
            wire: self.writer.wire, stream: self.writer.stream)
          return try await SavedExcerpt.choose(field, names, service: service)
        }
      },
      fetch: { source in
        switch source {
        case .previous, .saved, .composed: throw LabError("请先查询")
        case .visible(let question):
          let driver = try await self.taskDriver(nil)
          let selected = try await self.excerpt(question, driver: driver)
          return try .excerpt(driver.ref.name, selected)
        case .collection(let tasks):
          let names = tasks.map(\.name)
          let sources = try WindowCollection.bind(names, windows: WindowRef.list())
          var prior: WindowDriver?
          return try await WindowCollection.combine(sources) { ref in
            guard prior?.valid() != false else { throw LabError("窗口焦点已变化，停止汇总") }
            let driver = try WindowDriver(ref)
            try await driver.activate()
            prior = driver
            guard let brief = tasks.first(where: { Launch.key($0.name) == Launch.key(ref.name) })
            else { throw LabError("来源已变化") }
            return try await self.excerpt(brief.scope, driver: driver)
          }
        }
      },
      save: { draft, output in
        try Task.checkCancellation()
        self.status = "正在保存并回读"
        if output == .notes {
          return try await Writer.create(draft, destination: .notes).message
        }
        let word = output == .word
        let app =
          word
          ? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.kingsoft.wpsoffice.mac")
          : Writer.editor
        if word && app == nil { throw LabError("未安装 WPS，报告已保留，可以说「再存成 TXT」") }
        let url = try ResearchSession.export(draft, word: word, markdown: output == .markdown, to: .desktopDirectory) {
          url, bytes in
          if let app { try self.wordFlow.adoptReport(url, app: app, expected: bytes) }
        }
        if let app, word {
          try Task.checkCancellation()
          do { _ = try await self.wordFlow.open(url, with: app) } catch {
            return "已保存 " + url.lastPathComponent + "，未确认 WPS 打开"
          }
        }
        return "已保存并核对 · " + url.lastPathComponent
      })
    try Task.checkCancellation()
    return result
  }
  private func writeDocument(_ order: WordOrder) async throws {
    try Task.checkCancellation()
    self.clarification = nil
    let result = try await self.wordFlow.run(
      order, cursor: self.cursor,
      service: {
        let writer = self.writer
        return try? Service(
          address: writer.address, model: writer.model, key: writer.key, wire: writer.wire,
          stream: writer.stream)
      },
      progress: { stage in
        self.status = stage
        self.performedSteps += 1
        self.captions.answer(stage)
      })
    try Task.checkCancellation()
    self.refresh()
    self.selected = self.front
    self.manager.remember(self.front)
    self.localAnswer = result
    self.log(result)
  }
  private func finish() {
    PilotClickProbe.shared.dismiss()
    if listening && !spokenOnce.accept(phrase.sentence) {
      clearPreparation()
      phrase = Utterance(previous: phrase.previous)
      return
    }
    let priorWeb = webTurn
    webTurn = nil
    let original = phrase.sentence
    let prepared = preparation.flatMap {
      $0.target == targetMode && $0.transcript == original && question == nil ? $0 : nil
    }
    let launch = earlyLaunch
    earlyLaunch = nil
    clearPreparation()
    plannedDriver = prepared?.driver
    runningGoal = original
    let followUp = question.flatMap { $0.at.duration(to: .now) < .seconds(25) ? $0 : nil }
    question = nil
    lastChoice?.cancel()
    let caption =
      Launch.parse(original) == nil ? CaptionChange.parse(original, enabled: captionsOn) : nil
    let text = phrase.consume()
    input = text
    run(command: original) {
      try Task.checkCancellation()
      // A report about an earlier attempt is not a command to resume it.
      if Spoken.reportsPriorAttempt(original) {
        self.log("听到的是上次操作的反馈，已暂停。请直接说下一步要做什么。")
        return
      }
      if !self.demo, let capture = PilotCapture.parse(original) {
        self.status = "正在截图"
        let driver = capture.window ? try await self.taskDriver(nil) : nil
        let primary = NSScreen.screens.first
        let screen = original.contains("主屏幕") ? primary : self.captions.screen ?? NSScreen.main
        self.log(try await capture.save(on: screen, driver: driver))
        return
      }
      let sketch = self.captions.sketch
      if let drawing = SketchOrder.parse(original, visible: !sketch.marks.isEmpty) {
        if case .clear = drawing {
          sketch.clear()
          self.log("已清除涂鸦")
          return
        }
        guard let screen = self.captions.screen else { throw LabError("未找到标注屏幕") }
        self.log(
          self.captions.sketch.apply(drawing, on: screen, shared: self.captions.display != nil))
        return
      }
      if let removal = sketch.removal.resolve(original, marks: sketch.marks) {
        guard case .one(let id) = removal else { throw LabError("没能唯一确定涂鸦，请说第几幅或它的位置") }
        guard let screen = self.captions.screen else { throw LabError("未找到标注屏幕") }
        self.log(sketch.apply(.remove(id), on: screen, shared: self.captions.display != nil))
        return
      }
      if self.interpret, !self.demo, SketchOrder.wantsPaths(original) {
        guard let screen = self.captions.screen else { throw LabError("未找到标注屏幕") }
        let service = try Service(
          address: self.writer.address, model: self.writer.model, key: self.writer.key,
          wire: self.writer.wire, stream: self.writer.stream)
        let existing = sketch.marks
        self.status = "正在设计绘图路径"
        let mark = try await SketchOrder.generate(
          original, service: service, marks: existing)
        try Task.checkCancellation()
        guard screen == self.captions.screen, sketch.marks.map(\.id) == existing.map(\.id) else {
          throw LabError("标注屏幕已改变，未绘制")
        }
        self.log(sketch.apply(.add(mark), on: screen, shared: self.captions.display != nil))
        return
      }
      let visual = self.interpret && self.vision && !self.demo
      let priorSystem = self.systemTarget
      self.systemTarget = nil
      // Resolve the source before giving a foreground application ownership
      // of a research deliverable. No window content enters this decision.
      if visual, self.continuous, !self.usingLive, self.targetMode == .automatic,
        launch == nil, followUp == nil, self.clarification == nil, caption == nil,
        PilotWorkspace.eligible(original), !PilotWorkspace.allowed(original).isEmpty,
        PilotWorkspace.permitsSearch(original), !PilotWorkspace.requiresObservation(original) {
        let service = try Service(address:self.writer.address,model:self.writer.model,key:self.writer.key,
          wire:self.writer.wire,stream:self.writer.stream)
        let task = self.epoch
        @MainActor func decide(_ prompt:String) async throws -> String {
          let value = try await ModelAPI.plan(service,prompt:prompt,until:.now.advanced(by:.seconds(12)))
          try Task.checkCancellation()
          guard self.epoch == task else { throw CancellationError() }
          return value
        }
        self.status = "正在理解资料来源和交付要求"
        if let priorWeb, !priorWeb.pages.isEmpty, priorWeb.time.duration(to:.now) < .seconds(120),
          PilotWorkspace.allowed(original).count == 1, let output = PilotWorkspace.allowed(original).values.first,
          try await decide("下一句是否仅要求保存上一轮查询的同一份内容？新主题、当前文件、修改内容、另有步骤或不确定均返回0。仅返回1或0。\n上一轮：" + priorWeb.goal + "\n下一句：" + original).trimmingCharacters(in:.whitespacesAndNewlines) == "1"
        {
          let answer: String?
          if priorWeb.completed {
            answer = try await self.buildReport(.init(source:.previous,output:output))
          } else {
            answer = try await self.researchGoal(priorWeb.goal + "。本次交付要求：" + original,
              prepared:priorWeb.brief,cached:priorWeb.pages,delivery:original)
          }
          if let answer { self.localAnswer = answer; self.log(answer); return }
        }
        if let plan = try await PilotWorkspace.brief(goal:original,now:Date(),plan:decide),
          let answer = try await self.researchGoal(original,prepared:plan) {
          self.localAnswer = answer
          self.log(answer)
          return
        }
      }
      if visual, self.continuous, !self.usingLive, self.targetMode == .automatic, followUp == nil,
        self.clarification == nil, caption == nil,
        case .task(let app) = prepared?.route
          ?? VisualRoute.decide(original, target: .automatic, followUp: nil, demo: false)
      {
        let entry = self.workbench.entry(
          original, in: launch?.origin ?? self.front, targets: Launch.catalog.mentioned(in: original),
          folders: self.materialFolders)
        if entry != .regular {
          let taskID = self.epoch
          if let launch {
            try await launch.job.value
            try Task.checkCancellation()
            if entry == .preserveOrigin {
              // Streaming speech may have finished the launch clause before
              // a later clause asked to use the selection or return.
              try await self.waitForTarget()
              guard let origin = launch.origin, self.manager.running(launch.app)?.isActive == true else {
                throw LabError("无法确认原窗口，已停止操作")
              }
              _ = try await self.restoreOrigin(origin, taskID: taskID)
            }
          }
          try Task.checkCancellation()
          try await self.desktopGoal(original, app: entry == .preserveOrigin ? nil : app, mixed: true)
          return
        }
      }
      if self.interpret, !self.demo, self.continuous, self.targetMode == .automatic,
        followUp == nil, !WordOrder.quotedCreation(original),
        let plan = try SavedExcerpt.plan(original)
      {
        self.clarification = nil
        let result = try await self.buildReport(plan)
        self.localAnswer = result
        self.log(result)
        return
      }
      if visual, self.continuous, self.targetMode == .automatic {
        let previous = priorSystem.flatMap {
          $0.time.duration(to: .now) < .seconds(25) ? $0.target : nil
        }
        if WordOrder.quotedCreation(original) {
          guard let order = WordOrder.parse(original, continuing: self.wordFlow.recent),
            order.create
          else { throw LabError("没能分清文档正文和操作，请检查引号或文件名") }
          if let launch { try await launch.job.value }
          try await self.writeDocument(order)
          return
        }
        var collection = try WindowCollection.parse(original)
        if collection == nil, launch == nil, followUp == nil, self.clarification == nil {
          let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
          collection = try await WindowCollection.scoped(original, windows: { WindowRef.list() }) {
            prompt in
            let service = try Service(
              address: self.writer.address, model: self.writer.model, key: self.writer.key,
              wire: self.writer.wire, stream: self.writer.stream)
            self.status = "正在分配各窗口的摘录任务"
            return try await ModelAPI.plan(
              service.navigationRequest(), prompt: prompt, until: .now.advanced(by: .seconds(9)))
          }
          if collection != nil, front != NSWorkspace.shared.frontmostApplication?.processIdentifier
          {
            throw LabError("前台窗口已切换，未开始摘录")
          }
        }
        if let plan = collection {
          self.clarification = nil
          let result = try await self.buildReport(plan)
          self.localAnswer = result
          self.log(result)
          return
        }
        if let steps = try PilotSequence.split(
          original, resolve: Launch.resolve,
          resolveFile: { self.wordFlow.selection($0, inWeChat: false)?.order })
        {
          if let launch { try await launch.job.value }
          self.clarification = nil
          let result = try await PilotSequence.run(steps) { step in
            switch step {
            case .settings(let order): return try await self.adjust(order)
            case .lookup(let query): return try query.perform()
            case .report(let plan): return try await self.buildReport(plan)
            case .file(let clause):
              guard let match = self.wordFlow.selection(clause, inWeChat: false) else {
                throw LabError("找不到近期文件")
              }
              switch match.order {
              case .send, .clarify, .trash: throw LabError("文件已变化，请重新核对")
              default: break
              }
              return try await self.wordFlow.use(match, cursor: self.cursor) { self.status = $0 }
            case .activate(let app):
              if self.manager.running(app)?.isActive != true { try await self.open(app) }
              try await self.waitForTarget()
              guard self.manager.running(app)?.isActive == true else {
                throw LabError("未确认目标应用已在前台")
              }
              return "已切换到 " + app.rawValue
            case .lyrics(let request):
              try await self.showLyrics(request)
              guard self.clarification == nil else { throw LabError(self.status) }
              return self.status
            }
          }
          try Task.checkCancellation()
          self.localAnswer = result
          self.log(result)
          return
        }
        if MediaActions.lyricsIntent(original) {
          if let launch { try await launch.job.value }
          try await self.showLyrics(original)
          return
        }
        if MediaActions.needsInterpretation(original), self.clarification == nil, followUp == nil,
          launch == nil,
          let service = try? Service(
            address: self.writer.address, model: self.writer.model, key: self.writer.key,
            wire: self.writer.wire, stream: self.writer.stream)
        {
          let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
          let wantsLyrics = try? await MediaActions.inferLyrics(original, service: service)
          try Task.checkCancellation()
          guard front == NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            throw LabError("当前应用已切换，请再说一次")
          }
          if wantsLyrics == true {
            try await self.showLyrics(original)
            return
          }
        }
        if let plan = try ResearchPlan.parse(original) {
          self.clarification = nil
          let result = try await self.buildReport(plan)
          self.localAnswer = result
          self.log(result)
          return
        }
        if let lookup = QuickLookup.parse(original) {
          self.clarification = nil
          let answer = try lookup.perform()
          self.localAnswer = answer
          self.log(answer)
          return
        }
        if let label = SystemOrder.missingLevel(original) {
          self.clarification = nil
          self.needsLevel = true
          self.systemTarget = (label == "亮度" ? .light : .sound, .now, true)
          self.log(label + "想调到多少？可以说「调到一半」或「再高一点」")
          return
        }
        if let orders = SystemOrder.sequence(
          original, previous: previous, answering: priorSystem?.asking == true)
        {
          self.clarification = nil
          var results: [String] = []
          for order in orders {
            do {
              results.append(try await self.adjust(order))
            } catch let error as LabError where !results.isEmpty {
              throw LabError(results.joined(separator: "，") + "；" + error.message)
            }
          }
          self.localAnswer = results.joined(separator: "，")
          self.log(results.joined(separator: "，"))
          return
        }
        if SystemOrder.correction(original, previous: previous) != nil {
          throw LabError("没有确认更正后的目标或数值，未调整设置")
        }
        if let action = self.wordFlow.selection(
          original,
          inWeChat: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            == ContactPicker.bundle)
        {
          self.clarification = nil
          let result = try await self.wordFlow.use(action, cursor: self.cursor) { stage in
            self.status = stage
            self.captions.answer(stage)
          }
          if action.order == .trash, let removed = action.output?.url { self.workbench.forget(removed) }
          try Task.checkCancellation()
          self.refresh()
          self.selected = self.front
          self.manager.remember(self.front)
          self.log(result)
          return
        }
      }
      if visual, self.continuous, self.targetMode == .automatic,
        let order = WordOrder.parse(original, continuing: self.wordFlow.recent),
        order.create || order.recipient != nil
          || NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            == "com.kingsoft.wpsoffice.mac"
      {
        if let launch { try await launch.job.value }
        try Task.checkCancellation()
        try await self.writeDocument(order)
        return
      }
      if visual, caption == nil {
        let route =
          prepared?.route
          ?? VisualRoute.decide(
            original, target: self.targetMode, followUp: followUp, demo: self.demo)
        if let launch {
          defer { launch.job.cancel() }
          try await withTaskCancellationHandler {
            try await launch.job.value
          } onCancel: {
            launch.job.cancel()
          }
          try Task.checkCancellation()
          if case .open(let app) = route, app == launch.app {
            self.log("已打开 " + app.rawValue)
            return
          }
        }
        switch route {
        case .local: break
        case .open(let app):
          self.status = "正在打开 " + app.rawValue
          try await self.open(app)
          self.log("已打开 " + app.rawValue)
          return
        case .task(let app):
          if app == nil, self.clarification == nil, self.targetMode == .automatic,
            let order = WindowOrder.parse(original)
          {
            if !order.name.isEmpty, let named = Launch.resolve(order.name), named.path != nil {
              try await self.applyWindowAction(order.verb, app: named)
              return
            }
            if order.name.isEmpty {
              if order.verb == .minimize {
                self.refresh()
                if let ref = self.front {
                  self.manager.remember(ref)
                } else {
                  throw LabError("请先选择要最小化的窗口。")
                }
              }
              if let recent = self.manager.recent, recent.path != nil {
                try await self.applyWindowAction(order.verb, app: recent)
                return
              }
            }
          }
          self.status = "正在思考"
          try await self.desktopGoal(original, app: app)
          return
        case .chooseApp(let choices):
          self.askApp(choices)
          return
        case .awaitingName:
          self.askApp([])
          return
        case .pause:
          self.log("正在听，请继续。")
          return
        }
      }
      if let caption {
        self.changeCaption(caption, request: original)
        return
      }
      if Spoken.negated(text) && !text.hasPrefix("输入") {
        self.log("好，先不执行。")
        return
      }
      if let orders = WindowOrder.sequence(text) {
        for order in orders {
          try Task.checkCancellation()
          switch order {
          case .window(let w): try await self.windowAction(w)
          case .launch(let app):
            try await self.open(app)
            self.log("已打开 " + app.rawValue)
          default: break
          }
        }
        return
      }
      let reply = followUp?.answer(original)
      var action = reply.map(Command.launch) ?? Command.parse(text)
      if action == .stop {
        self.stop()
        return
      }
      if let app = Launch.parse(text)?.0, reply == nil {
        try await self.open(app)
        if case .launch = action {
          self.log("已打开 " + app.rawValue)
          return
        }
      }
      try Task.checkCancellation()
      if visual && action == .unknown {
        throw LabError("当前是练习白板。请在「控制窗口」选择自动跟随或指定一个窗口。")
      }
      let request = Launch.request(text)
      var instruction = text
      if case .window(let w) = action, !w.name.isEmpty, Launch.resolve(w.name) == nil,
        self.interpret
      {
        action = .unknown
      }
      if action == .unknown {
        if request == "" {
          self.askApp([])
          return
        }
        if let query = request ?? (followUp == nil ? nil : text) {
          var choices = Launch.catalog.suggestions(query)
          if choices.isEmpty && !self.demo {
            // Include installations made since startup without blocking the UI.
            let refreshed = await Task.detached(priority: .userInitiated) { Launch.scan() }.value
            try Task.checkCancellation()
            Launch.install(refreshed)
            choices = Launch.catalog.suggestions(query)
          }
          if let exact = Launch.resolve(query) {
            action = .launch(exact)
          } else if !choices.isEmpty
            && (Launch.matches(query).count > 1 || !self.interpret
              || query.count <= 4 && choices.count > 1)
          {
            self.askApp(choices)
            return
          } else if !self.interpret {
            throw LabError("没有找到「" + String(query.prefix(40)) + "」。可开启模型理解，按用途查找应用。")
          } else if request == nil {
            instruction = "上次在询问要打开哪个应用。用户的下一句（可能是新指令）是：" + text
          }
        }
      }
      if action == .unknown && Command.fragment(text) {
        self.log("正在听，请继续。")
        return
      }
      if action == .unknown && self.interpret && !self.demo {
        guard !text.isEmpty, text.count <= 800 else { throw LabError("请把指令控制在 800 字以内。") }
        let w = self.writer
        let service = try Service(
          address: w.address, model: w.model, key: w.key, wire: w.wire, stream: w.stream)
        let scene = self.includeApps ? AppScene.current(recent: self.manager.recent) : nil
        let prompt = IntentModel.prompt(instruction, scene: scene)
        self.status = "正在思考"
        self.captions.answer(self.status)
        let raw = try await ModelAPI.plan(
          service, prompt: prompt, until: .now.advanced(by: .seconds(10)))
        try Task.checkCancellation()
        action = try IntentModel.decode(raw, scene: scene)
        if request != nil || followUp != nil || Spoken.clean(text).hasPrefix("在") {
          switch action {
          case .click, .move, .type, .scroll:
            // An unresolved app must never be replaced by the previous window.
            self.askApp([])
            return
          default: break
          }
        }
      }
      switch action {
      case .task(let app):
        try await self.desktopGoal(original, app: app)
      case .askApp(let choices): self.askApp(choices)
      case .manage(let target, let verb):
        try await self.applyWindowAction(verb, app: target)
      case .targeted(let app, let inner):
        try await self.open(app)
        try await self.waitForTarget()
        try Task.checkCancellation()
        guard app != .pad, let ref = self.selected,
          self.manager.running(app)?.processIdentifier == ref.pid
        else {
          throw LabError("没有找到目标应用的窗口。")
        }
        try await self.prepare(inner, ref: ref)
      case .window(let order):
        try await self.windowAction(order)
      case .caption(let c): self.changeCaption(c, request: text)
      case .launch(let app):
        try await self.open(app)
        self.log("已打开 " + app.rawValue)
      case .say(let answer):
        if answer.contains("哪个应用") || answer.contains("哪个软件") {
          self.askApp([])
          return
        }
        self.log(answer)
      case .write(let raw):
        self.mic.stop()
        self.listening = false
        self.volume = 0
        self.writer.instruction = raw
        if !self.writer.cloud && self.writer.body.isEmpty { self.writer.generate() }
        self.bringBack()
        self.writing = true
        self.log("请在写作面板核对草稿。")
      case .type, .click, .scroll, .move:
        try await self.waitForTarget()
        if let target = self.selected {
          try await self.prepare(action, ref: target)
        } else {
          self.pad.show(near: self.panel)
          let result = try await self.pad.execute(action, cursor: self.cursor)
          try Task.checkCancellation()
          self.log(result)
        }
      default: throw LabError("这句我还没听明白。你希望我在哪个应用里做什么？")
      }
    }
  }
  private func run(command: String? = nil, _ work: @escaping @MainActor () async throws -> Void) {
    cancelWork(keepCursor: holdsCursor)
    cursor.begin(on: captions.display == nil ? nil : captions.screen)
    cursor.work(true)
    let id = epoch
    startedAt = Date()
    active = true
    status = "正在操作"
    error = false
    let journal = command.flatMap(PilotJournal.begin)
    if let latency = PilotJournal.speechLatency { journal?.event("语音收尾", "\(latency) ms") }
    worker = Task { [self] in
      defer {
        if id == self.epoch {
          self.worker = nil
          self.plannedDriver = nil
          self.runningGoal = ""
          self.hasResult = true
          self.active = false
          self.cursor.work(false)
          if !self.holdsCursor { self.cursor.finish() }
          self.resultExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.epoch == id else { return }
            self.hasResult = false
            self.needsLevel = false
          }
        }
      }
      do {
        try Task.checkCancellation()
        try await PilotJournal.$current.withValue(journal) { try await work() }
        if Task.isCancelled || id != self.epoch { journal?.event("已取消") }
        else {
          journal?.event(self.question == nil ? "结束" : "等待补充", "已记录动作 \(self.performedSteps)")
        }
      } catch {
        if Task.isCancelled || id != self.epoch { journal?.event("已取消") }
        else {
          journal?.event("执行失败", (error as? LabError)?.message ?? (error as? Reobserve)?.reason ?? String(describing: type(of: error)))
          self.problem(error)
        }
      }
    }
  }
  func changeCaption(_ c: CaptionChange, request: String = "") {
    let reply = captions.apply(c, request: request)
    captionsOn = captions.enabled
    log(reply)
  }
  private func windowAction(_ order: WindowOrder) async throws {
    let app: Launch
    if order.name.isEmpty {
      guard let target = manager.recent else { throw LabError("要操作哪个应用？") }
      app = target
    } else {
      guard let target = Launch.resolve(order.name) else {
        throw LabError("没有找到唯一的「" + order.name + "」。请说完整名称。")
      }
      app = target
    }
    try await applyWindowAction(order.verb, app: app)
  }
  private func applyWindowAction(_ verb: WindowVerb, app: Launch) async throws {
    needsAccess = false
    if verb == .front && app != .pad && (!AXIsProcessTrusted() || manager.running(app) == nil) {
      try await open(app)
      try await waitForTarget()
      guard manager.running(app)?.isActive == true, selected != nil else {
        throw LabError("没能恢复窗口。请检查辅助功能权限。")
      }
      log("已把 " + app.rawValue + " 切到最前面")
      return
    }
    if app != .pad && !AXIsProcessTrusted() { needsAccess = true }
    if pendingWindow == app && !needsAccess { try await waitForTarget() }
    let answer = try await manager.change(app, verb: verb, pad: pad)
    try Task.checkCancellation()
    manager.recent = app
    if let process = manager.running(app) {
      refresh()
      if verb == .front {
        selected = windows.first(where: { $0.pid == process.processIdentifier })
      }
    } else if app == .pad {
      selected = nil
    }
    log(answer)
  }
  private func open(_ app: Launch) async throws {
    try Task.checkCancellation()
    needsAccess = false
    binding?.cancel()
    pendingWindow = nil
    if app == .pad {
      targetMode = .whiteboard
      selected = nil
      if pad.window.isMiniaturized { pad.window.deminiaturize(nil) }
      pad.show(near: panel)
      manager.recent = app
      return
    }
    if targetMode == .whiteboard { targetMode = .automatic }
    guard let path = app.path, FileManager.default.fileExists(atPath: path) else {
      throw LabError("没找到" + app.rawValue + "。")
    }
    let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    if !Launch.roots.contains(where: {
      resolved.hasPrefix(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path + "/")
    }) {
      guard let active = manager.running(app) else { throw LabError("这个应用已退出，请从应用程序目录打开。") }
      active.activate(options: [])
      if let id = active.bundleIdentifier, MediaActions.players.contains(id) {
        lastPlayer = (id, .now)
      }
      manager.recent = app
      refresh()
      selected = windows.first(where: { $0.pid == active.processIdentifier })
      if selected == nil {
        pendingWindow = app
        binding = nil
      }
      return
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let launched: NSRunningApplication
    do {
      launched = try await NSWorkspace.shared.openApplication(
        at: URL(fileURLWithPath: path), configuration: config)
    } catch { throw LabError("系统没有打开" + app.rawValue + "，请检查该应用是否可用。") }
    try Task.checkCancellation()
    if let id = launched.bundleIdentifier, MediaActions.players.contains(id) {
      lastPlayer = (id, .now)
    }
    manager.recent = app
    refresh()
    selected = windows.first(where: { $0.pid == launched.processIdentifier })
    if selected != nil { return }
    pendingWindow = app
    binding = Task { [weak self] in
      for _ in 0..<60 {
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        guard let self, !Task.isCancelled, !launched.isTerminated, self.pendingWindow == app else {
          return
        }
        if let w = WindowRef.list().first(where: { $0.pid == launched.processIdentifier }) {
          self.refresh()
          self.selected = w
          self.pendingWindow = nil
          return
        }
      }
    }
  }
  private var beforeDemo: (PilotTarget, WindowRef?)?
  private func restoreDemoTarget() {
    guard let (mode, window) = beforeDemo else { return }
    beforeDemo = nil
    if mode != .whiteboard { pad.window.orderOut(nil) }
    if mode == .pinned, let window {
      chooseWindow(window)
    } else if mode == .automatic {
      followFront()
    } else {
      chooseWindow(nil)
    }
  }
  func play() {
    stop()
    beforeDemo = (targetMode, selected)
    demo = true
    input = ""
    status = "演示中，使用模拟语音片段，不开启麦克风"
    replay = Task {
      for (ms, text, final) in [
        (160, "打开", false), (240, "打开白板", false), (570, "打开白板，输入", false),
        (250, "打开白板，输入你好", false), (320, "打开白板，输入你好，Sharkode", true), (1370, "点击星标", true),
      ] {
        do { try await Task.sleep(for: .milliseconds(ms)) } catch { return }
        self.receive(text, final: final)
      }
      if let job = self.worker { await job.value }
      if !Task.isCancelled {
        self.demo = false
        self.restoreDemoTarget()
        if !self.error { self.log("本机演示完成。点麦克风，说出你要做的事。") }
      }
    }
  }
}

extension LiveControl {
  private func prepare(_ action: Command, ref: WindowRef) async throws {
    let driver = try WindowDriver(ref)
    try await driver.activate()
    let center = CGPoint(x: ref.box.midX, y: ref.box.midY)
    switch action {
    case .scroll(let delta):
      _ = try driver.hit(center)
      try await cursor.move(WindowDriver.screen(center))
      _ = try driver.hit(center)
      try Task.checkCancellation()
      try driver.mouse(center, delta: delta)
      log("已向\(ref.name)发送滚动事件")
    case .type(let value):
      guard Command.allowedTyping(value) else { throw LabError("仅允许 500 个字符以内的单行文字。") }
      let surface = MacSurface(driver: driver, withImage: false, cursor: cursor)
      try await surface.perform(.type(value), in: surface.read())
      log("已输入文字")
    case .click(let label), .move(let label):
      if let point = try await driver.locate(label) {
        try await pointAt(action, driver: driver, point: point, label: label)
        return
      }
      guard CGPreflightScreenCaptureAccess() || vision else {
        throw LabError("控件没有可读的名称。请在屏幕录制权限中允许 Pilot 读取目标窗口，以便在本机识别文字。")
      }
      status = "正在本机查找「" + label + "」…"
      let snapshot = try await driver.snapshot()
      try Task.checkCancellation()
      let point = try? await LocalVision.locate(label, png: snapshot.png, bounds: ref.box)
      try Task.checkCancellation()
      if let point {
        try await pointAt(action, driver: driver, point: point, label: label, snapshot: snapshot)
        return
      }
      throw LabError("没有定位到「\(label)」，请描述控件的位置或外观。")
    default: throw LabError("当前窗口不支持此操作。")
    }
  }
  private func pointAt(
    _ action: Command, driver: WindowDriver, point: CGPoint, label: String,
    snapshot: PilotSnapshot? = nil
  ) async throws {
    if case .click = action, PilotClickProbe.shared.enabled {
      try await PilotClickProbe.shared.preview(.local(point,
        source: snapshot == nil ? "系统控件" : "本机文字识别",
        label: label, window: driver.ref, snapshot: snapshot), driver: driver)
    }
    try await cursor.move(WindowDriver.screen(point))
    if case .move = action {
      log("已定位「\(label)」")
      return
    }
    try Task.checkCancellation()
    guard NSEvent.pressedMouseButtons == 0, driver.ref.unchanged() else {
      throw LabError("窗口已切换或鼠标仍按住，已停止。")
    }
    let hit = try driver.hit(point)
    try await driver.click(point, hit: hit)
    cursor.clicked()
    log("已点击「\(label)」")
  }
}

extension LiveControl {
  private func liveSurface(_ driver: WindowDriver) async throws -> MacSurface {
    try await driver.activate()
    try Task.checkCancellation()
    liveWindow = driver.ref.name
    return MacSurface(
      driver: driver, withImage: true, cursor: cursor, followsNewWindows: targetMode == .automatic)
  }
  private func startLive(_ profile: GeminiProfile) {
    stop()
    if targetMode == .whiteboard {
      problem(LabError("请先选择要操作的外部窗口。"))
      return
    }
    let id = epoch
    requesting = true
    input = ""
    status = "正在建立 Gemini Live 会话…"
    refresh()
    let initial = targetMode == .pinned ? selected : front
    connecting = Task { [weak self] in
      guard let self, self.epoch == id else { return }
      do {
        let tools = LiveTools()
        let live = try GeminiLive(profile, tools: tools)
        self.session = live
        try await live.link.connect()
        try Task.checkCancellation()
        if let initial {
          self.selected = initial
          do {
            tools.surface = try await self.liveSurface(WindowDriver(initial))
          } catch {
            try Task.checkCancellation()
            if self.targetMode == .pinned { throw error }
            // Automatic mode can still accept an explicit "open" command.
            self.selected = nil
          }
        } else if self.targetMode == .pinned {
          throw LabError("固定的窗口已关闭，请重新选择。")
        }
        try Task.checkCancellation()
        tools.open = { [weak self] title in
          guard let self, self.epoch == id, self.targetMode != .pinned,
            let app = Launch.resolve(title), app.path != nil
          else {
            throw LabError("窗口已固定或无法唯一匹配应用名称。")
          }
          try await self.open(app)
          let driver = try await self.taskDriver(app)
          return try await self.liveSurface(driver)
        }
        tools.display = { [weak self] text in
          guard let self, self.epoch == id else { return }
          if !ContinuationPolicy.isPermissionPrompt(text) { self.log(text) }
        }
        live.onEvent = { [weak self] kind, text in
          guard let self, self.epoch == id else { return }
          switch kind {
          case "input":
            self.status = "正在思考"
            if Command.stopPhrase(text) {
              self.stop()
              return
            }
            self.input = text
            self.captions.transcript(text)
          case "interrupted":
            self.cursor.stop()
            self.status = "已打断，正在听…"
          case "finished":
            if self.status == "正在操作" || self.status == "正在思考" { self.log("正在听") }
          case "output":
            guard !ContinuationPolicy.isPermissionPrompt(text) else {
              self.status = "正在听"
              return
            }
            self.status = text
            self.captions.answer(text)
          default: break
          }
        }
        live.onFailure = { [weak self] e in
          guard let self, self.epoch == id else { return }
          self.stop()
          self.problem((e as? LabError) ?? LabError("Live 会话中断，已停止音频、画面与操作。"))
        }
        let (stream, pipe) = AsyncThrowingStream<Data, Error>.makeStream(
          bufferingPolicy: .bufferingOldest(36))
        self.audioPipe = pipe
        try self.mic.startLive(pipe)
        guard self.epoch == id, self.listening else { return }
        self.hearingPhase = "Live · 正在听"
        self.log(tools.surface == nil ? "Live 已连接，请说要打开的应用。" : "实时会话已连接，可以说话。")
        live.start(stream) { try await tools.frame() }
      } catch {
        guard self.epoch == id else { return }
        self.stop()
        self.problem((error as? LabError) ?? LabError("无法启动 Live，请检查模型连接和当前控制窗口。"))
      }
    }
  }
}

extension LiveControl {
  func remoteLiveTools() -> LiveTools {
    let tools=LiveTools()
    tools.recoverMisses=true
    if LiveVideoOptions.full {tools.mainCapture={try await PilotMainDisplay.snapshot()}}
    tools.foreground={ [weak self] in
      guard let self,self.remoteStop != nil,
            let active=NSWorkspace.shared.frontmostApplication else{return nil}
      let pid=WindowDriver.companionOwner(active)?.pid ?? active.processIdentifier
      guard let current=WindowRef.list().filter({$0.pid==pid}).lazy.compactMap({ref -> WindowDriver? in
                guard let driver=try? WindowDriver(ref) else{return nil}
                driver.realtimeBinding=true
                return driver.valid() || driver.dialog() != nil ? driver:nil
            }).first else{return nil}
      self.liveWindow=current.ref.name
      return MacSurface(driver:current,withImage:true,cursor:self.cursor,followsNewWindows:true)
    }
    tools.sketchAction={ [weak self] speech,raw,operation in
      try Task.checkCancellation()
      guard let self,self.remoteStop != nil, !Spoken.negated(speech),
            let screen=self.captions.screen else {throw LabError("没有可用的标注屏幕或绘制已取消")}
      let sketch=self.captions.sketch
      let order:SketchOrder
      if operation=="clear" {order = .clear}
      else if operation=="undo" {order = .undo}
      else if raw.isEmpty,let command=SketchOrder.parse(speech,visible: !sketch.marks.isEmpty) {
        order=command
      } else if raw.isEmpty,case .one(let id)?=sketch.removal.resolve(speech,marks:sketch.marks) {
        order = .remove(id)
      } else {
        guard !raw.isEmpty else {
          throw LiveLookupMiss(reason:"未收到绘图路径。请调用 sketch 提供完整路径，修正上一幅时 operation 用 replace。",controls:[])
        }
        do {
          let mark=try SketchOrder.decode(raw)
          if operation=="replace" {
            return sketch.replaceLast(mark,on:screen,shared:self.captions.display != nil)
          }
          order = .add(mark)
        }
        catch {throw LiveLookupMiss(reason:"绘图格式无效，按工具格式简化路径后重试",controls:[])}
      }
      return sketch.apply(order,on:screen,shared:self.captions.display != nil)
    }
    tools.systemAction={ [weak self] raw in
      try Task.checkCancellation()
      let phrase=Command.trim(raw)
      guard let self,self.remoteStop != nil,!Spoken.negated(phrase) else {throw LabError("未确认系统操作")}
      if let order=SystemOrder.parse(phrase) {return try await self.adjust(order)}
      let words=Spoken.clean(phrase)
      guard words.hasPrefix("退出"),let app=Launch.resolve(Command.trim(String(words.dropFirst(2)))),
            let process=self.manager.running(app),process.isActive,process.activationPolicy == .regular,
            process.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            let title=process.localizedName,Launch.key(title)==Launch.key(String(words.dropFirst(2)))
      else {throw LabError("请明确说出音量、亮度操作，或要退出的前台应用全名")}
      try Task.checkCancellation()
      guard process.terminate() else {throw LabError("应用未接受退出请求")}
      for _ in 0..<12 {
        try await Task.sleep(for:.milliseconds(100))
        if process.isTerminated {return "应用已退出"}
      }
      return "已请求退出，应用仍在运行，请查看是否有保存提示，勿重复退出"
    }
    refresh()
    if let front,let current=try? WindowDriver(front) {
      current.realtimeBinding=true
      tools.surface=MacSurface(driver:current,withImage:true,cursor:cursor,followsNewWindows:true)
    }
    tools.open={ [weak self] title in
      try Task.checkCancellation()
      guard let self,self.remoteStop != nil,let app=Launch.resolve(title),app.path != nil else {
        throw LabError("找不到唯一匹配的应用")
      }
      try await self.open(app)
      try Task.checkCancellation()
      let driver=try await self.taskDriver(app)
      driver.realtimeBinding=true
      try Task.checkCancellation()
      return try await self.liveSurface(driver)
    }
    return tools
  }
}
