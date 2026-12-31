import AppKit
import Carbon.HIToolbox
import ImageIO
import SwiftUI

struct PilotSnapshot {
  struct Stamp {
    let wall = Date()
    let instant = ContinuousClock.now
  }
  let png: Data
  let stamp: Stamp
}

// Timing and image provenance travel with the observation. Nothing here is
// encoded into an action, a follow-up prompt or analytics.
struct PilotDecision {
  let input: Data?
  var paired = false
  var started: ContinuousClock.Instant? = nil
  var received = ContinuousClock.now
  var live = false
  var rendered: PilotMarks? = nil
  var elapsed: Int? { started.map { Self.ms($0.duration(to: received)) } }
  static func ms(_ span: Duration) -> Int {
    let parts = span.components
    return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
  }
}

struct PilotClickPlan {
  var source: String
  var raw: [Int]?
  var expected: String?
  var label: String?
  var association: String? = nil
  var desktop: CGPoint
  var window: WindowRef?
  var original: Data?
  var stamp: PilotSnapshot.Stamp?
  var decision: PilotDecision?

  static func local(
    _ p: CGPoint, source: String, label: String? = nil,
    window: WindowRef? = nil, snapshot: PilotSnapshot? = nil
  ) -> Self {
    Self(
      source: source, label: label, desktop: p, window: window, original: snapshot?.png,
      stamp: snapshot?.stamp)
  }

  static func point(_ x: Int, _ y: Int, frame: PilotFrame, expected: String? = nil) throws -> Self {
    guard let window = frame.window, frame.image != nil else { throw LabError("诊断缺少原窗口，未点击") }
    let p = try WindowRef.point(x, y, in: window.box)
    return Self(
      source: frame.decision?.live == true ? "Live 坐标" : "模型坐标",
      raw: [x, y], expected: expected, association: frame.association(.point(x, y)),
      desktop: p, window: window,
      original: frame.decision?.live == true && frame.image == frame.decision?.input
        ? nil : frame.image,
      stamp: frame.stamp, decision: frame.decision)
  }

  // target is display-only. Never relax the production two-field action
  // parser. Even an otherwise valid debug reply has no path to a click.
  static func modelPoint(_ reply: String, frame: PilotFrame) throws -> Self? {
    guard reply.utf8.count <= 4096 else { return nil }
    var text = reply
    var expected: String?
    if var row = PilotJSON.flatFields(Data(PilotJSON.unfence(reply).utf8)), row.count == 3,
      let target = row.removeValue(forKey: "target") as? String,
      let data = try? JSONSerialization.data(withJSONObject: row)
    {
      text = String(decoding: data, as: UTF8.self)
      expected = String(target.prefix(80)).components(separatedBy: .controlCharacters).joined()
    }
    guard case .point(let x, let y)? = try? DesktopStep.decode(text) else { return nil }
    return try point(x, y, frame: frame, expected: expected)
  }

  // The model's point is normalized against the current window ONLY, even
  // when the submitted bitmap contains two side-by-side observations.
  func unit(in box: CGRect) -> CGPoint {
    if let raw, raw.count == 2 {
      return CGPoint(x: CGFloat(raw[0]) / 1000, y: CGFloat(raw[1]) / 1000)
    }
    return CGPoint(x: (desktop.x - box.minX) / box.width, y: (desktop.y - box.minY) / box.height)
  }

  func imageUnit(in box: CGRect) -> CGPoint {
    let u = unit(in: box)
    return decision?.paired == true ? CGPoint(x: (1 + u.x) / 2, y: u.y) : u
  }

  static func decode(_ data: Data?) -> CGImage? {
    guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else {
      return nil
    }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  static func sceneChanged(_ before: Data, _ after: Data) -> Bool {
    guard before != after, let a = decode(before), let b = decode(after) else { return false }
    if a.width != b.width || a.height != b.height { return true }
    func thumbnail(_ image: CGImage) -> [UInt8]? {
      var bytes = [UInt8](repeating: 0, count: 24 * 16)
      return bytes.withUnsafeMutableBytes { buffer in
        guard let context = CGContext(data: buffer.baseAddress, width: 24, height: 16,
          bitsPerComponent: 8, bytesPerRow: 24, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 24, height: 16))
        return Array(buffer)
      }
    }
    guard let left = thumbnail(a), let right = thumbnail(b) else { return false }
    let differences = left.indices.filter { abs(Int(left[$0]) - Int(right[$0])) >= 36 }
    return differences.count * 100 > left.count * 35
  }

