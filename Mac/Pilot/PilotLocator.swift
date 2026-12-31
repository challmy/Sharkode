import Foundation

// System orders short-circuit before a surface is read. The remaining layers
// share one observation, one ID namespace and the existing planning request.
enum PilotLocator {
  typealias Item = PilotFrame.Item
  struct Area: Equatable {
    let kind: String
    let box: CGRect
  }
  enum Scan: Equatable { case native, window, zoom(CGRect) }
  static let canvas = CGRect(x: 0, y: 0, width: 1000, height: 1000)
  static func key(_ s: String) -> String {
    s.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
      .filter { !$0.isWhitespace }
  }
  static func matches(_ label: String, _ task: String) -> Bool {
    let k = key(label)
    return k.count >= 2 && task.contains(k)
  }
  static func exact(_ items: [Item], goal: String) -> Bool {
    let task = key(goal)
    let hits = items.filter { $0.center != nil && matches($0.label, task) }
    guard hits.count == 1, let hit = hits.first,
      ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXTab"].contains(hit.role)
    else { return false }
    let residual = task.replacingOccurrences(of: key(hit.label), with: "")
    return ["", "点击", "选择", "打开", "点", "按", "click", "open", "select"].contains(residual)
  }
  static func scan(_ items: [Item], areas: [Int: Area], goal: String, sparse: Bool) -> Scan {
    if exact(items, goal: goal) { return .native }
    if items.contains(where: { $0.role.hasSuffix(" focused") }),
      ["输入", "键入", "粘贴"].contains(where: goal.hasPrefix)
    {
      return .native
    }
    let task = key(goal)
    let anchors = items.filter { $0.isObjectLabel && $0.center != nil }
    let hits = anchors.filter { matches($0.label, task) }
    let missing = PilotGrounding.needsText(items, goal: goal)
    let emptyAreas = areas.values.filter { area in
      area.kind != "AXToolbar" && area.box.width >= 160 && area.box.height >= 100
        && !anchors.contains { area.box.contains(CGPoint(x: $0.cx, y: $0.cy)) }
    }
    let toolbarOnly =
      !items.isEmpty
      && items.allSatisfy {
        $0.cy < 180 || $0.region.flatMap { areas[$0]?.kind } == "AXToolbar"
      }
    let tiny = hits.filter { ($0.bounds?.height ?? 1000) <= 20 }
    if tiny.count == 1, let hit = tiny.first, let rect = hit.bounds,
      hit.columns.isEmpty,
      missing || items.contains(where: { $0.row == hit.row && $0.isGroundable && $0.row != nil })
    {
      let area = hit.region.flatMap { areas[$0]?.box } ?? canvas
      return .zoom(rect.insetBy(dx: -400, dy: -62).intersection(area).intersection(canvas))
    }
    if hits.isEmpty, !task.isEmpty, emptyAreas.count == 1, let area = emptyAreas.first,
      area.box.width * area.box.height < 720000
    {
      return .zoom(area.box)
    }
    if toolbarOnly || missing || sparse || (hits.isEmpty && !emptyAreas.isEmpty) { return .window }
    return .native
  }

