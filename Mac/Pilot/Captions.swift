import SwiftUI

enum Ink: String, CaseIterable {
  case white = "白"
  case yellow = "黄"
  case cyan = "青"
  case blue = "蓝"
  case green = "绿"
  case pink = "粉"
  case red = "红"
  case orange = "橙"
  case purple = "紫"
  case black = "黑"
  var color: Color {
    switch self {
    case .white: return .white
    case .yellow: return Color(red: 1, green: 0.85, blue: 0.24)
    case .cyan: return .cyan
    case .blue: return Color(red: 0.38, green: 0.72, blue: 1)
    case .green: return .mint
    case .pink: return Color(red: 1, green: 0.61, blue: 0.81)
    case .red: return Color(red: 1, green: 0.40, blue: 0.38)
    case .orange: return .orange
    case .purple: return Color(red: 0.78, green: 0.62, blue: 1)
    case .black: return .black
    }
  }
}
struct CaptionChange: Equatable {
  var visible = true
  var ink: Ink?
  var size: Int?
  var delta = 0
  var top: Bool?
  var choices = false
  // Direct overlay requests are separate from video subtitles or written content.
  static func conversation(_ raw:String,enabled:Bool)->Self? {
    let s=Launch.key(Spoken.clean(raw))
    guard !["视频","电影","影片","播放器","翻译","网页","文件","搜索","输入","写入","点击","发送","创建","新建","打开应用","不要关闭","别关","不要打开"].contains(where:s.contains),
          !Spoken.negated(s) else{return nil}
    let explicit=s.contains("字幕") || s.contains("字慕") || s.contains("字母组件")
    let style=["字号","字体","颜色","字儿","字太","字大","字小","调成","换成","改成","调到","再大","再小","大一点","小一点","调大","调小","放大","缩小"]
    let contextual=enabled && (style.contains(where:s.contains) || Ink.allCases.contains{s==$0.rawValue+"色"})
    guard explicit || contextual else{return nil}
    for part in s.components(separatedBy:"然后").flatMap({$0.components(separatedBy:"并且")}).dropFirst() {
      if !style.contains(where:part.contains) || ["画","搜索","打开","播放","发给","运行"].contains(where:part.contains){return nil}
    }
    return parse(explicit ? raw:"字幕"+raw,enabled:enabled)
  }
  static func parse(_ raw: String, enabled: Bool) -> Self? {
    let text = Spoken.clean(raw)
    guard !["输入", "记录", "记下", "打字", "写", "键入", "点击", "帮我写"].contains(where: text.hasPrefix) else {
      return nil
    }
    let s = Launch.key(text)
    let explicit = s.contains("字幕") || s.contains("字慕") || s.contains("字母组件")
    let context =
      enabled
      && (s.contains("字号") || s.contains("字体")
        || [
          "再大", "再小", "放大", "缩小", "大一点", "小一点", "换成", "调成", "改成", "颜色", "调大", "调小", "把字", "字大",
          "字小",
        ].contains(where: s.hasPrefix))
    guard explicit || context else { return nil }
    if ["关闭", "关掉", "关了", "收起", "隐藏", "不显示", "不要字幕", "取消字幕", "去掉", "关上"].contains(where: s.contains)
    {
      return Self(visible: false)
    }
    guard !Spoken.negated(s) else { return nil }
    var change = Self()
    change.choices = s.contains("什么颜色") || s.contains("哪些颜色")
    for color in Ink.allCases
    where s.contains(color.rawValue + "色") || s.hasSuffix(color.rawValue)
      || s.contains(color.rawValue + "一点")
    {
      change.ink = color
      break
    }
    if let digits = s.range(of: "[0-9]{1,3}", options: .regularExpression), let n = Int(s[digits]) {
      change.size = n
    } else if s.contains("字号") || s.contains("号") || s.contains("磅") {
      let numbers = Array("零一二三四五六七八九")
      for n in (14...64).reversed() {
        let label =
          (n >= 20 ? String(numbers[n / 10]) : "") + "十"
          + (n % 10 == 0 ? "" : String(numbers[n % 10]))
        if s.contains(label) {
          change.size = n
          break
        }
      }
    }
    if s.contains("最大") {
      change.size = 60
    } else if s.contains("最小") {
      change.size = 14
    } else if ["太小","调大", "放大", "加大", "变大", "大点", "大些", "大一", "再大"].contains(where: s.contains) {
      change.delta = 4
    } else if ["太大","调小", "缩小", "减小", "变小", "小点", "小些", "小一", "再小"].contains(where: s.contains) {
      change.delta = -4
    }
    if s.contains("上面") || s.contains("顶部") { change.top = true }
    if s.contains("下面") || s.contains("底部") { change.top = false }
    if s.contains("默认") || s.contains("重置") {
      change.ink = .white
      change.size = 25
      change.top = false
    }
    return change
  }
}
private struct CaptionBubble: View {
  let heard: String
  let reply: String
  let ink: Ink
  let size: Int
  let width: CGFloat
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !heard.isEmpty && !reply.isEmpty {
        Text(verbatim: heard).font(.system(size: max(15, CGFloat(size) * 0.64), weight: .medium))
          .opacity(0.75).lineLimit(1).truncationMode(.head)
      }
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        Image(systemName: reply.isEmpty ? "waveform" : "sparkles").font(
          .system(size: CGFloat(size) * 0.77, weight: .semibold))
        Text(verbatim: reply.isEmpty ? (heard.isEmpty ? "我在听" : heard) : reply)
          .font(.system(size: CGFloat(size), weight: .semibold, design: .rounded))
          .lineLimit(3).truncationMode(.head).lineSpacing(3)
      }
    }.foregroundStyle(ink.color).padding(.horizontal, 24).padding(.vertical, 15)
      .frame(maxWidth: width)
      .background(
        (ink == .black ? Color.white : Color.black).opacity(0.88),
        in: RoundedRectangle(cornerRadius: 22, style: .continuous)
      )
      .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.16)))
      .fixedSize(horizontal: false, vertical: true)
  }
}
@MainActor final class Captions {
  private(set) var enabled = false
  private(set) var ink: Ink
  private(set) var size: Int
  private(set) var top: Bool
  let sketch = ScreenSketch()
  var display: String? {
    didSet {
      panel.sharingType = display == nil ? .none : .readOnly
      if enabled { render() }
      if let screen { sketch.place(on: screen, shared: display != nil) }
    }
  }
  var screen: NSScreen? {
    guard let display else { return NSScreen.main ?? NSScreen.screens.first }
    #if SHARKODE_LID
    let primary = LidDesktop.mainScreen()
    #else
    let primary = CGMainDisplayID()
    #endif
    let id = display.hasPrefix("$display-") ? UInt32(display.dropFirst(9)) : primary
    return NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
  }
  private var heard = ""
  private var reply = ""
  private let store: UserDefaults?
  private(set) lazy var panel: NSPanel = {
    let panel = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.title = "Pilot 实时字幕"
    panel.isReleasedWhenClosed = false
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hidesOnDeactivate = false
    panel.ignoresMouseEvents = true
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    panel.sharingType = .none
    return panel
  }()
  init(store: UserDefaults? = .standard) {
    self.store = store
    ink = Ink(rawValue: store?.string(forKey: "caption.ink") ?? "") ?? .white
    size = min(60, max(14, store?.object(forKey: "caption.size") as? Int ?? 25))
    top = store?.bool(forKey: "caption.top") ?? false
  }
  func transcript(_ s: String) {
    guard enabled else { return }
    heard = s
    reply = ""
    render()
  }
  func answer(_ s: String) {
    guard enabled else { return }
    reply = s
    render()
  }
  func hide() {
    enabled = false
    heard = ""
    reply = ""
    panel.orderOut(nil)
    panel.contentView = nil
  }
  func apply(_ change: CaptionChange, request: String) -> String {
    if !change.visible {
      hide()
      return "字幕已关闭"
    }
    let was = enabled
    enabled = true
    if let c = change.ink { ink = c }
    size = min(60, max(14, change.size ?? size + change.delta))
    if let t = change.top { top = t }
    store?.set(ink.rawValue, forKey: "caption.ink")
    store?.set(size, forKey: "caption.size")
    store?.set(top, forKey: "caption.top")
    heard = request
    if change.choices {
      reply = "可以选白、黄、青、蓝、绿、粉、红、橙、紫或黑色。"
    } else if !was && change.ink == nil && change.size == nil && change.delta == 0 {
      reply = "可以，接下来我们说的话会显示在这里。"
    } else {
      reply = "字幕已调整为\(ink.rawValue)色，\(size) 号字。"
    }
    render()
    return reply
  }
  private func render() {
    guard let screen else { panel.orderOut(nil); return }
    let area = screen.visibleFrame
    let width = min(area.width - 40, max(600, area.width * 0.65))
    let view = NSHostingView(
      rootView: CaptionBubble(heard: heard, reply: reply, ink: ink, size: size, width: width))
    let h = ceil(view.fittingSize.height)
    panel.contentView = view
    panel.setFrame(
      NSRect(
        x: area.midX - width / 2, y: top ? area.maxY - h - 26 : area.minY + 30, width: width,
        height: h), display: true)
    panel.orderFrontRegardless()
  }
}