  // Compare matching crops of the two uncompressed captures, never a JPEG
  // against a PNG. CGImage.cropping uses the same top-left origin as point.
  static func stable(before: Data, after: Data, box: CGRect, at point: CGPoint) -> Bool {
    guard box.contains(point), !before.isEmpty else { return false }
    if before == after { return true }
    guard let delta = change(before: before, after: after, box: box, at: point) else { return false }
    // Percentages of pixels changing by at least 24 levels in any channel.
    return delta.near < 4 && delta.row < 1.5
  }
  struct Difference {
    let near: Double
    let row: Double
    let before, after: CGImage
    let marker: CGPoint
  }
  static func change(before: Data?, after: Data?, box: CGRect, at point: CGPoint) -> Difference? {
    guard box.width > 0, box.height > 0, box.contains(point),
      let old = decode(before), let fresh = decode(after),
      old.width == fresh.width, old.height == fresh.height
    else { return nil }
    let sx = CGFloat(old.width) / box.width
    let sy = CGFloat(old.height) / box.height
    let area = CGRect(
      x: (point.x - box.minX - 32) * sx, y: (point.y - box.minY - 32) * sy,
      width: 64 * sx, height: 64 * sy
    ).integral
      .intersection(CGRect(x: 0, y: 0, width: old.width, height: old.height))
    // Identical repeated icons can conceal a completely different list item.
    // Also sample the horizontal strip containing its surrounding labels.
    let band = CGRect(x: 0, y: area.minY, width: CGFloat(old.width), height: area.height)
    guard !area.isEmpty, band.width <= 4096, band.height <= 512,
      let before = old.cropping(to: band), let after = fresh.cropping(to: band)
    else { return nil }
    func pixels(_ crop: CGImage) -> [UInt8]? {
      var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
      let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard
          let ctx = CGContext(
            data: buffer.baseAddress, width: crop.width, height: crop.height,
            bitsPerComponent: 8, bytesPerRow: crop.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return false }
        ctx.draw(crop, in: CGRect(origin: .zero, size: band.size))
        return true
      }
      return ok ? bytes : nil
    }
    guard let a = pixels(before), let b = pixels(after), a.count == b.count, !a.isEmpty else {
      return nil
    }
    var row = 0
    var near = 0
    let columns = Int(area.minX)..<Int(area.maxX)
    for i in stride(from: 0, to: a.count, by: 4) {
      if (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) >= 24 }) {
        row += 1
        if columns.contains((i / 4) % before.width) { near += 1 }
      }
    }
    return Difference(
      near: Double(near) * 100 / Double(columns.count * before.height),
      row: Double(row) * 100 / Double(a.count / 4), before: before, after: after,
      marker: CGPoint(
        x: (point.x - box.minX) / box.width,
        y: ((point.y - box.minY) * sy - band.minY) / band.height))
  }
}

@MainActor protocol PilotClickPreviewing {
  func previewClick(_ plan: PilotClickPlan) async throws -> Never
}

extension MacSurface: PilotClickPreviewing {
  func previewClick(_ plan: PilotClickPlan) async throws -> Never {
    try await PilotClickProbe.shared.preview(plan, driver: driver)
  }
}

@MainActor final class PilotClickProbe: ObservableObject {
  static let shared = PilotClickProbe()
  #if PILOT_TEST
    static let available = true
  #else
    static let available = Bundle.main.bundleIdentifier == "org.example.community.host.pilotdev"
  #endif
  @Published private(set) var enabled = false
  @Published private(set) var mode = PilotMarkMode.both
  func select(_ choice: PilotMarkMode) {
    guard Self.available, enabled, mode != choice else { return }
    dismiss()
    generation += 1
    mode = choice
  }
  private(set) var generation = 0
  private var sequence = 0
  private var marker: NSPanel?
  private var panel: NSPanel?
  private var expiry: Task<Void, Never>?
  func enable(_ on: Bool) {
    guard Self.available, enabled != on else { return }
    dismiss()
    generation += 1
    sequence = 0
    enabled = on
  }
  func dismiss() {
    expiry?.cancel()
    expiry = nil
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
    marker?.orderOut(nil)
    marker = nil
  }

