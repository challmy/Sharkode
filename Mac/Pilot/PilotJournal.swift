#if PILOT_HOST
import AppKit
import Vision
import UniformTypeIdentifiers

// One context per spoken turn, inherited by the planner and its child tasks.
// Only the dedicated local development bundle can create a journal.
final class PilotJournal: @unchecked Sendable {
  @TaskLocal static var current: PilotJournal?
  @TaskLocal static var speechLatency: Int64?
  @TaskLocal static var request = ""
  static let available = Bundle.main.bundleIdentifier == "org.example.community.host.pilotdev"
  static let key = "host.pilot.localJournal.v1"
  static var enabled: Bool { available && UserDefaults.standard.bool(forKey: key) }
  static let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("org.example.community.host.pilotdev/PilotJournal", isDirectory: true)
  private static let queue = DispatchQueue(label: "Pilot.LocalJournal", qos: .utility)
  private static let slots = DispatchSemaphore(value: 6)
  private static var generation = UUID() // queue only
  private let start = ContinuousClock.now
  private let directory: URL
  private var token: UUID?
  private var count = 0
  private var pictures = 0
  private var previous: Data?
  private var previousName = ""
  private let hide: Bool
  private static let sensitive = #"(?i)密码|口令|令牌|密钥|验证码|私钥|银行卡|信用卡|身份证|助记词|密码箱|password|passcode|secret|token|bearer|api[ _-]?key|authorization|cookie|sk-\w+"#
  static func clean(_ value: String) -> String {
    if value.range(of: sensitive, options: .regularExpression) != nil { return "［敏感内容已隐藏］" }
    var text = value.replacingOccurrences(of: #"(?i)https?://\S+|[\w.+-]+@[\w.-]+|/Users/[^\s]+|[a-z0-9_\-]{20,}|\d[\d -]{4,}\d"#,
      with: "［已隐藏］", options: .regularExpression)
    if let range = text.range(of: #"(?i)输入|粘贴|键入|发送给|发给|填入|写入|type |paste |send "#, options: .regularExpression) {
      text = String(text[..<range.upperBound]) + "［正文已隐藏］"
    }
    return String(text.prefix(240))
  }

