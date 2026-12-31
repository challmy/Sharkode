import AppKit
import AudioToolbox
import IOKit.ps

/// Strict, whole-utterance commands. Never infer a system action from a substring of dictated text.
struct SystemOrder: Equatable {
  enum Target: Equatable { case sound, light }
  enum Change: Equatable {
    case read
    case set(Int)
    case adjust(Int)
    case mute(Bool)
  }
  let target: Target
  let change: Change
  init(_ target: Target, _ change: Change) {
    self.target = target
    self.change = change
  }

  static func number(_ input: String) -> Int? {
    if input.allSatisfy({ $0.isNumber }), let n = Int(input), (0...100).contains(n) { return n }
    if ["一百", "百"].contains(input) { return 100 }
    let digits = Array("零一二三四五六七八九")
    let s = input.replacingOccurrences(of: "两", with: "二").replacingOccurrences(of: "〇", with: "零")
    if s.count == 1, let c = s.first, let n = digits.firstIndex(of: c) { return n }
    let parts = s.split(separator: "十", omittingEmptySubsequences: false)
    guard parts.count == 2, parts.allSatisfy({ $0.count <= 1 }),
      let tens = digits.firstIndex(of: parts[0].first ?? "一"), tens > 0,
      let units = digits.firstIndex(of: parts[1].first ?? "零")
    else { return nil }
    return tens * 10 + units
  }

  static func missingLevel(_ raw: String) -> String? {
    let s = Spoken.strip(Spoken.clean(raw), ["把", "电脑", "系统", "的"])
    for word in ["音量", "声音", "屏幕亮度", "亮度"] {
      for verb in ["调", "调整", "调节", "设置", "调一下", "调整一下", "调节一下"]
      where s == verb + word || s == word + verb {
        return word.contains("亮度") ? "亮度" : "音量"
      }
    }
    return nil
  }

