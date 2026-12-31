import Foundation

struct GeminiProfile: Codable, Equatable {
  static let standard =
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
  static let storage = "host.pilot.geminiLive.v1"
  var endpoint = standard
  var model = "gemini-4-live"
  var key = ""
  var bearer = false
  var enabled = true

  func request() throws -> URLRequest {
    guard let c = URLComponents(string: endpoint), let url = c.url,
      c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
      let host = c.host, !host.isEmpty, c.path.count > 1,
      c.scheme == "wss" || (c.scheme == "ws" && host == "127.0.0.1")
    else { throw LabError("请填写完整的 wss:// 地址，不要把密钥放在地址中。") }
    guard !key.isEmpty, key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
      !model.isEmpty, model.count <= 128, !model.contains("/"),
      model.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
    else { throw LabError("请填写有效的模型 ID 和 Live 密钥。") }
    var request = URLRequest(url: url)
    request.setValue(
      bearer ? "Bearer " + key : key,
      forHTTPHeaderField: bearer ? "Authorization" : "x-goog-api-key")
    return request
  }
}

// All three pumps share one socket. Screen and audio never pass through the chat client.
@MainActor final class GeminiLink {
  typealias Object = [String: Any]
  private let socket: URLSessionWebSocketTask
  private let session: URLSession
  private let model: String
  private var closed = false
  init(_ config: GeminiProfile) throws {
    let req = try config.request()
    let options = URLSessionConfiguration.ephemeral
    options.httpCookieStorage = nil
    options.urlCredentialStorage = nil
    options.urlCache = nil
    session = URLSession(configuration: options, delegate: NoRedirects(), delegateQueue: nil)
    socket = session.webSocketTask(with: req)
    socket.maximumMessageSize = 4_000_000
    model = config.model
  }
  func close() {
    if closed { return }
    closed = true
    socket.cancel(with: .normalClosure, reason: nil)
    session.invalidateAndCancel()
  }
  func connect() async throws {
    let deadline = Task {
      try await Task.sleep(for: .seconds(15))
      self.close()
    }
    defer { deadline.cancel() }
    socket.resume()
    do {
      try await withTaskCancellationHandler {
        try await send([
          "setup": [
            "model": "models/" + model,
            "generationConfig": ["responseModalities": ["TEXT"]],
            "inputAudioTranscription": Object(),
            "contextWindowCompression": ["slidingWindow": Object()],
            "realtimeInputConfig": [
              "activityHandling": "START_OF_ACTIVITY_INTERRUPTS",
              "automaticActivityDetection": ["silenceDurationMs": 300],
            ],
            "systemInstruction": ["parts": [["text": LiveTools.instructions]]],
            "tools": [["functionDeclarations": LiveTools.declarations]],
          ] as Object
        ])
        let message = try await receive()
        guard message["setupComplete"] is Object else { throw LabError("未收到 Gemini Live 就绪事件。") }
      } onCancel: { [socket] in
        socket.cancel(with: .goingAway, reason: nil)
      }
    } catch {
      try Task.checkCancellation()
      if let e = error as? LabError { throw e }
      let status = (socket.response as? HTTPURLResponse)?.statusCode
      let info = status.map { $0 == 101 ? "连接后未能建立会话" : "HTTP \($0)" } ?? "连接超时或网络错误"
      throw LabError("Gemini Live · " + info + "。请检查 WSS、密钥及模型的 TEXT 输出支持。")
    }
  }
  func send(_ object: Object) async throws {
    try Task.checkCancellation()
    guard !closed else { throw CancellationError() }
    let data = try JSONSerialization.data(withJSONObject: object)
    try await socket.send(.string(String(decoding: data, as: UTF8.self)))
  }
  func receive() async throws -> Object {
    let data: Data
    switch try await socket.receive() {
    case .data(let bytes): data = bytes
    case .string(let str): data = Data(str.utf8)
    @unknown default: throw LabError("不支持的 Live 数据。")
    }
    try Task.checkCancellation()
    guard !closed, let msg = try JSONSerialization.jsonObject(with: data) as? Object else {
      throw LabError("Live 数据不完整。")
    }
    if let error = msg["error"] as? Object {
      let code = error["code"] as? Int ?? 0
      if let message = error["message"] as? String,
        message.lowercased().contains("modalit") || message.lowercased().contains("audio only")
      {
        throw LabError("Live 服务拒绝输出格式，请确认支持 TEXT 文字输出。")
      }
      throw LabError("Live 服务拒绝请求（\(code)），请检查模型权限、参数和额度。")
    }
    if msg["goAway"] != nil { throw LabError("实时会话即将结束，已停止。请重新点麦克风。") }
    return msg
  }
}