  func preview(_ plan: PilotClickPlan, driver: WindowDriver) async throws -> Never {
    try Task.checkCancellation()
    guard enabled else { throw LabError("点击诊断已关闭，这一步未执行") }
    let session = generation
    dismiss()
    let ref = plan.window ?? driver.ref
    let point = plan.desktop
    func available() -> Bool {
      ref == driver.ref && ref.box.contains(point) && driver.valid() && !IsSecureEventInputEnabled()
        && driver.exposed(point)
    }
    let current = available() && plan.original != nil ? try? await driver.snapshot() : nil
    let change = await Task.detached(priority: .userInitiated) {
      PilotClickPlan.change(before: plan.original, after: current?.png, box: ref.box, at: point)
    }.value
    try Task.checkCancellation()
    guard enabled, generation == session else { throw LabError("诊断已切换，这一步未执行") }
    let exposed = available()
    let screenPoint = WindowDriver.screen(point)
    guard
      let screen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) })
        ?? NSScreen.main
    else { throw LabError("当前显示器不可用，已拦截点击") }
    let visible = exposed && screen.frame.contains(screenPoint)
    let hit = visible ? (try? driver.hit(point)) : nil
    let role = hit.flatMap { WindowDriver.attr($0, kAXRoleAttribute) as? String }
    sequence += 1
    let sample = PilotProbeView(
      plan: plan, box: ref.box, display: screen.frame.size,
      current: current, change: change, visible: visible, role: role, sequence: sequence,
      close: { [weak self] in self?.dismiss() })
    show(sample, point: screenPoint, visible: visible, area: screen.visibleFrame)
    expiry = Task { [weak self] in
      for _ in 0..<80 {
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        guard let self else { return }
        if IsSecureEventInputEnabled()
          || NSWorkspace.shared.frontmostApplication?.processIdentifier != ref.pid
        {
          break
        }
        if self.marker != nil, driver.ref != ref || !ref.unchanged() || !driver.exposed(point) {
          self.marker?.orderOut(nil)
          self.marker = nil
        }
      }
      self?.dismiss()
    }
    throw LabError("点击诊断 · 已拦截本次点击，请在 Mac 查看红点")
  }

  private func show(_ sample: PilotProbeView, point: CGPoint, visible: Bool, area: CGRect) {
    func floating(_ bounds: CGRect) -> NSPanel {
      let p = NSPanel(
        contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
      p.isOpaque = false
      p.backgroundColor = .clear
      p.level = .statusBar
      p.isReleasedWhenClosed = false
      p.isRestorable = false
      p.hidesOnDeactivate = false
      p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
      return p
    }
    let width = min(406, area.width - 16)
    let view = NSHostingView(rootView: sample.frame(width: width))
    let size = view.fittingSize
    let frame = Self.placement(size: size, area: area, avoiding: point)
    let p = floating(frame)
    p.isMovableByWindowBackground = true
    p.hasShadow = true
    p.contentView = view
    p.orderFrontRegardless()
    panel = p
    guard visible else { return }
    let dot = floating(CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24))
    dot.ignoresMouseEvents = true
    dot.hasShadow = false
    dot.contentView = NSHostingView(rootView: PilotRedDot().frame(width: 24, height: 24))
    dot.orderFrontRegardless()
    marker = dot
  }

  static func placement(size: CGSize, area: CGRect, avoiding point: CGPoint) -> CGRect {
    let corners = [
      CGPoint(x: area.minX + 10, y: area.maxY - size.height - 10),
      CGPoint(x: area.maxX - size.width - 10, y: area.maxY - size.height - 10),
      CGPoint(x: area.minX + 10, y: area.minY + 10),
      CGPoint(x: area.maxX - size.width - 10, y: area.minY + 10),
    ]
    return corners.map { CGRect(origin: $0, size: size) }.max {
      hypot(point.x - $0.midX, point.y - $0.midY) < hypot(point.x - $1.midX, point.y - $1.midY)
    }!
  }
}

private struct PilotRedDot: View {
  var body: some View {
    ZStack {
      Circle().stroke(.white, lineWidth: 3).frame(width: 15, height: 15)
      Circle().stroke(Color.red, lineWidth: 1.5).frame(width: 15, height: 15)
      Circle().fill(Color.red).frame(width: 6, height: 6)
    }.shadow(color: .black.opacity(0.65), radius: 1.5).allowsHitTesting(false)
  }
}

struct PilotProbeView: View {
  let plan: PilotClickPlan
  let box: CGRect
  let display: CGSize
  let current: PilotSnapshot?
  let change: PilotClickPlan.Difference?
  let visible: Bool
  let role: String?
  let sequence: Int
  let close: () -> Void

