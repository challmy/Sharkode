import AppKit
import SwiftUI

// Synthetic inputs only. The model sees a rendered list, never its correct
// bounding boxes. There is no DesktopSurface, accessibility or input driver.
@MainActor struct PilotClickTrial {
  let index: Int
  let box: CGRect
  let png: Data
  let fresh: Data
  let input: Data
  let paired: Bool
  let target: CGRect
  let finalTarget: CGRect
  let goal: String

  init(_ index: Int) throws {
    let group = index / 5
    let width = [760, 1024, 690, 880][group]
    let height = [448, 600, 466, 540][group]
    let origin = [
      CGPoint(x: 48, y: 74), CGPoint(x: -1490, y: 15),
      CGPoint(x: 250, y: -830), CGPoint(x: 184, y: 95),
    ][group]
    let scale: CGFloat = [1, 1.375, 0.8, 1.1][group]
    let rect = CGRect(
      x: origin.x, y: origin.y, width: CGFloat(width) * scale,
      height: CGFloat(height) * scale)
    let names = ["远洋", "林间", "落日", "清晨", "星河", "云海"]
    let title = names[(index * 5 + 3) % 6]
    let selected = [4, 1, 5, 0, 2, 0, 3, 4, 5, 1, 3, 0, 5, 2, 4, 1, 5, 2, 0, 3][index]
    let column = (index * 7 + index / 4) % 3
    let margin = CGFloat(16 + index % 4 * 7)
    let button = (CGFloat(width) - margin * 2 - 28) / 3
    let rowHeight = CGFloat(height - 90) / 6
    func area(_ row: Int, _ col: Int) -> CGRect {
      CGRect(
        x: margin + CGFloat(col) * (button + 14), y: 74 + rowHeight * CGFloat(row),
        width: button, height: rowHeight - 8
      ).integral
    }
    func scene(_ row: Int) throws -> Data {
      guard
        let bitmap = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: width,
          pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
          isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: bitmap)
      else { throw LabError("无法生成诊断图") }
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      NSGraphicsContext.current = context
      NSColor(white: 0.96, alpha: 1).setFill()
      NSRect(x: 0, y: 0, width: width, height: height).fill()
      func text(_ s: String, x: CGFloat, y: CGFloat, size: CGFloat) {
        (s as NSString).draw(
          at: CGPoint(x: x, y: CGFloat(height) - y - size * 0.63),
          withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor(white: 0.12, alpha: 1),
          ])
      }
      text("Pilot    /    素材库     \(index+1)", x: margin, y: 35, size: 24)
      for i in 0..<6 {
        let name = names[(names.firstIndex(of: title)! + 6 + i - row) % 6]
        for j in 0..<3 {
          let r = area(i, j)
          let tile = CGRect(
            x: r.minX, y: CGFloat(height) - r.maxY, width: r.width, height: r.height)
          NSColor.white.setFill()
          NSBezierPath(roundedRect: tile, xRadius: 10, yRadius: 10).fill()
          text(name + "  ·  " + ["一", "二", "三"][j], x: r.minX + 18, y: r.midY, size: 18)
          let disc = CGRect(x: tile.maxX - 43, y: tile.midY - 14, width: 28, height: 28)
          NSColor(srgbRed: 0.14, green: 0.29, blue: 0.54, alpha: 1).setFill()
          NSBezierPath(ovalIn: disc).fill()
          let triangle = NSBezierPath()
          triangle.move(to: CGPoint(x: disc.midX - 4, y: disc.midY + 6))
          triangle.line(to: CGPoint(x: disc.midX + 6, y: disc.midY))
          triangle.line(to: CGPoint(x: disc.midX - 4, y: disc.midY - 6))
          triangle.close()
          NSColor.white.setFill()
          triangle.fill()
        }
      }
      guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw LabError("图像失败")
      }
      return data
    }
    self.index = index
    box = rect
    png = try scene(selected)
    paired = group == 2
    if paired {
      guard let pair = Observation.comparison(try scene((selected + 3) % 6), png)
      else { throw LabError("合成对比图失败") }
      input = pair
    } else {
      input = try LiveTools.jpeg(png)
    }
    let next = group == 3 ? (selected + 1) % 6 : selected
    fresh = next == selected ? png : try scene(next)
    func global(_ row: Int) -> CGRect {
      let tile = area(row, column)
      return CGRect(
        x: rect.minX + (tile.maxX - 43) * scale, y: rect.minY + (tile.midY - 14) * scale,
        width: 28 * scale, height: 28 * scale)
    }
    target = global(selected)
    finalTarget = global(next)
    goal = "点击「" + title + " · " + ["一", "二", "三"][column] + "」卡片内的播放图标"
  }

  var frame: PilotFrame {
    PilotFrame(
      items: [], image: png,
      window: WindowRef(
        id: 1, pid: 1, box: box,
        name: "Pilot", bundle: "test.lab"), stamp: .init(),
      decision: PilotDecision(input: input, paired: paired))
  }

  func check(_ reply: String) throws -> (plan: PilotClickPlan, before: Bool, after: Bool)? {
    guard let plan = try PilotClickPlan.modelPoint(reply, frame: frame) else { return nil }
    func hit(_ rect: CGRect) -> Bool {
      hypot(plan.desktop.x - rect.midX, plan.desktop.y - rect.midY) <= rect.width / 2
    }
    return (plan, hit(target), hit(finalTarget))
  }

  func ask(_ model: Service) async throws -> String {
    let note = paired ? "左右为前后对比图，仅使用右半张图片，坐标相对右半单独归一。\n" : ""
    let prompt =
      note + DesktopLoop.prompt(goal, app: "素材库", frame: frame, history: [])
      + "\n本轮为定位测试。仅返回 point，附加 target 写目标控件名称。"
    return try await ModelAPI.plan(
      model.navigationRequest(), prompt: prompt, png: input,
      until: ContinuousClock.now.advanced(by: .seconds(24)))
  }

  // Only the opt-in developer UI and the isolated QA launcher call this.
  // Diagnostics contain synthetic coordinates and timings, never model text.
  static func configuredService() throws -> Service {
    guard PilotClickProbe.available,
      let profile = SecureStore.read(PilotProfile.self, PilotStore.model),
      let wire = Wire(rawValue: profile.wire)
    else { throw LabError("请先配置模型") }
    return try Service(
      address: profile.address, model: profile.model, key: profile.key,
      wire: wire, stream: profile.stream)
  }

  static func series(report: (String) -> Void, record: (String) -> Void = { _ in }) async throws {
    let model = try configuredService()
    var replies = 0
    var hits = 0
    var pairedHits = 0
    var moved = 0
    for i in 0..<20 {
      try Task.checkCancellation()
      report("定位测试 \(i+1) / 20    原图命中 \(hits) 次")
      let trial = try PilotClickTrial(i)
      let started = ContinuousClock.now
      let answer = try await trial.ask(model)
      let ms = PilotDecision.ms(started.duration(to: .now))
      try Task.checkCancellation()
      guard let score = try trial.check(answer), let xy = score.plan.raw else {
        record("trial=\(i+1) ms=\(ms) point=missing")
        continue
      }
      replies += 1
      if score.before {
        hits += 1
        if trial.paired { pairedHits += 1 }
        if !score.after { moved += 1 }
      }
      let p = score.plan.desktop
      let dx = String(format: "%.1f", p.x - trial.target.midX)
      let dy = String(format: "%.1f", p.y - trial.target.midY)
      record(
        "trial=\(i+1) ms=\(ms) x=\(xy[0]) y=\(xy[1]) dx=\(dx) dy=\(dy) original=\(score.before) fresh=\(score.after)"
      )
    }
    report("返回坐标 \(replies)/20 · 原图命中 \(hits)/20（其中对比图 \(pairedHits)/5）· 模拟换行后失准 \(moved) 次")
  }

  static func runIsolated(compare: Bool) -> Never {
    // Enter before creating the Host scene or connecting to a phone.
    _ = NSApplication.shared.setActivationPolicy(.prohibited)
    Task { @MainActor in
      do {
        let record: (String) -> Void = { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) }
        if compare {
          try await compareInputs(record)
        } else {
          try await series(report: { _ in }, record: record)
        }
        exit(0)
      } catch {
        FileHandle.standardOutput.write(Data("Trial unavailable or interrupted\n".utf8))
        exit(1)
      }
    }
    RunLoop.main.run()
    exit(1)
  }

}

