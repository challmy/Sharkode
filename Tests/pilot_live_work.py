"""Isolated tests of the production work tools. No desktop windows or real mail."""
from pathlib import Path
import subprocess, tempfile
def part(file,start,stop=None):
    path=Path(file) if "/" in file else Path("Mac/Pilot/"+file+".swift")
    s=path.read_text()
    left=s.index(start)
    return s[left:s.index(stop,left) if stop else None]

src="""import AppKit
struct LabError:Error {let message:String;init(_ s:String){message=s}}
enum Spoken {
"""+part("Applications","  static func negated(", "\n}")+"""
}
enum PilotWorkspace {
"""+part("PilotWorkspace","  static func sensitive","  static func refersToResult")+part("PilotWorkspace","  static func localEvidenceOnly","  // Only a text-only")+part("PilotWorkspace","  static func canSearch","  private static func numbers")+"""
}
enum WordFlow {
static func document(_ s:String)throws->Data{fatalError()}
static func write(_ d:Data,to:URL,named:String)throws->URL{fatalError()}
"""+part("WordFlow","  static func validate(","  struct Selection")+"""
}
enum ResearchSession {
"""+part("Research","  static func export(","  func run(")+"""
}
"""+part("Experiments/Pilot/Tasks/Draft.swift","struct Draft:","  static func decode")+part("Experiments/Pilot/Tasks/Draft.swift","  func matches(","struct WritingRequest")+part("Bailian","final class NoLiveRedirect","import SwiftUI")+part("LiveTools","// Public snippets").replace("URL.desktopDirectory","sandbox").replace("URL.documentsDirectory","sandbox").replace("URL.downloadsDirectory","sandbox").replace("NSWorkspace.shared.open(url)","url.scheme == \"mailto\"")+"""
@MainActor let sandbox=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
"""
test=r'''
@main struct Probe {
 @MainActor static func main()async throws {
   let html=#"<li class="b_algo"><h2><a href="https://example.org/test">A &amp; B</a></h2><p>Some usable text in a public document</p></li>"#
   let rows=LiveFeed.parse(html+html+html.replacingOccurrences(of:"https://",with:"file://"))
   precondition(rows.count==1 && rows.first?.title=="A & B")
   precondition(LiveWork.publicQuery("上海 2026-12-20",goal:"搜一下上海最近的天气")=="上海 2026-12-20")
   precondition(LiveWork.publicQuery("SwiftUI 框架",goal:"请调研 Swift UI")=="SwiftUI")
   precondition(LiveWork.publicQuery("不可见内容",goal:"查一下资料")==nil)
   precondition(LiveWork.publicQuery("项目 密码",goal:"查项目")==nil)
   let w=LiveWork(),g="生成一份 Markdown 报告保存到桌面"
   let args=["title":"测试","body":"第一行\n第二行","format":"md","sources":""]
   _=try await w.call("save_report",args,goal:g)
   let duplicate=try? await w.call("save_report",args,goal:g)
   precondition(duplicate != nil)
   _=try await LiveWork().call("save_report",args,goal:g)
   let paths=try FileManager.default.contentsOfDirectory(atPath:sandbox.path)
   precondition(paths.count==3)
   let report=try String(contentsOf:sandbox.appendingPathComponent("测试.md"),encoding:.utf8)
   precondition(report=="# 测试\n\n第一行\n第二行\n")
   var invalid=args
   invalid["sources"]="999"
   let missing=try? await LiveWork().call("save_report",invalid,goal:g)
   precondition(missing==nil)
   var plain=args
   plain["title"]="第二份"
   plain["body"]="# 第二份\n\n正文"
   _=try await LiveWork().call("save_report",plain,goal:"生成TXT保存到桌面")
   let raw=try String(contentsOf:sandbox.appendingPathComponent("第二份.txt"),encoding:.utf8)
   precondition(raw=="第二份\n正文")
   for query in ["不要联网搜索书籍","请搜索密钥","请上网搜索海洋"] {
     let rejected=try? await LiveWork().call("web",["query":"书籍"],goal:query)
     precondition(rejected==nil)
   }
   for bad in ["仅在屏幕显示","不要保存到桌面","上网搜索后保存到桌面"] {
     let result=try? await LiveWork().call("save_report",args,goal:bad)
     precondition(result==nil)
   }
   let compact=["body":"不需要补问文件名","sources":""]
   _=try await LiveWork().call("save_report",compact,goal:"请帮我把结果存一份")
   precondition(FileManager.default.fileExists(atPath:sandbox.appendingPathComponent("Pilot 报告.md").path))
   let draft=try Draft("a+b & test","one\ntwo & bcc=other")
   let url=try LiveWork.mail("tester@example.com",draft,goal:"写邮件给tester@example.com")
   precondition(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.count==2)
   for bad in ["不要发送邮件给tester@example.com","邮件发给other@example.com","邮件给tester@example.com和 other@example.com"] {
     precondition((try? LiveWork.mail("tester@example.com",draft,goal:bad))==nil)
   }
   print("PASS readback, non-overwrite, duplicate action, no source, recipient and header checks")
 }
}
'''
if __name__=="__main__":
    with tempfile.TemporaryDirectory() as temp:
        p=Path(temp)
        (p/"out").mkdir()
        (p/"work.swift").write_text(src+test)
        subprocess.run(["swiftc","-parse-as-library",str(p/"work.swift"),"-o",str(p/"test")],check=True)
        subprocess.run([str(p/"test"),str(p/"out")],check=True)