  // Use explicit header associations first. Only infer geometry within
  // one container. A visible table number is never a document-wide index.
  struct Structure {
    let hint: String
    let candidates: [Int]
    let cells: Set<Int>
    init(_ frame: PilotFrame, goal: String) {
      let task = PilotLocator.key(goal)
      let visible = frame.items.filter { $0.center?.count == 2 }
      let groups = Dictionary(grouping: visible, by: { $0.region ?? -1 })
      let tables = groups.filter { $0.value.contains { $0.role == "AXCell" } }
        .sorted { a, b in
          let x = frame.areas[a.key]?.box.origin ?? CGPoint(x: a.value[0].cx, y: a.value[0].cy)
          let y = frame.areas[b.key]?.box.origin ?? CGPoint(x: b.value[0].cx, y: b.value[0].cy)
          return (x.y, x.x, a.key) < (y.y, y.x, b.key)
        }
      var lines = [String]()
      var hits = [Int]()
      var ids = Set<Int>()
      for (offset, table) in tables.enumerated() {
        let all = table.value
        let data = all.filter { $0.role == "AXCell" }
        let headers = all.filter { $0.heading && $0.bounds != nil }.sorted { $0.cy < $1.cy }
        let rows = Dictionary(
          grouping: all.compactMap { $0.row == nil ? nil : $0 }, by: { $0.row! })
        let number = offset + 1
        let ordinal = ["一", "二", "三", "四", "五", "六", "七", "八", "九", "十"]
        let specified = ordinal.indices.filter {
          task.contains("第" + ordinal[$0] + "张表") || task.contains("第\($0+1)张表")
        }
        for cell in data {
          ids.insert(cell.id)
          let peers =
            cell.row.flatMap { rows[$0] } ?? data.filter { PilotGrounding.aligned(cell, $0) }
          let names = peers.filter { $0.id != cell.id && $0.isObjectLabel && !$0.label.isEmpty }
          let row = names.prefix(8).map { "#\($0.id)" }.joined(separator: ",")
          let inferred = headers.filter { h in
            guard let box = h.bounds else { return false }
            return box.maxY <= CGFloat(cell.cy) && box.minX <= CGFloat(cell.cx)
              && box.maxX > CGFloat(cell.cx)
          }
          let cols =
            cell.columns.isEmpty
            ? inferred.map { "#\($0.id)?" } : cell.columns.map { String(reflecting: $0) }
          let rowNames = cell.rowNames.map { String(reflecting: $0) }.joined(separator: "/")
          let col = cols.isEmpty ? "?" : cols.joined(separator: "/")
          let rowMatch =
            cell.rowNames.contains { matches($0, task) }
            || (cell.row != nil && names.contains { matches($0.label, task) })
          let colMatch = !cell.columns.isEmpty && cell.columns.allSatisfy { matches($0, task) }
          let scoped = specified.isEmpty || specified == [offset]
          let hit = scoped && rowMatch && colMatch
          if hit { hits.append(cell.id) }
          let line = "可见表\(number) #\(cell.id) 同行[\(row)] 行题\(rowNames) 列\(col)"
          if hit { lines.insert(line, at: 0) } else { lines.append(line) }
        }
      }
      for region in groups.keys.sorted() {
        guard let group = groups[region] else { continue }
        let kind = frame.areas[region]?.kind ?? "未知区"
        let visual = group.filter { $0.role == "visual" && $0.bounds != nil }
        if visual.count >= 4 {
          for item in visual where matches(item.label, task) {
            let row = visual.filter { $0.id != item.id && PilotGrounding.aligned($0, item) }
            let column = visual.filter {
              $0.id != item.id
                && (abs($0.cx - item.cx) < 12
                  || abs(($0.bounds?.minX ?? 0) - (item.bounds?.minX ?? 0)) < 9)
            }
            if !row.isEmpty || !column.isEmpty {
              let r = row.sorted { $0.cx < $1.cx }.prefix(8).map { "#\($0.id)" }
              let c = column.sorted { $0.cy < $1.cy }.prefix(8).map { "#\($0.id)" }
              lines.insert(
                "视觉线索 #\(item.id) 同行?\(r.joined(separator:",")) 同列?\(c.joined(separator:","))",
                at: 0)
            }
          }
        }
        let ordered = group.filter { $0.isObjectLabel && $0.role != "AXCell" }
          .sorted { ($0.cy, $0.cx) < ($1.cy, $1.cx) }
        var title: Item?
        for item in ordered {
          if item.heading { title = item }
          guard matches(item.label, task) || item.selected == true || item.heading else { continue }
          let section = title.map { " 标题#\($0.id)" } ?? ""
          let state = item.selected == true ? " 已选" : ""
          lines.append("\(kind)区\(region)\(section) #\(item.id)\(state)")
        }
      }
      candidates = hits
      cells = ids
      if hits.count == 1, let id = hits.first {
        lines.insert("当前可见原生行列交点 #\(id)，核对范围后优先使用 click。单击不代表已进入编辑。", at: 0)
      }
      hint =
        lines.isEmpty
        ? ""
        : "\n结构线索仅是当前可见数据，问号为推测或未知。先核对表范围及多级行列标题，缺失时不要猜列。目录、工具栏和正文分别处理。可见顺序不代表全文序号，定位第几处时依据应用的查找计数和导航。\n"
          + String(lines.joined(separator: "\n").prefix(2600))
    }
  }
}
