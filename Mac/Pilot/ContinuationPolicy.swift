import Foundation

// Actions with side effects are planned individually against a fresh view.
// They cannot be part of a speculative navigation batch.
enum ContinuationPolicy {
  static func isPermissionPrompt(_ text: String) -> Bool {
    let s = Command.trim(text).filter { !$0.isWhitespace }.lowercased()
    return [
      "确认执行", "确认继续", "请确认是否", "是否允许", "可以继续吗", "是否执行", "是否继续", "允许我", "需要我继续", "可以执行吗", "要我执行吗",
      "shalliproceed", "shouldiproceed", "confirmexecution",
    ].contains(where: s.contains)
  }
  static func destructive(_ text: String) -> Bool {
    text.lowercased().range(of: #"删除|删掉|移除|扔掉|移到废纸篓|移入废纸篓|移到回收站|清空|抹掉|\b(delete|remove|erase|trash|discard)\b"#,
      options: .regularExpression) != nil
  }

  static func singleRemoval(_ speech: String) -> Bool {
    let intent = Spoken.unquoted(speech).lowercased()
    return destructive(intent) && !Spoken.negated(intent)
      && !["是否", "怎么", "如何", "如果", "不要", "先别", "并非", "不删", "取消", "别删", "暂时", "都删",
        "全删", "全部", "所有", "清空", "永久", "彻底", "账号", "账户", "输入", "键入", "搜索", "写下",
        "delete all", "permanent", "don't", "do not", "type ", "search ", "account"]
        .contains(where: intent.contains)
  }

  // The caption is untrusted. Confirmation never grants an operation the
  // speaker did not request. A change in object or quantity needs a new turn.
  static func allowsDialog(_ label: String, details: String, goal: String) -> Bool {
    let text = (details + " " + label).lowercased()
    let name = label.lowercased()
    let intent = Spoken.unquoted(goal).lowercased()
    guard !name.isEmpty, !Spoken.negated(intent),
      !["授权", "允许", "密码", "解锁", "交易", "支付", "付款", "转账", "购买", "安装", "订阅",
        "永久", "无法撤销", "不可撤销", "清空", "所有", "全部", "覆盖", "替换", "账号", "账户",
        "permission", "allow", "password", "account", "purchase", "install", "transfer", "pay ",
        "permanent", "cannot be undone", "delete all", "overwrite", "replace", "grant access"]
        .contains(where: text.contains)
    else { return false }
    if ["取消", "cancel"].contains(name) { return intent.contains(name) }
    if destructive(text) {
      guard singleRemoval(goal), destructive(name),
        text.range(of: #"(?:[2-9]|[1-9]\d+|[两二三四五六七八九十多])\s*(?:条|份|个|张|项|封|items?|files?)"#,
          options: .regularExpression) == nil
      else { return false }
      let quoted = goal.matches(of: #/[「“《"]([^」”》"]+)[」”》"]/#).map { String($0.output.1) }
      if !quoted.isEmpty { return quoted.count == 1 && details.contains(quoted[0]) }
      return ["这个", "这条", "这份", "这一", "当前", "刚刚", "刚才", "选中", "它", "this ", "selected", "delete it"]
        .contains(where: intent.contains)
    }
    guard !["发送", "发布", "分享", "提交", "上传", "send", "submit", "share", "publish", "upload"]
      .contains(where: text.contains) else { return false }
    if ["确定", "好", "ok", "确认", "continue", "继续"].contains(name) {
      return intent.contains("确认") || intent.contains("确定") || intent.contains("继续")
    }
    return intent.contains(name)
  }

  static func requiresSingleStep(_ label: String) -> Bool {
    let text = label.folding(
      options: [.diacriticInsensitive, .widthInsensitive, .caseInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    ).lowercased()
    let compact = text.filter { $0.isLetter || $0.isNumber }
    guard !compact.isEmpty else { return true }
    if [
      "发送", "提交", "删除", "清空", "移除", "废纸篓", "覆盖", "发布", "分享", "付款", "支付", "购买", "转账", "汇款", "下单",
      "同意", "允许", "授权", "确认", "确定", "退出", "安装", "永久", "重置", "邀请", "公开", "上传", "导出", "保存", "执行",
      "运行", "部署", "合并", "批准", "订阅", "解锁", "停用", "抹掉", "撤销", "关闭账号",
    ].contains(where: compact.contains) {
      return true
    }
    let words = Set(text.split(whereSeparator: { !$0.isLetter }).map(String.init))
    return !words.isDisjoint(with: [
      "send", "submit", "delete", "remove", "trash", "erase", "clear", "overwrite", "replace",
      "publish", "share", "pay", "purchase", "buy", "transfer", "order", "allow", "agree",
      "authorize", "grant", "confirm", "ok", "quit", "install", "reset", "invite", "upload",
      "export", "save", "run", "execute", "deploy", "merge", "approve", "subscribe", "unlock",
      "disable", "revoke", "checkout", "post", "apply", "discard",
    ])
  }

}

struct PilotProfile: Codable, Equatable {
  let address: String
  let model: String
  let key: String
  let wire: String
  let stream: Bool
  init(address: String, model: String, key: String, wire: Wire, stream: Bool) throws {
    let api = try Service(address: address, model: model, key: key, wire: wire, stream: stream)
    self.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
    self.model = api.model
    self.key = api.key
    self.wire = api.wire.rawValue
    self.stream = stream
  }
  @MainActor func apply(to lab: Workspace) throws {
    guard let protocolType = Wire(rawValue: wire) else { throw LabError("请重新选择接口协议。") }
    _ = try Service(address: address, model: model, key: key, wire: protocolType, stream: stream)
    lab.address = address
    lab.model = model
    lab.wire = protocolType
    lab.stream = stream
    lab.key = key
    lab.cloud = true
  }
}