  private func dimensions(_ s: CGSize) -> String { "\(Int(s.width)) × \(Int(s.height))" }
  private func coords(_ p: CGPoint) -> String {
    String(format: "(%.1f, %.1f)", Double(p.x), Double(p.y))
  }
  private func cell(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).foregroundStyle(.secondary).font(.caption)
      Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        .lineLimit(1).minimumScaleFactor(0.76)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
  private func thumb(_ image: CGImage, unit: CGPoint) -> some View {
    Image(decorative: image, scale: 1)
      .resizable().aspectRatio(contentMode: .fit)
      .overlay {
        GeometryReader { proxy in
          PilotRedDot().scaleEffect(0.78)
            .position(x: unit.x * proxy.size.width, y: unit.y * proxy.size.height)
        }
      }
  }
  var body: some View {
    let basis = PilotClickPlan.decode(plan.decision?.input ?? plan.original)
    let unit = plan.imageUnit(in: box)
    let pair = plan.decision?.paired == true
    let age = plan.stamp.flatMap { first in
      current.map { PilotDecision.ms(first.instant.duration(to: $0.stamp.instant)) }
    }
    VStack(alignment: .leading, spacing: 11) {
      HStack {
        Image(systemName: "scope").foregroundStyle(.red)
        Text("点击诊断  \(String(format: "%02d", sequence))").font(.headline)
        Text("已拦截").font(.caption.bold()).foregroundStyle(.orange)
        Spacer()
        Text(plan.source).font(.caption).foregroundStyle(.secondary)
        Button(action: close) { Image(systemName: "xmark.circle.fill").font(.title3) }
          .buttonStyle(.plain).accessibilityLabel("关闭诊断预览")
      }
      if let basis {
        thumb(basis, unit: unit)
          .frame(maxWidth: .infinity, maxHeight: 168)
          .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
      }
      if let expected = plan.expected, !expected.isEmpty {
        Text("模型预期 · " + expected).font(.system(.body, weight: .semibold)).lineLimit(2)
      } else {
        Text(plan.label.map { "选中控件 · " + $0 } ?? "模型未提供目标名")
          .font(.body).lineLimit(2)
      }
      if let info = plan.association {
        Text(info).font(.caption).foregroundStyle(.secondary).lineLimit(2)
      }
      HStack {
        cell(
          plan.decision?.input == nil ? "本机截图 · 未传模型" : (pair ? "模型输入 · 右半为当前" : "模型输入"),
          basis.map { "\($0.width) × \($0.height) px" } ?? "无图")
        cell("所在屏幕", dimensions(display) + " pt")
        cell("目标窗口", dimensions(box.size) + " pt")
      }
      HStack {
        cell("模型坐标 · 千分比", plan.raw.map { "(\($0[0]), \($0[1]))" } ?? "未返回坐标")
        cell(
          "图中位置 · px",
          basis.map {
            coords(CGPoint(x: CGFloat($0.width) * unit.x, y: CGFloat($0.height) * unit.y))
          } ?? "—")
        cell("拟点击 · 桌面 pt", coords(plan.desktop))
      }
      HStack {
        cell(
          "截图时间",
          plan.stamp.map {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "HH:mm:ss.SSS"
            return format.string(from: $0.wall)
          } ?? "—")
        cell("决策耗时", plan.decision?.elapsed.map { "\($0) ms" } ?? "—")
        cell("两次截图间隔", age.map { "\($0) ms" } ?? "—")
      }
      if let change {
        VStack(spacing: 4) {
          ForEach(0..<2, id: \.self) { i in
            HStack(spacing: 8) {
              Text(i == 0 ? "原图" : "复查").font(.caption).foregroundStyle(.secondary)
              thumb(i == 0 ? change.before : change.after, unit: change.marker)
                .frame(maxWidth: .infinity, maxHeight: 36)
            }
          }
        }
      }
      Divider()
      HStack {
        cell("目标变化 · 64 pt", change.map { String(format: "%.1f%%", $0.near) } ?? "不可比较")
        cell("同一行变化", change.map { String(format: "%.1f%%", $0.row) } ?? "不可比较")
        cell("可见性", visible ? "落点可见" : "遮挡或窗口已变")
        cell("当前位置控件", role ?? "未确认")
      }
    }.padding(15)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
      .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.14)))
      .environment(\.colorScheme, .dark)
  }
}

struct PilotProbeOptions: View {
  @ObservedObject private var probe = PilotClickProbe.shared
  var body: some View {
    if probe.enabled {
      Picker("单图对照", selection: Binding(get: { probe.mode }, set: probe.select)) {
        ForEach(PilotMarkMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented)
    }
  }
}

struct PilotProbeSwitch: View {
  @ObservedObject private var probe = PilotClickProbe.shared
  var body: some View {
    if PilotClickProbe.available {
      Toggle("点击诊断 · 仅预览落点", isOn: Binding(get: { probe.enabled }, set: probe.enable))
        .help("拦截 Pilot 的坐标点击并结束该步。其他指令仍会执行。预览仅在本机保留 20 秒。")
    }
  }
}