  static func correction(_ raw: String, previous: Target?) -> (target: Target, revision: String)? {
    guard raw.count <= 180,
      let marker = raw.range(of: #"不对|说错了|哦不|算了还是"#, options: .regularExpression),
      let abandoned = parse(Command.trim(String(raw[..<marker.lowerBound])), previous: previous)
    else { return nil }
    return (abandoned.target, String(raw[marker.upperBound...]))
  }
  static func sequence(_ raw: String, previous: Target?, answering: Bool = false) -> [Self]? {
    if answering, let target = previous, let n = number(Command.trim(raw)) {
      return [Self(target, .set(n))]
    }
    guard raw.count <= 180 else { return nil }
    if let single = parse(raw, previous: previous) { return [single] }
    // The abandoned command is only a source of units, never an action.
    if let abandoned = correction(raw, previous: previous) {
      let corrected = Spoken.strip(abandoned.revision, ["还是", "改成", "改为", "换成"])
      if let order = parse(corrected) { return [order] }
      if let order = parse("调到" + corrected, previous: abandoned.target), case .set = order.change {
        return [order]
      }
      return nil
    }
    guard !raw.contains("|") else { return nil }
    let parts = raw.replacingOccurrences(
      of: #"然后|接着|同时|[，,。]"#, with: "|", options: .regularExpression
    ).split(separator: "|")
    guard (2...4).contains(parts.count) else { return nil }
    var orders: [Self] = []
    for part in parts {
      guard let item = parse(String(part), previous: orders.last?.target ?? previous) else {
        return nil
      }
      orders.append(item)
    }
    return orders
  }
  static func parse(_ raw: String, previous: Target? = nil) -> Self? {
    guard raw.count < 100 else { return nil }
    let literal = Spoken.strip(raw, ["麻烦你", "请问", "请", "帮我", "给我", "我想让你", "你", "看看"])
    if [
      "电脑静音吗", "现在静音吗", "静音吗", "静音了吗", "现在静音了吗", "电脑静音了吗", "是不是静音了", "现在是不是静音了", "静音了没", "静音了没有",
      "现在是静音吗",
    ]
    .contains(literal) {
      return Self(.sound, .read)
    }
    let request = raw.range(of: #"^(?:请问|麻烦)?(?:你能|可以|能否|能不能|你可以|可不可以)(?:不能)?(?:帮我|给我|替我|为我)"#, options: .regularExpression) != nil
    guard !literal.contains("是不是"), (!literal.hasSuffix("了吗") || request), !literal.hasSuffix("了没") else {
      return nil
    }
    var s =
      Spoken.clean(raw).lowercased().applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
    s = s.replacingOccurrences(of: #"[\s]"#, with: "", options: .regularExpression)
    s = Spoken.strip(
      s,
      [
        "然后", "接着", "再", "把", "将", "现在", "帮我", "给我", "我的", "这台", "电脑上", "电脑", "系统", "mac", "的",
        "输出",
      ])
    s = s.replacingOccurrences(of: #"[,，](?:现在|目前)(?:是|处于)?静音(?:状态)?$"#,with:"",options:.regularExpression)
    s = s.replacingOccurrences(of: #"^(调大|调高|开大|调小|调低|降低|提高|增加|减少)(?:电脑|系统)(?:的)?(?=音量|声音|亮度|屏幕亮度)"#, with:"$1", options:.regularExpression)
    if ["声音太小", "声音太小了", "听不清声音", "音量太小"].contains(s) { return Self(.sound, .adjust(10)) }
    if ["声音太大", "音量太大"].contains(s) { return Self(.sound, .adjust(-10)) }
    if ["屏幕太暗", "屏幕有点暗"].contains(s) { return Self(.light, .adjust(10)) }
    if ["屏幕太亮", "屏幕有点亮"].contains(s) { return Self(.light, .adjust(-10)) }
    if ["静音", "静音模式", "开启静音模式", "打开静音", "开启静音", "关掉声音", "关闭声音", "声音关掉", "关声音"].contains(s) {
      return Self(.sound, .mute(true))
    }
    if ["解除静音", "取消静音", "关闭静音", "关掉静音", "恢复声音", "打开声音", "取消静音模式", "恢复音量", "静音关掉", "静音关闭"].contains(
      s)
    {
      return Self(.sound, .mute(false))
    }
    let subjects: [(String, Target)] = [
      ("显示器亮度", .light), ("屏幕亮度", .light), ("亮度", .light), ("屏幕", .light), ("扬声器音量", .sound),
      ("音量", .sound), ("声音", .sound),
    ]
    if s.contains("屏幕") && !s.contains("亮度") && !s.contains("亮") && !s.contains("暗") { return nil }
    var target: Target?
    for (word, kind) in subjects {
      if let range = s.range(of: word) {
        s.removeSubrange(range)
        target = kind
        break
      }
    }
    if s.hasPrefix("调一下") { s.removeFirst(3) }

    let explicit = target != nil
    if !explicit && ["亮一点", "暗一点", "调亮一点", "调暗一点", "亮点", "暗点"].contains(s) { target = .light }
    guard let t = target ?? previous else { return nil }

    s = Spoken.strip(s, ["目前", "现在", "再", "帮我", "给我", "稍微", "往", "调节一下", "调整一下"])
    if explicit
      && ["多少", "有多少", "是多少", "是多大", "有多大", "多大", "看下", "看看", "查看", "查询", "查一下"].contains(s)
    {
      return Self(t, .read)
    }
    if t == .sound && explicit && ["静音", "调成静音", "关掉", "关闭"].contains(s) {
      return Self(t, .mute(true))
    }
    if t == .sound && explicit && ["打开", "开启", "取消静音", "解除静音"].contains(s) {
      return Self(t, .mute(false))
    }
    let up =
      ["调大", "调高", "开大", "提高", "增加", "加大", "升高", "上调", "大", "高", "加"]
      + (explicit && t == .sound ? ["放大"] : [])
      + (t == .light ? ["调亮", "亮"] : [])
    let down =
      ["调小", "调低", "降低", "减少", "减小", "下调", "小", "低", "减"] + (t == .light ? ["调暗", "暗"] : [])
    for (sign, verbs) in [(1, up), (-1, down)] {
      if let v = verbs.first(where: s.hasPrefix) {
        let rest = String(s.dropFirst(v.count))
        if (rest.isEmpty && v.count > 1 && explicit)
          || ["一点点", "一点儿", "点", "一点", "些", "一些", "一格", "一档"].contains(rest)
        {
          return Self(t, .adjust(sign * (rest == "一点点" ? 5 : 10)))
        }
        if !rest.hasPrefix("到") {
          if let n = percent(rest), n > 0 { return Self(t, .adjust(sign * n)) }
          return nil
        }
        s = rest
        break
      }
    }
    guard
      explicit || s.hasPrefix("调到")
        || (previous != nil && (s.hasSuffix("%") || s.hasPrefix("百分之") || s == "一半"))
    else { return nil }
    s = Spoken.strip(
      s,
      [
        "改成", "改为", "调整至", "调至", "设定为", "调整到", "调节到", "调整为", "设置为", "设置成", "设置到", "调成", "调为", "调到",
        "设成", "设为", "设到", "开到", "降到", "升到", "到", "调", "开",
      ])
    if ["一半", "半", "二分之一"].contains(s) { return Self(t, .set(50)) }
    if ["最大", "最高", "拉满", "满"].contains(s) || (t == .light && s == "最亮") {
      return Self(t, .set(100))
    }
    if ["最低", "最小"].contains(s) || (t == .light && s == "最暗") {
      return Self(t, .set(t == .light ? 5 : 0))
    }
    guard let n = percent(s) else { return nil }
    return Self(t, .set(n))
  }
  private static func percent(_ value: String) -> Int? {
    var s = value
    if s.hasPrefix("百分之") { s.removeFirst(3) }
    if s.hasSuffix("个百分点") { s.removeLast(4) }
    if s.hasSuffix("%") { s.removeLast() }
    if s.hasSuffix("成"), let n = number(String(s.dropLast())), n <= 10 { return n * 10 }
    return number(s)
  }

  struct Device {
    var read: () throws -> Int
    var write: (Int) throws -> Void
    var muted: (() throws -> Bool)?
    var mute: ((Bool) throws -> Void)?
  }
  func execute(_ device: Device) async throws -> String {
    try Task.checkCancellation()
    let label = target == .sound ? "音量" : "亮度"
    if case .mute(let flag) = change {
      guard let read = device.muted, let write = device.mute else { throw LabError("当前输出设备不支持静音") }
      if try read() != flag { try write(flag) }
      try await verify { try read() == flag }
      return flag ? "已静音" : "已解除静音"
    }
    let old = try device.read()
    let desired: Int
    switch change {
    case .set(let n): desired = n
    case .adjust(let n): desired = old + n
    default: return label + " \(old)%" + ((try? device.muted?()) == true ? "（静音）" : "")
    }
    let level = min(100, max(target == .light ? 5 : 0, desired))
    if old != level { try device.write(level) }
    try await verify { abs(try device.read() - level) <= 2 }
    return label + " \(try device.read())%" + ((try? device.muted?()) == true ? "（静音）" : "")
  }
  private func verify(_ check: () throws -> Bool) async throws {
    for i in 0...6 {
      try Task.checkCancellation()
      if i > 0 { try await Task.sleep(for: .milliseconds(65)) }
      if try check() { return }
    }
    throw LabError("设备未确认调整结果，请检查系统设置")
  }
}

enum PilotHardware {
  private static let displayLibrary = dlopen(
    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
  static func sound() throws -> SystemOrder.Device {
    let system = AudioObjectID(kAudioObjectSystemObject)
    let error = LabError("当前音频输出不支持系统音量控制，请检查声音设置")
    func read<T>(_ id: AudioObjectID, _ key: AudioObjectPropertySelector, _ zero: T) throws -> T {
      var address = AudioObjectPropertyAddress(
        mSelector: key,
        mScope: id == system ? kAudioObjectPropertyScopeGlobal : kAudioDevicePropertyScopeOutput,
        mElement: 0)
      var size = UInt32(MemoryLayout<T>.size)
      var value = zero
      let result = withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!)
      }
      guard result == noErr, size == MemoryLayout<T>.size else { throw error }
      return value
    }
    func output() throws -> AudioObjectID {
      try read(system, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0))
    }
    let id = try output()
    func write<T>(_ key: AudioObjectPropertySelector, _ value: T) throws {
      var address = AudioObjectPropertyAddress(
        mSelector: key, mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
      var allowed: DarwinBoolean = false
      guard try output() == id, AudioObjectIsPropertySettable(id, &address, &allowed) == noErr,
        allowed.boolValue,
        withUnsafeBytes(
          of: value,
          { AudioObjectSetPropertyData(id, &address, 0, nil, UInt32($0.count), $0.baseAddress!) })
          == noErr
      else { throw error }
    }
    let volume = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    return .init(
      read: {
        let v = try read(id, volume, Float(0))
        guard (0...1).contains(v) else { throw error }
        return Int((v * 100).rounded())
      }, write: { try write(volume, Float($0) / 100) },
      muted: { try read(id, kAudioDevicePropertyMute, UInt32(0)) != 0 },
      mute: { try write(kAudioDevicePropertyMute, UInt32($0 ? 1 : 0)) })
  }

  static func light(_ display: CGDirectDisplayID?) throws -> SystemOrder.Device {
    let error = LabError("当前屏幕不支持系统亮度调节，请在显示器上调整")
    guard let display, CGDisplayIsOnline(display) != 0,
      let library = displayLibrary
    else { throw error }

    guard let g = dlsym(library, "DisplayServicesGetBrightness"),
      let s = dlsym(library, "DisplayServicesSetBrightness")
    else { throw error }
    let get = unsafeBitCast(
      g, to: (@convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32).self)
    let set = unsafeBitCast(s, to: (@convention(c) (UInt32, Float) -> Int32).self)
    return .init(
      read: {
        var v: Float = 0
        guard get(display, &v) == 0, (0...1).contains(v) else { throw error }
        return Int((v * 100).rounded())
      }, write: { guard set(display, Float($0) / 100) == 0 else { throw error } })
  }
}

enum QuickLookup: Equatable {
  case folder(FileManager.SearchPathDirectory)
  case clock, date, battery
  static func parse(_ raw: String) -> Self? {
    let s = Spoken.clean(raw)
    switch s {
    case "几点", "几点钟", "时间", "看一下时间", "报时", "告诉我现在几点": return .clock
    case "今天几号", "今天星期几", "今天多少号", "今天几月几号", "今天是什么日期", "今天周几": return .date
    case "电量还有多少", "还剩多少电", "电脑还剩多少电", "电脑还有多少电", "查看电量", "剩余电量", "电池电量", "还有多少电", "电量是多少":
      return .battery
    default: break
    }
    guard let verb = ["打开", "进入", "去", "前往"].first(where: s.hasPrefix) else { return nil }
    switch Spoken.strip(String(s.dropFirst(verb.count)), ["我的", "一下", "电脑上的", "访达里的"]) {
    case "下载文件夹", "下载目录", "下载", "下载项": return .folder(.downloadsDirectory)
    case "桌面文件夹", "桌面目录": return .folder(.desktopDirectory)
    case "文稿", "文稿文件夹", "文档文件夹": return .folder(.documentDirectory)
    case "应用程序文件夹", "应用程序目录": return .folder(.applicationDirectory)
    case "图片文件夹", "图片目录": return .folder(.picturesDirectory)
    default: return nil
    }
  }
  @MainActor func perform() throws -> String {
    try Task.checkCancellation()
    switch self {
    case .clock, .date:
      let f = DateFormatter()
      f.locale = Locale(identifier: "zh_CN")
      f.dateFormat = self == .clock ? "HH:mm" : "M月d日 EEEE"
      return f.string(from: Date())
    case .battery:
      guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
      else { throw LabError("无法读取电池信息") }
      for source in sources {
        guard
          let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
            as? [String: Any],
          d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
          let now = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int,
          max > 0
        else { continue }
        return "电脑电量 \(now*100/max)%"
      }
      throw LabError("没有检测到内置电池")
    case .folder(let folder):
      guard
        let url = FileManager.default.urls(
          for: folder, in: folder == .applicationDirectory ? .localDomainMask : .userDomainMask
        ).first,
        NSWorkspace.shared.open(url)
      else { throw LabError("无法打开这个文件夹") }
      return "已打开 " + url.lastPathComponent
    }
  }
}
