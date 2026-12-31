"""Exercise the actual Foundation renderer model without a phone or model API."""
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess
source=Path('Phone/AgentConversation.swift').read_text()
parser=source[source.index('private struct ReplyBlock:'):source.index('private struct AgentRichReply:')]
test=r'''
precondition(ReplyBlock.hasMarkup("窗口\n## 结论"))
precondition(ReplyBlock.hasMarkup("名称|值\n---|---"))
precondition(!ReplyBlock.hasMarkup("设置\n返回"))
for (raw,expected) in [
  ("## **已完成**\n\n查看 [详情](https://example.com)", "已完成 查看 详情"),
  ("> - **重点**：请看 \u{60}main.swift\u{60}", "重点：请看 main.swift"),
  ("**还没结束", "还没结束"),
  ("查看 [说明](https://example.com/part", "查看 说明"),
  ("task_id = 2 * 3", "task_id = 2 * 3"),
  ("|名称|状态|\n|---|---|\n|测试|通过|", "名称 · 状态 测试 · 通过"),
  ("\u{60}\u{60}\u{60}swift\nlet n = 2", "let n = 2"),
  ("", "")
] {
  let result=ReplyBlock.summary(raw)
  precondition(result==expected,"summary: \(result) expected \(expected)")
}
private let blocks = ReplyBlock.parse("""
## 标题

一段 **粗体** 和 [链接](https://example.com)

1. 先开始
2. 后结束

> 引用

|名称|状态|
|---|---|
|测试|完成|

```swift
let text = "**literal**"
```
""")
precondition(blocks.first?.heading == 2)
precondition(blocks[1].body.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
precondition(blocks[1].body.runs.contains { $0.link?.scheme == "https" })
precondition(blocks[2].marker == "1." && blocks[3].marker == "2.")
precondition(blocks[4].quote)
precondition(blocks[5].cells.count == 2 && String(blocks[5].cells[1][1].characters) == "完成")
precondition(blocks[6].code && String(blocks[6].body.characters).contains("**literal**"))
precondition(ReplyBlock.parse("[file](file:///tmp/never)").first!.body.link == nil)
for long in [String(repeating:"## section\n\n",count:150),String(repeating:"很长的文本",count:8000),String(repeating:"**a** b ", count:800)] {
  let safe=ReplyBlock.parse(long)
  precondition(safe.count == 1 && String(safe[0].body.characters) == long)
}
private let grid = ReplyBlock.parse("""
| 项目 | 备注 | 结论 |
|---|---|---|
| **甲**和乙 | | 通过 |
| | 中间 | |
| 长文本 | \(String(repeating:"测试", count:120)) | \(String(repeating:"x",count:240)) |
""")[0]
precondition(grid.cells.map(\.count) == [3,3,3,3])
precondition(grid.tableText.contains("甲和乙\t\t通过\n\t中间\t\n"))
precondition(grid.cells[3][2].characters.count == 240)
print("PASS sparse tables, styled text, long Chinese and unbroken cells")
print("PASS rich reply headings, emphasis, links, lists, quotes, tables, literal code")
'''
with TemporaryDirectory() as temp:
    path=Path(temp)/'check.swift'
    path.write_text('import Foundation\n'+parser+test)
    subprocess.run(['swift',str(path)],check=True)