// UI actions are serialized. Reading the socket never waits for a click, a review or a spoken answer.
@MainActor final class GeminiLive {
  typealias Object = GeminiLink.Object
  let link: GeminiLink
  let tools: LiveTools
  var onEvent: (String, String) -> Void = { _, _ in }
  var onFailure: (Error) -> Void = { _ in }
  private var pumps = [Task<Void, Never>]()
  private var action: Task<Void, Never>?
  private var calls = [(String, String, Object)]()
  private var seen = Set<String>()
  private var current: String?
  private var ended = false
  private var heardAt: ContinuousClock.Instant?
  private var turnActions = 0
  private var activity = ContinuousClock.now
  private var transcript = "", reply = ""
  private var freshInput = false
  init(_ config: GeminiProfile, tools: LiveTools) throws {
    link = try GeminiLink(config)
    self.tools = tools
  }
  func interrupt() {
    calls.removeAll()
    action?.cancel()
    reply = ""
    freshInput = true
    tools.reset()
  }
  func close() {
    guard !ended else { return }
    ended = true
    interrupt()
    pumps.forEach { $0.cancel() }
    pumps.removeAll()
    link.close()
  }
  private func fail(_ e: Error) {
    guard !ended else { return }
    close()
    onFailure(e)
  }
  private func pump(_ run: @escaping () async throws -> Void) {
    pumps.append(
      Task {
        do { try await run() } catch { if !Task.isCancelled { self.fail(error) } }
      })
  }
  func start(_ audio: AsyncThrowingStream<Data, Error>, frame: @escaping () async throws -> Data?) {
    pump {
      for try await pcm in audio {
        try Task.checkCancellation()
        if pcm.withUnsafeBytes({ bytes in
          stride(from: 0, to: bytes.count - 1, by: 4).contains {
            abs(Int(bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))) > 600
          }
        }) {
          self.activity = .now
          self.heardAt = .now
        }
        try await self.link.send([
          "realtimeInput": [
            "audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm.base64EncodedString()]
          ]
        ])
      }
      throw LabError("麦克风输入结束。")
    }
    pump {
      while !Task.isCancelled {
        let version = self.tools.generation
        if let jpeg = try await frame(), version == self.tools.generation,
          jpeg != self.tools.lastFrame
        {
          try await self.link.send([
            "realtimeInput": [
              "video": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]
            ]
          ])
          if version == self.tools.generation { self.tools.didSend(jpeg) }
        }
        try await Task.sleep(for: .seconds(self.activity.duration(to: .now) < .seconds(3) ? 1 : 3))
      }
    }
    pump {
      while !Task.isCancelled { try self.handle(await self.link.receive()) }
    }
  }
  private func handle(_ message: Object) throws {
    guard !ended else { return }
    if let ids = (message["toolCallCancellation"] as? Object)?["ids"] as? [String] {
      calls.removeAll { ids.contains($0.0) }
      if let current, ids.contains(current) { action?.cancel() }
    }
    if let body = message["serverContent"] as? Object {
      let interrupted = body["interrupted"] as? Bool == true
      if interrupted {
        interrupt()
        onEvent("interrupted", "")
      }
      if let part = body["inputTranscription"] as? Object, let text = part["text"] as? String {
        if freshInput {
          transcript = ""
          freshInput = false
        }
        transcript = String((transcript + text).suffix(800))
        onEvent("input", transcript)
        if part["finished"] as? Bool == true { freshInput = true }
      }
      if interrupted || ended { return }
      if let parts = (body["modelTurn"] as? Object)?["parts"] as? [Object] {
        for part in parts where part["thought"] as? Bool != true {
          // Only user-facing text can reach the panel. Ignore inline media and reasoning.
          guard let text = part["text"] as? String, !text.isEmpty else { continue }
          reply = String((reply + text).suffix(500))
          onEvent("output", reply)
        }
      }
      if body["turnComplete"] as? Bool == true {
        reply = ""
        freshInput = true
        heardAt = nil
        turnActions = 0
        onEvent("finished", "")
        (tools.surface as? MacSurface)?.newTurn()
        tools.reset()
      }
    }
    if let batch = (message["toolCall"] as? Object)?["functionCalls"] as? [Object] {
      for call in batch {
        guard let id = call["id"] as? String, !id.isEmpty, id.count <= 256,
          let name = call["name"] as? String
        else { throw LabError("缺少工具调用标识，已停止。") }
        if !seen.insert(id).inserted { continue }
        guard calls.count < 12, seen.count <= 1024 else { throw LabError("Live 操作积压，已停止。") }
        calls.append((id, name, call["args"] as? Object ?? [:]))
      }
      dispatchNext()
    }
  }
  private func dispatchNext() {
    guard !ended, action == nil, !calls.isEmpty else { return }
    let (id, name, args) = calls.removeFirst()
    current = id
    let recentAudio = heardAt.map { $0.duration(to: .now) < .seconds(90) } ?? false
    turnActions += 1
    let withinLimit = turnActions <= 24
    activity = .now
    action = Task {
      defer {
        self.current = nil
        self.action = nil
        self.dispatchNext()
      }
      var result: Object
      do {
        try Task.checkCancellation()
        guard withinLimit else { throw LabError("本轮操作次数已达上限，请等待下一句。") }
        guard recentAudio else { throw LabError("未检测到语音请求，请等待用户发话。") }
        result = try await self.tools.call(name, args)
      } catch {
        if PilotClickProbe.shared.enabled, name == "act",
          let verb = args["action"] as? String, ["point", "click"].contains(verb) {
          // The next queued action could type into an unfocused control.
          // Don't feed a deliberately intercepted click back as a retry.
          self.fail((error as? LabError) ?? LabError("点击诊断已停止本轮 Live 操作"))
          return
        }
        result = ["error": (error as? LabError)?.message ?? "无法核实操作，请重新观察。"]
      }
      guard !Task.isCancelled, !self.ended else { return }
      do {
        try await self.link.send([
          "toolResponse": [
            "functionResponses": [["id": id, "name": name, "response": result] as Object]
          ]
        ])
      } catch { if !Task.isCancelled { self.fail(error) } }
    }
  }
}