  static func begin(_ command: String) -> PilotJournal? {
    guard enabled else { return nil }
    return PilotJournal(command, root: root)
  }
  #if PILOT_TEST
  static func fixture(_ command: String, root: URL) -> PilotJournal {
    PilotJournal(command, root: root)
  }
  func fixtureContents(_ file: String) throws -> String {
    try Self.queue.sync { try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8) }
  }
  #endif

  private init(_ command: String, root: URL) {
    directory = root.appendingPathComponent("turn-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8))")
    hide = command.range(of: Self.sensitive, options: .regularExpression) != nil
    Self.queue.async { [self] in
      token = Self.generation
      do {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var url = root
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try url.setResourceValues(flags)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        Self.prune(root)
        if Self.available {
          Self.queue.asyncAfter(deadline: .now() + 86400) { Self.prune(root) }
        }
      } catch { token = nil }
    }
    event("指令", command)
  }

  private static func prune(_ root: URL, all: Bool = false) {
    let fm = FileManager.default
    let urls = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
    for (index, url) in urls.filter({ $0.lastPathComponent.hasPrefix("turn-") })
      .sorted(by: { $0.lastPathComponent > $1.lastPathComponent }).enumerated() {
      let date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
      if all || index >= 12 || date.timeIntervalSinceNow < -86400 { try? fm.removeItem(at: url) }
    }
  }
  static func maintain(clear: Bool = false, show: Bool = false) {
    guard available else { return }
    queue.async {
      if clear || !enabled { generation = UUID() }
      prune(root, all: clear)
      if show {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        DispatchQueue.main.async { NSWorkspace.shared.open(root) }
      }
    }
  }

  // Store only a derived preview. Mask text, faces and barcodes locally before encoding.
  private static func preview(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1024
      ] as CFDictionary) else { return nil }
    let text = VNDetectTextRectanglesRequest()
    let faces = VNDetectFaceRectanglesRequest()
    let codes = VNDetectBarcodesRequest()
    do { try VNImageRequestHandler(cgImage: image).perform([text, faces, codes]) }
    catch { return nil }
    guard let words = text.results, let people = faces.results, let symbols = codes.results,
      let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    ctx.setFillColor(gray: 0.48, alpha: 1)
    for box in words.map(\.boundingBox) + people.map(\.boundingBox) + symbols.map(\.boundingBox) {
      ctx.fill(VNImageRectForNormalizedRect(box, image.width, image.height).insetBy(dx: -5, dy: -4))
    }
    let bytes = NSMutableData()
    guard let result = ctx.makeImage(),
      let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(writer, result, [kCGImageDestinationLossyCompressionQuality: 0.66] as CFDictionary)
    guard CGImageDestinationFinalize(writer), bytes.length < 300_000 else { return nil }
    return bytes as Data
  }

  func event(_ kind: String, _ detail: String = "", image: Data? = nil, point: CGPoint? = nil) {
    let elapsed = start.duration(to: .now).components
    let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
    let request = Self.request
    let stamp = Date()
    let capture = !hide && image != nil && Self.slots.wait(timeout: .now()) == .success
    let pixels = capture ? image : nil
    let hasImage = image != nil
    Self.queue.async { [self] in
      defer { if capture { Self.slots.signal() } }
      guard token == Self.generation, count < 500, !Self.available || Self.enabled else { return }
      count += 1
      autoreleasepool {
        var file = ""
        if let pixels {
          if previous == pixels { file = previousName }
          else if pictures < 24, let jpeg = Self.preview(pixels) {
            let name = String(format: "%03d.jpg", count)
            do {
              try jpeg.write(to: directory.appendingPathComponent(name), options: .atomic)
              file = name
              pictures += 1
              previous = pixels
              previousName = name
            } catch { }
          }
        }
        let message = (hide ? "" : Self.clean(detail)) + (hasImage && file.isEmpty ? "（未保存画面）" : "")
        let time = ISO8601DateFormatter().string(from: stamp)
        var row: [String: Any] = ["time": time, "ms": ms, "step": count, "request": request,
          "event": kind, "detail": message, "frame": file]
        if let point { row["windowRatio"] = [point.x, point.y] }
        if var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
          data.append(10)
          append(data, "events.jsonl")
        }
        var html = count == 1 ? """
          <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'">
          <title>Sharkode · Pilot</title><style>body{max-width:920px;margin:4em auto;padding:0 20px;background:#f8f8f4;color:#222;font:16px/1.6 system-ui}article{border-top:1px solid #ddd;padding:10px 0;overflow-wrap:anywhere}small{color:#686868;font-variant-numeric:tabular-nums}figure{position:relative;margin:10px 0}img{display:block;width:100%}i{position:absolute;width:14px;height:14px;transform:translate(-50%,-50%);border-radius:50%;background:red;border:2px solid white}</style>
          <h1>Sharkode · Pilot</h1><p>\(time) · 本机脱敏记录 · 红点为派发位置，时间从收到指令起算</p>
          """ : ""
        let safe = message.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        html += "<article><small>\(count) · +\(ms) ms · \(request)</small>　<b>\(kind)</b>　\(safe)"
        if !file.isEmpty {
          html += "<figure><img src=\"\(file)\">"
          if let p = point { html += "<i style=\"left:\(p.x * 100)%;top:\(p.y * 100)%\"></i>" }
          html += "</figure>"
        }
        append(Data((html + "</article>\n").utf8), "回放.html")
      }
    }
  }
  private func append(_ data: Data, _ file: String) {
    let url = directory.appendingPathComponent(file)
    if !FileManager.default.fileExists(atPath: url.path) {
      _ = FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    guard let handle = try? FileHandle(forWritingTo: url) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data)
  }
  @MainActor private var lastWindow: WindowRef?
  @MainActor private var lastImage: Data?
  @MainActor private var pending: Task<Void, Never>?
  @MainActor func observed(_ window: WindowRef, _ png: Data?) {
    let after = pending != nil
    pending?.cancel()
    pending = nil
    lastWindow = window
    lastImage = png
    event(after ? "操作后观察" : "观察窗口", window.name, image: png)
  }
  @MainActor func clicked(_ p: CGPoint, driver: WindowDriver) {
    let window = driver.ref
    let box = window.box
    guard box.width > 0, box.height > 0 else { return }
    let ratio = CGPoint(x: (p.x-box.minX)/box.width, y: (p.y-box.minY)/box.height)
    event("点击已派发", "桌面 (\(Int(p.x)), \(Int(p.y)))",
      image: lastWindow == window ? lastImage : nil, point: ratio)
    pending?.cancel()
    guard !hide, lastWindow == window, lastImage != nil else { return }
    pending = Task { @MainActor [self] in
      do {
        try await Task.sleep(for: .milliseconds(420))
        guard driver.valid(), driver.ref == window, driver.dialog() == nil else { return }
        let fresh = try await driver.snapshot(retry: false)
        try Task.checkCancellation()
        self.observed(window, fresh.png)
      } catch {}
    }
  }
  func reply(_ raw: String) {
    for line in raw.split(whereSeparator: \.isNewline).prefix(5) {
      if let id = Int(line), (0...999).contains(id) { event("模型选项", String(id)); continue }
      guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String:Any],
        let action = row["action"] as? String, action.range(of: "^[a-zA-Z_]{1,30}$", options: .regularExpression) != nil
      else { event("模型输出", "非动作文本，已隐藏"); break }
      let value = row["value"] as? String ?? ""
      let safe = ["click","point","drag","scroll","layout","layoutFinal","key","find","expect","route"].contains(action)
      event("模型建议", action + (safe ? " " + value : "（参数已隐藏）"))
    }
  }
}
#endif