// The developer can run the same experiment using their own configured
// provider. No screenshots, user files or previous Pilot context are read.
struct PilotTrialButton: View {
  @State private var job: Task<Void, Never>?
  @State private var result = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Button(job == nil ? "测试模型定位 · 20 次" : "停止定位测试") {
          if let job { job.cancel() } else { run() }
        }
        Text("仅发合成图，使用模型额度").foregroundStyle(.secondary).font(.caption)
      }
      if !result.isEmpty {
        Text(result).font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
      }
    }.onDisappear { job?.cancel() }
  }

  @MainActor private func run() {
    job = Task {
      defer { job = nil }
      do {
        try await PilotClickTrial.series { result = $0 }
      } catch {
        result = Task.isCancelled ? "已停止定位测试" : "测试中止，请检查视觉模型配置和响应。"
      }
    }
  }
}

extension PilotClickTrial {
  // Reuse the host's actual OCR, glyph detection and ID assignment.
  // No correct ID, owner or coordinates are supplied by the fixture.
  func observedFrame() async throws -> PilotFrame {
    let labels = try await LocalVision.planningLabels(
      png, dense: PilotGrounding.needsText([], goal: goal))
    var items = [PilotFrame.Item]()
    var targets = [Int: LocalVision.Label]()
    let context = PilotGrounding.addLabels(labels, to: &items, goal: goal, targets: &targets)
    PilotGrounding.addGlyphs(PlaybackGlyph.detect(png), to: &items, targets: &targets)
    return PilotFrame(
      items: items, image: png, upload: paired ? nil : input, window: frame.window,
      contextLabels: context, protectedText: labels.compactMap(\.bounds))
  }

