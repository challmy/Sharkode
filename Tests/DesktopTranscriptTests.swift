// Appended to AgentHost.swift so the tests can exercise its private transcript path.
private enum DesktopTranscriptTests {
  private static let readBudget = 6 * 1024 * 1024

  private struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  private struct Fixture {
    let url: URL
    let id: String

    init(_ id: String) throws {
      self.id = id
      let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]!)
      let sessions = root.appendingPathComponent("sessions", isDirectory: true)
      try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
      url = sessions.appendingPathComponent("rollout-\(id).jsonl")
      try message("initial message", role: "UserMessage").write(to: url)
    }

    func append(_ data: Data) throws {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: data)
    }

    func read(since: UInt64? = nil, until: UInt64? = nil, maxBytes: UInt64 = UInt64(readBudget)) throws
      -> DesktopTranscript.Batch
    {
      try DesktopTranscript.read(path: url.path, id: id, until: until, since: since, maxBytes: maxBytes)
    }

    func catchUp(from anchor: UInt64, appendedBytes: Int) throws -> (rows: [String], largestStep: UInt64) {
      let end = anchor + UInt64(appendedBytes)
      var cursor = anchor
      var rows: [String] = []
      var largestStep: UInt64 = 0
      for _ in 0..<8 where cursor < end {
        let batch = try read(since: cursor)
        try expect(batch.end > cursor && batch.end <= end, "invalid catch-up cursor \(batch.end) from \(cursor)")
        rows.append(contentsOf: batch.rows.map(\.text))
        largestStep = max(largestStep, batch.end - cursor)
        cursor = batch.end
      }
      try expect(cursor == end, "cursor did not reach the end of the transcript")
      return (rows, largestStep)
    }
  }

  private static func expect(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
  }

  private static func message(_ text: String, role: String = "AgentMessage") throws -> Data {
    let item: [String: Any] = ["type": role, "content": [["type": "text", "text": text]]]
    return try event(["type": "item_completed", "item": item])
  }

  private static func event(_ payload: [String: Any]) throws -> Data {
    var record = Data(#"{"type":"event_msg","payload":"#.utf8)
    record.append(try JSONSerialization.data(withJSONObject: payload))
    record.append(contentsOf: "}\n".utf8)
    return record
  }

  private static func toolRecord(bytes: Int) -> Data {
    let prefix = Data(#"{"type":"tool","text":""#.utf8)
    let suffix = Data("\"}\n".utf8)
    return prefix + Data(repeating: 120, count: bytes - prefix.count - suffix.count) + suffix
  }

  private static func forwardCatchUp() throws {
    let fixture = try Fixture("forward")
    let initial = try fixture.read()
    var appended = try message("first new message")
    for _ in 0..<100 {
      appended.append(toolRecord(bytes: 65_536))
    }
    appended.append(try message("last new message"))
    try fixture.append(appended)
    let update = try fixture.catchUp(from: initial.end, appendedBytes: appended.count)
    try expect(update.rows == ["first new message", "last new message"], "catch-up returned \(update.rows)")
    try expect(update.largestStep <= UInt64(readBudget), "a catch-up read advanced past its byte budget")
  }

  private static func oversizedRecord() throws {
    let fixture = try Fixture("oversized")
    let initial = try fixture.read()
    var appended = try message("before oversized record")
    appended.append(toolRecord(bytes: 2 * readBudget + 2048))
    appended.append(try message("after oversized record"))
    try fixture.append(appended)
    let update = try fixture.catchUp(from: initial.end, appendedBytes: appended.count)
    try expect(update.rows == ["before oversized record", "after oversized record"], "oversized catch-up returned \(update.rows)")
    try expect(update.largestStep <= UInt64(readBudget), "an oversized record advanced past the byte budget")
  }

  private static func recordCrossesReadBoundary() throws {
    let fixture = try Fixture("boundary")
    let initial = try fixture.read()
    let text = "crossing record " + String(repeating: "x", count: 256)
    var appended = Data()
    for _ in 0..<95 {
      appended.append(toolRecord(bytes: 65_536))
    }
    appended.append(toolRecord(bytes: 65_536 - 200))
    appended.append(try message(text))
    appended.append(try message("after crossing"))
    try fixture.append(appended)
    let update = try fixture.catchUp(from: initial.end, appendedBytes: appended.count)
    try expect(update.rows == [text, "after crossing"], "a valid record crossing the byte boundary was lost or repeated")
  }

  private static func incompleteAppend() throws {
    let fixture = try Fixture("partial")
    let initial = try fixture.read()
    let complete = try message("complete record")
    let trailing = try message("eventually complete record")
    try fixture.append(complete + trailing.dropLast(5))
    let partial = try fixture.read(since: initial.end)
    try expect(partial.rows.map(\.text) == ["complete record"], "an incomplete record was emitted early")
    try expect(partial.end == initial.end + UInt64(complete.count), "the cursor advanced into a partial record")
    let unchanged = try fixture.read(since: partial.end)
    try expect(unchanged.rows.isEmpty && unchanged.end == partial.end, "an incomplete record changed its cursor")
    try fixture.append(Data(trailing.suffix(5)))
    let finished = try fixture.read(since: partial.end)
    try expect(finished.rows.map(\.text) == ["eventually complete record"], "a completed append was not recovered")
  }

  private static func newestAndOlderPages() throws {
    let fixture = try Fixture("backward")
    let newest = try message("last message")
    let noise = toolRecord(bytes: 2048)
    try fixture.append(noise + newest)
    let recent = try fixture.read(maxBytes: UInt64(newest.count + 100))
    try expect(recent.rows.map(\.text) == ["last message"], "the initial read did not show the newest message")
    let older = try fixture.read(until: recent.start)
    try expect(older.rows.map(\.text) == ["initial message"], "backward pagination skipped the older message")
    let preview = DesktopTranscript.latest(path: fixture.url.path, id: fixture.id)
    try expect(preview == "last message", "the newest transcript preview changed")
  }

  @MainActor private static func oneRefreshCatchesUp() async throws {
    let fixture = try Fixture("refresh")
    var appended = try event(["type": "task_started", "turn_id": "desktop-turn"])
    appended.append(try message("first refreshed message"))
    for _ in 0..<100 {
      appended.append(toolRecord(bytes: 65_536))
    }
    appended.append(try message("last refreshed message"))
    appended.append(try event(["type": "task_complete", "turn_id": "desktop-turn"]))
    let (page, notices) = try await AgentHost().refreshDesktopTranscriptFixture(
      path: fixture.url.path, id: fixture.id
    ) {
      try fixture.append(appended)
    }
    let texts = page.lines.map(\.text)
    try expect(
      texts == ["initial message", "first refreshed message", "last refreshed message"],
      "one refresh returned \(texts) with phase \(page.thread?.phase ?? "missing")"
    )
    try expect(page.thread?.phase == "turn_finished", "one refresh reported an old task phase")
    try expect(notices == ["turn_finished"], "one refresh published notices \(notices)")
  }

  @MainActor static func run() async {
    let cases: [(String, () async throws -> Void)] = [
      ("forward catch-up", forwardCatchUp),
      ("oversized record", oversizedRecord),
      ("record crossing the read boundary", recordCrossesReadBoundary),
      ("incomplete append", incompleteAppend),
      ("newest and older pages", newestAndOlderPages),
      ("one refresh catches up", oneRefreshCatchesUp),
    ]
    var failures = 0
    for (name, check) in cases {
      do {
        try await check()
        print("PASS \(name)")
      } catch {
        print("FAIL \(name): \(error)")
        failures += 1
      }
    }
    if failures > 0 { exit(EXIT_FAILURE) }
  }
}

extension AgentHost {
  fileprivate func refreshDesktopTranscriptFixture(path: String, id: String, append: () throws -> Void)
    async throws -> (ChatPage, [String])
  {
    let room = Room(ChatThread(id: id, title: "Desktop fixture", preview: "", updated: 0))
    room.path = path
    rooms[id] = room
    try await history(room)
    let handle = ChatCall.watch(id)
    follow([handle])
    try append()
    try await history(room)
    let response = page(room, ChatCall(op: .read, thread: id))
    var notices: [String] = []
    while let notice = next(handle), let kind = notice["kind"] {
      notices.append(kind)
    }
    return (response, notices)
  }
}

@main struct CheckDesktopTranscript {
  static func main() async {
    await DesktopTranscriptTests.run()
  }
}
