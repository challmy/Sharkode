"""Run the live overlay dispatcher without a microphone, model, or desktop windows."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1] / "Mac/Pilot"
def part(file, start, stop):
    text = (root / (file + ".swift")).read_text()
    left = text.index(start)
    return text[left:text.index(stop, left)]

swift = """
import SwiftUI
struct LabError:Error { init(_ text:String) {} }
struct LiveLookupMiss:Error {let reason:String;let controls:[String]}
enum PilotJSON {static func unfence(_ s:String)->String{s}}
enum Command {
""" + part("Commands", "  static let separators", "  static func fragment") + """
}
enum Launch {
""" + part("Applications", "  static func key(", "  struct Entry") + """
}
""" + part("Applications","enum Spoken {","\n}") + """
}
""" + part("Captions","enum Ink:", "  var color:") + """
}
""" + part("Captions","struct CaptionChange:", "private struct CaptionBubble") + """
for phrase in ["你可以在屏幕上为我显示字幕吗？","你能为我产出字幕吗","显示我们交互的字幕"] {
  precondition(CaptionChange.conversation(phrase,enabled:false)?.visible == true)
}
precondition(CaptionChange.conversation("关闭字幕",enabled:true)?.visible == false)
precondition(CaptionChange.conversation("打开视频字幕",enabled:false) == nil)
""" + part("ScreenSketch","enum SketchOrder", "  // Only rasterize") + """
}
final class Overlay {
  var marks=[SketchOrder.Mark]()
""" + part("ScreenSketch","  struct RemovalContext", "  private(set) lazy var panel") + """
  func replaceLast(_ mark:SketchOrder.Mark,on:Bool,shared:Bool)->String {marks[marks.count-1]=mark;return "updated"}
  func apply(_ order:SketchOrder,on:Bool,shared:Bool)->String {
    switch order {
    case .add(let mark): marks.append(mark)
    case .clear: marks.removeAll()
    case .remove(let id): marks.removeAll{$0.id==id}
    case .undo: _=marks.popLast()
    }
    return "ok"
  }
}
final class Host {
    var remoteStop:Bool?=true
    var captions=(sketch:Overlay(),screen:Optional(true),display:Optional(false))
    var sketchAction:((String,String,String)throws->String)?
    func setup(){
      let tools=self
""" + part("Control","    tools.sketchAction=", "    tools.systemAction=") + """
    }
}
let style=CaptionChange.conversation("你把字幕给我调到二十字号，然后把颜色换成蓝色。",enabled:true)
precondition(style?.ink == .blue && style?.size == 20)
precondition(CaptionChange.conversation("字儿太大了，你给我调到二十号。",enabled:true)?.size==20)
precondition(CaptionChange.conversation("换成蓝色",enabled:true)?.ink == .blue)
precondition(CaptionChange.conversation("换成蓝色",enabled:false)==nil)
let host=Host()
host.setup()
@MainActor func call(_ s:String,_ raw:String,_ operation:String="add")throws->String {try host.sketchAction!(s,raw,operation)}
let paths=#"{"x":50,"y":50,"size":35,"paths":[{"color":"蓝","points":[[0,0],[20,10,80,90,100,100]]}]}"#
_ = try call("哎，算了，你在屏幕上给我画一个爱心吧。",paths)
_ = try call("再画个图案",paths)
precondition(host.captions.sketch.marks.count==2)
let old=host.captions.sketch.marks.map{$0.id}
_ = try call("你只画了一颗星星。",paths,"replace")
precondition(host.captions.sketch.marks[0].id==old[0] && host.captions.sketch.marks[1].id != old[1])
precondition((try? call("补全","{}","replace"))==nil)
for (speech,payload) in [("不要画画",paths),("帮我画画","{}"),("删除文件","")] {
    precondition((try? call(speech,payload))==nil)
}
precondition(host.captions.sketch.marks.count==2)
_ = try call("把所有涂鸦都去掉","")
precondition(host.captions.sketch.marks.isEmpty)
host.remoteStop=nil
precondition((try? call("画画",paths))==nil)
print("PASS live overlay dispatch, clear, invalid paths, replace, negation, revocation")
"""
with tempfile.TemporaryDirectory() as d:
    source = Path(d) / "main.swift"
    source.write_text(swift)
    subprocess.run(["swift", "-swift-version", "6", str(source)], check=True)