  func contains(_ xy: [Int]?) -> Bool {
    guard let xy, xy.count == 2, let p = try? WindowRef.point(xy[0], xy[1], in: box) else {
      return false
    }
    return hypot(p.x - target.midX, p.y - target.midY) <= target.width / 2
  }

  // Developer-only, explicitly invoked. Five presentations x four variants.
  // Freeze one candidate table per scene, rotate request order, never dispatch.
  static func compareInputs(_ record: (String) -> Void) async throws {
    let service = try configuredService().navigationRequest()
    let variants = PilotMarkMode.allCases
    for (n, index) in [0, 4, 6, 15, 19].enumerated() {
      let t = try PilotClickTrial(index)
      let frame = try await t.observedFrame()
      let correct = Set(frame.items.filter { $0.playButton && t.contains($0.center) }.map(\.id))
      let prompt = DesktopLoop.prompt(t.goal, app: "素材库", frame: frame, history: [])
      for j in variants.indices {
        try Task.checkCancellation()
        let mode = variants[(n + j) % variants.count]
        let started = ContinuousClock.now
        let variant = await mode.prepare(frame: frame, goal: t.goal, pair: nil, cropped: false)
        let marked = variant.rendered?.marks.contains { correct.contains($0.id) } ?? false
        let answer = try await ModelAPI.plan(
          service, prompt: prompt + variant.suffix, png: variant.bytes,
          until: ContinuousClock.now.advanced(by: .seconds(24)))
        let ms = PilotDecision.ms(started.duration(to: .now))
        var kind = "other"
        var hit = false
        var allowed = false
        if let step = try? DesktopStep.decode(answer) {
          switch step {
          case .click(let id):
            kind = "click"
            if (try? frame.item(id)) != nil {
              hit = correct.contains(id)
              allowed = (try? frame.guardPlayback(step, goal: t.goal)) != nil
            }
          case .point(let x, let y):
            kind = "point"
            hit = t.contains([x, y])
            allowed = (try? frame.guardPlayback(step, goal: t.goal)) != nil
          default: break
          }
        }
        record(
          "trial=\(index+1) mode=\(mode.rawValue.prefix(1)) candidates=\(correct.count) marked=\(marked) kind=\(kind) ms=\(ms) hit=\(hit) allowed=\(allowed)"
        )
      }
    }
  }
}
