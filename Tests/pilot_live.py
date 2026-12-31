"""Exercise the actual Foundation codec without a microphone, credentials or network."""
from pathlib import Path
import subprocess
import tempfile

wire = Path("Mac/Pilot/Bailian.swift").read_text().split("import SwiftUI")[0]
tests = r'''
let url = LiveWire.endpoint("ws-demo")!
precondition(url.host=="ws-demo.cn-beijing.maas.aliyuncs.com")
precondition(url.scheme=="wss" && url.query==nil)
for bad in ["", "https://other","x.y","ws-a@x","aaa/","ws-a\n",String(repeating:"x",count:64)] {
    precondition(LiveWire.endpoint(bad)==nil)
}
for path in ["/compatible-mode/v1","/apps/anthropic","/compatible-mode/v1/"] {
    precondition(LiveWire.workspace("https://ws-demo.cn-beijing.maas.aliyuncs.com"+path)=="ws-demo")
}
for bad in ["http://ws-demo.cn-beijing.maas.aliyuncs.com","https://ws-demo.cn-beijing.maas.aliyuncs.com.example.org","https://key@ws-demo.cn-beijing.maas.aliyuncs.com","https://ws-demo.cn-beijing.maas.aliyuncs.com/?secret"] {
    precondition(LiveWire.workspace(bad)==nil)
}
precondition(LiveWire.arguments(#"{"sources":[1,3]}"#,for:"save_report")?["sources"]=="1,3")
precondition(LiveWire.arguments(#"{"action":"point","value":[117,200]}"#,for:"act")?["value"]=="117,200")
precondition(LiveWire.arguments(#"{"action":"type","value":[117,200]}"#,for:"act")==nil)
precondition(LiveWire.arguments(#"{"drawing":{"size":35}}"#,for:"sketch")?["drawing"] != nil)
let msg=try JSONSerialization.data(withJSONObject:LiveWire.setup([["name":"observe"]],instructions:"test"))
let body=try JSONSerialization.jsonObject(with:msg) as! LiveWire.Object
let session=body["session"] as! LiveWire.Object
precondition(body["type"] as? String=="session.update")
precondition(session["input_audio_transcription"]==nil)
let diagnostic=LiveWire.setup([],instructions:"test",transcribe:true)["session"] as! LiveWire.Object
precondition(diagnostic["input_audio_transcription"] != nil)
let audio=session["audio"] as! LiveWire.Object
for (direction,rate) in [("input",16000),("output",24000)] {
    let stream=audio[direction] as! LiveWire.Object
    let format=stream["format"] as! LiveWire.Object
    precondition(format["sample_rate"] as? Int==rate)
}
precondition(LiveWire.arguments(#"{"action":"double","value":[350,420]}"#,for:"act")?["value"]=="350,420")
precondition(LiveWire.jpegPayload(Data(count:190000))!.count < 256000)
precondition(LiveWire.jpegPayload(Data(count:190001))==nil)
precondition((session["turn_detection"] as? LiveWire.Object)?["type"] as? String=="server_vad")
precondition((session["modalities"] as? [String])==["text"])
let functions=session["tools"] as! [LiveWire.Object]
precondition(functions.first?["type"] as? String=="function")
print("PASS Pilot Live endpoint, server VAD and text-only, setup and image limits")
'''
with tempfile.TemporaryDirectory() as tmp:
    script = Path(tmp) / "main.swift"
    script.write_text(wire + tests)
    subprocess.run(["swift", str(script)], check=True)

# Run the real continuous pump against an in-memory socket. No UI actions.
turn = Path("Mac/Pilot/Bailian.swift").read_text().split("@MainActor final class BailianTurn")[1]
fake = r'''
import AppKit
import OSLog
enum ActionIssue:Error {case shortcut}
struct LiveLookupMiss:Error {let reason:String;let controls:[String]}
struct Reobserve:Error {let reason:String}
struct LabError:Error {let message:String;init(_ text:String){message=text}}
struct BailianProfile {}
typealias PilotFrame=Int
typealias DesktopStep=Int
typealias WindowRef=Int
struct PilotSnapshot {typealias Stamp=Int;let stamp:Int;let png:Data}
struct PilotClickProbe {static let shared=Self();let enabled=false}
protocol DesktopSurface:AnyObject {}
@MainActor final class MacSurface:DesktopSurface {
    let driver=Driver()
    func beginLiveSpeech(_ text:String) {}
}
@MainActor final class Driver {
    let ref=1
    var stamp=0
    var loseSecond=false
    var isValid=true; func valid()->Bool{isValid}
    func dialog()->Int?{nil}
    func snapshot() async throws ->PilotSnapshot {
        stamp+=1
        if loseSecond && stamp==2 {return PilotSnapshot(stamp:stamp,png:Data())}
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:240,pixelsHigh:160,bitsPerSample:8,
            samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        memset(rep.bitmapData!,255,rep.bytesPerRow*160)
        return PilotSnapshot(stamp:stamp,png:rep.representation(using:.png,properties:[:])!)
    }
}
enum LiveTrace { static let active=false;static func write(_ id:String,_ turn:Int,_ event:String,_ fields:[String:String]){} }
@MainActor final class LiveTools {
    var speech=""
    var inputAttempts=0
    func beginSpeech(_ text:String) {speech=text}
    func nativeAction(for name:String) async throws -> (tool:String,status:String)? {nil}
    let wantsNativeSystem=false
    let recoverMisses=true
    var traceApp:String{"test"}
    var count=0,keyAttempts=0
    // INSERT_ACTUAL_FRAME_PIPELINE
    var stamp:Int? {uploaded?.stamp}
    func call(_ name:String,_ args:[String:Any]) async throws -> [String:Any] {
        if name=="sketch" {
            if args["operation"] as? String=="replace" {return ["performed":true,"status":"已更新上一幅涂鸦"]}
            throw LiveLookupMiss(reason:"bad paths",controls:[])
        }
        if name=="act" {
            if args["action"] as? String=="key" {keyAttempts+=1;return ["performed":true]}
            if args["action"] as? String=="click" {return ["performed":false]}
            precondition(args["action"] as? String=="type")
            inputAttempts+=1
            throw Reobserve(reason:"no focus")
        }
        if name=="say" {count+=1;return ["ok":true]}
        if name=="web" {return ["performed":true,"pending_report":true]}
        if name=="bad" {throw LabError("bad")}
        precondition(name=="observe")
        count+=1
        return ["found":true]
    }
}
@MainActor final class BailianLink {
    static var simulateVideo=false
    var isRTC:Bool {Self.simulateVideo}
    func outbound() async ->[Int]? {nil}
    func startVideo()async throws ->AsyncStream<Data>{fatalError()}
    func sendVideo(_ data:Data)async throws{fatalError()}
    static var sent:[String]=[]
    static var replies=[LiveWire.Object]()
    var canRetryASR:Bool {true}
    init(_ p:BailianProfile) throws {}
    func close(){}
    func connect(transcribe:Bool=false) async throws{}
    static func message(_ error:Error)->String{"failed"}
    func read() async throws ->LiveWire.Object {
        while Self.replies.isEmpty {try await Task.sleep(for:.milliseconds(5))}
        try Task.checkCancellation()
        return Self.replies.removeFirst()
    }
    func send(_ event:LiveWire.Object) async throws {Self.sent.append(event["type"] as! String)}
}
@main struct Test {
    @MainActor static func main() async throws {
        let start:LiveWire.Object=["type":"input_audio_buffer.speech_started"]
        let end:LiveWire.Object=["type":"input_audio_buffer.speech_stopped"]
        let created:LiveWire.Object=["type":"response.created","response":["id":"r"]]
        let call:LiveWire.Object=["type":"response.function_call_arguments.done","response_id":"r","call_id":"test","name":"observe","arguments":"{}"]
        let done:LiveWire.Object=["type":"response.done","response":["id":"r","status":"completed"]]
        for mode in ["normal","duplicate","cancel","revoked","interrupt","badFrame"] {
            let tools=LiveTools(),turn=try BailianTurn(BailianProfile(),tools:tools)
            let surface=MacSurface()
            surface.driver.loseSecond=(mode=="badFrame")
            tools.surface=surface
            BailianLink.sent=[];BailianLink.replies=[]
            var reply:String?
            var allowed=true
            turn.permitted={allowed}
            turn.complete={reply=$1 ? $0:"failed"}
            turn.start()
            for _ in 0..<5 {precondition(turn.push(Data(count:640)))}
            try await Task.sleep(for:.milliseconds(330))
            precondition(BailianLink.sent.prefix(2)==["input_audio_buffer.append","input_image_buffer.append"])
            // A model call without any prior voice must not run.
            BailianLink.replies=[created,call,done]
            try await Task.sleep(for:.milliseconds(60))
            precondition(tools.count==0)
            if mode=="cancel" {turn.stop()}
            if mode=="revoked" {allowed=false}
            BailianLink.replies=[start,end,created,call,done]
            if mode=="interrupt" {BailianLink.replies.append(start)}
            try await Task.sleep(for:.milliseconds(mode=="badFrame" ? 1350:1050))
            if mode=="duplicate" {BailianLink.replies += [created,call,done]}
            else {BailianLink.replies += [created,["type":"response.text.delta","response_id":"r","delta":"OK"],done]}
            try await Task.sleep(for:.milliseconds(80))
            if mode=="badFrame" {
                precondition(reply?.hasSuffix("OK")==true && tools.count==1 && tools.lastFrame != nil && tools.stamp==3)
                try await Task.sleep(for:.milliseconds(1250))
                precondition((tools.stamp ?? 0)>=4 && tools.lastFrame != nil)
                print("PASS malformed post-action frame discarded, same session recovered")
            }
            switch mode {
            case "badFrame":break
            case "normal":precondition(tools.stamp==2 && reply?.hasSuffix("OK")==true && tools.count==1 && BailianLink.sent.contains("conversation.item.create") && BailianLink.sent.filter{$0=="input_image_buffer.append"}.count>=2)
            case "duplicate":
                precondition(reply==nil && tools.count==1)
                BailianLink.replies=[start,end,created,["type":"response.text.delta","response_id":"r","delta":"recovered"],done]
                try await Task.sleep(for:.milliseconds(100))
                precondition(reply?.hasSuffix("recovered")==true)
            case "cancel","interrupt":precondition(reply==nil && tools.count==0)
            default:precondition(reply=="failed" && tools.count==0)
            }
            turn.stop()
        }
        let tools=LiveTools(),turn=try BailianTurn(BailianProfile(),tools:tools)
        turn.permitted={true}
        var replies=[String]()
        turn.complete={text,ok in precondition(ok);replies.append(text)}
        BailianLink.sent=[];BailianLink.replies=[start,end]
        turn.start()
        for i in 0..<25 {
            var next=call
            next["name"]="say";next["call_id"]="unique-\(i)"
            next["arguments"]="{\"text\":\"step-\(min(i,20))\"}"
            BailianLink.replies += [created,next,done]
            try await Task.sleep(for:.milliseconds(85))
        }
        precondition(tools.count==25 && replies.isEmpty,"calls=\(tools.count), replies=\(replies)")
        var pairA=call;pairA["call_id"]="a";pairA["name"]="say"
        var pairB=pairA;pairB["call_id"]="b"
        let requests=BailianLink.sent.filter{$0=="response.create"}.count
        BailianLink.replies=[created,pairA,pairB,done]
        try await Task.sleep(for:.milliseconds(120))
        precondition(tools.count==27 && BailianLink.sent.filter{$0=="response.create"}.count==requests+1)
        print("PASS two model actions in one response")
        var bad=call;bad["name"]="bad";bad["call_id"]="bad"
        BailianLink.replies=[start,end,created,bad,done]
        try await Task.sleep(for:.milliseconds(70))
        precondition(replies.isEmpty)
        BailianLink.replies=[start,end,created,["type":"response.text.delta","response_id":"r","delta":"still here"],done]
        try await Task.sleep(for:.milliseconds(70))
        precondition(replies.last?.hasSuffix("still here")==true)
        turn.stop()
        let t=LiveTools(),test=try BailianTurn(BailianProfile(),tools:t)
        test.permitted={true}
        test.complete={text,ok in precondition(ok);replies.append(text)}
        var speech=start;speech["item_id"]="current"
        BailianLink.replies=[speech,end,["type":"conversation.item.input_audio_transcription.completed","item_id":"current","transcript":"本轮"],["type":"conversation.item.input_audio_transcription.completed","item_id":"old","transcript":"前一轮"]]
        test.start()
        try await Task.sleep(for:.milliseconds(60))
        precondition(t.speech=="本轮")
        for i in 0..<3 {
            var next=call
            next["name"]="act";next["call_id"]="input-\(i)"
            next["arguments"]=i==1 ? #"{"action":"key","value":"return"}"# : #"{"action":"type","value":"demo"}"#
            BailianLink.replies += [created,next,done]
            try await Task.sleep(for:.milliseconds(1150))
        }
        precondition(t.inputAttempts==2 && t.keyAttempts==1)
        BailianLink.replies=[start,end,created,["type":"error","error":["type":"invalid_request_error"]]]
        try await Task.sleep(for:.milliseconds(60))
        precondition(replies.last?.contains("invalid_request_error") != true)
        let late:LiveWire.Object=["type":"response.text.delta","response_id":"r","delta":"late reply"]
        BailianLink.replies=[late,done]
        try await Task.sleep(for:.milliseconds(90))
        precondition(replies.last?.hasSuffix("late reply")==true)
        let fault:LiveWire.Object=["type":"error","error":["type":"invalid_request_error","event_id":"event_next_test"]]
        let sentAtFault=BailianLink.sent.count
        BailianLink.replies=[start,end,fault,start,end]
        try await Task.sleep(for:.milliseconds(550))
        precondition(BailianLink.sent.count==sentAtFault)
        BailianLink.replies=[fault]
        try await Task.sleep(for:.milliseconds(580))
        precondition(Array(BailianLink.sent.dropFirst(sentAtFault))==["response.create"])
        BailianLink.replies=[fault]
        try await Task.sleep(for:.milliseconds(550))
        precondition(BailianLink.sent.count==sentAtFault+1)
        print("PASS late reply, VAD race and single response retry")
        BailianLink.replies=[start,end,created,["type":"response.text.delta","response_id":"r","delta":"next"],done]
        try await Task.sleep(for:.milliseconds(60))
        precondition(replies.last?.hasSuffix("next")==true)
        var click=call;click["name"]="act";click["call_id"]="missed"
        click["arguments"] = #"{"action":"click","value":"missing"}"#
        BailianLink.replies=[speech,end,["type":"conversation.item.input_audio_transcription.completed","item_id":"current","transcript":"test"],created,click,done]
        try await Task.sleep(for:.milliseconds(1300))
        let before=BailianLink.sent.count
        BailianLink.replies=[created,["type":"response.text.delta","response_id":"r","delta":"retrying"],done]
        try await Task.sleep(for:.milliseconds(100))
        precondition(BailianLink.sent.count==before+1 && BailianLink.sent.last=="response.create" && replies.last?.hasSuffix("next")==true)
        BailianLink.replies=[created,["type":"response.text.delta","response_id":"r","delta":"need help"],done]
        try await Task.sleep(for:.milliseconds(100))
        precondition(BailianLink.sent.count==before+1 && replies.last?.hasSuffix("need help")==true)
        var web=call;web["name"]="web";web["call_id"]="live_web"
        BailianLink.replies=[speech,end,["type":"conversation.item.input_audio_transcription.completed","item_id":"current","transcript":"联网保存到桌面"],created,web,done]
        try await Task.sleep(for:.milliseconds(170))
        let initial=BailianLink.sent.count
        let claim:LiveWire.Object=["type":"response.text.delta","response_id":"r","delta":"saved"]
        BailianLink.replies=[created,claim,done]
        try await Task.sleep(for:.milliseconds(100))
        precondition(BailianLink.sent.count==initial+1 && BailianLink.sent.last=="response.create" && replies.last?.hasSuffix("need help")==true)
        BailianLink.replies=[created,claim,done]
        try await Task.sleep(for:.milliseconds(100))
        precondition(replies.last?.contains("未保存")==true)
        var draw=call;draw["name"]="sketch";draw["call_id"]="sketch1";draw["arguments"]="{}"
        BailianLink.replies=[speech,end,["type":"conversation.item.input_audio_transcription.completed","item_id":"current","transcript":"你只画了一部分"],created,draw,done]
        try await Task.sleep(for:.milliseconds(170))
        let prior=BailianLink.sent.count
        BailianLink.replies=[created,claim,done]
        try await Task.sleep(for:.milliseconds(100))
        precondition(BailianLink.sent.count==prior+1 && BailianLink.sent.last=="response.create" && replies.last != "saved")
        draw["call_id"]="sketch2";draw["arguments"] = #"{"operation":"replace"}"#
        BailianLink.replies=[created,draw,done]
        try await Task.sleep(for:.milliseconds(150))
        precondition(replies.last=="已更新上一幅涂鸦")
        print("PASS sketch failed, text claim rejected, replacement executed")
        print("PASS missing file receipt triggers one replan and never accepts a false save")
        print("PASS replan once after missed click without replaying original click")
        print("PASS provider event isolates current turn, next turn works")
        BailianLink.simulateVideo=true
        let asked=BailianLink.sent.count
        let verbal:LiveWire.Object=["type":"response.text.delta","response_id":"r","delta":"明白"]
        BailianLink.replies=[speech,end,["type":"conversation.item.input_audio_transcription.completed","item_id":"current","transcript":"测试"],created,verbal,done,created,verbal,done]
        try await Task.sleep(for:.milliseconds(120))
        precondition(BailianLink.sent.count==asked+1 && BailianLink.sent.last=="response.create" && replies.last?.hasSuffix("明白")==true)
        var pendingCall=call
        pendingCall["call_id"]="pending-observe"
        let baseline=t.count, sentBefore=BailianLink.sent.count, answersBefore=replies.count
        BailianLink.replies=[speech,end,created,pendingCall,done]
        for _ in 0..<40 where t.count==baseline {try await Task.sleep(for:.milliseconds(5))}
        precondition(t.count==baseline+1)
        BailianLink.replies=[["type":"error","error":["type":"invalid_request_error"]]]
        try await Task.sleep(for:.milliseconds(850))
        precondition(t.count==baseline+1 && replies.count==answersBefore)
        precondition(Array(BailianLink.sent.dropFirst(sentBefore))==["conversation.item.create","response.create"])
        print("PASS mid-tool request error preserves one action and one result")
        BailianLink.simulateVideo=false
        print("PASS RTC text-only turn reviewed exactly once")
        let lastReply=replies.last
        BailianLink.replies=[speech,end,created,["type":"error","error":["code":"conversation_already_has_active_response"]],["type":"response.text.delta","response_id":"r","delta":"still active"],done]
        try await Task.sleep(for:.milliseconds(110))
        precondition(replies.last != lastReply && replies.last?.hasSuffix("still active")==true)
        let priorCount=BailianLink.sent.count
        BailianLink.replies=[speech,end,["type":"error","error":["type":"server_error"]]]
        try await Task.sleep(for:.milliseconds(100))
        precondition(BailianLink.sent.count==priorCount+1 && BailianLink.sent.last=="response.create")
        print("PASS active response preserved and transient fault resumes without replay")
        test.onTranscript={ $0.contains("字幕") ? "字幕已开启":nil }
        BailianLink.replies=[speech,end,["type":"conversation.item.input_audio_transcription.completed","item_id":"current","transcript":"你可以在屏幕上为我显示字幕吗？"],created,claim,done]
        try await Task.sleep(for:.milliseconds(170))
        precondition(replies.last=="字幕已开启")
        let replaced=MacSurface(),fresh=MacSurface()
        t.surface=replaced
        t.foreground={fresh}
        replaced.driver.isValid=false
        precondition(t.followForeground() && t.surface === fresh && t.stamp==nil)
        let newFrame=try await t.frame()
        precondition(newFrame != nil)
        print("PASS rebound surface has a usable first frame")
        test.stop()
        print("PASS stale ASR ignored, model-directed key and repeated input")
        print("PASS 25 calls including identical content, tool failure, next voice on same socket")
        print("PASS continuous frames, voice gate, tool output, duplicate, cancellation, interruption and revocation")
    }
}
@MainActor final class BailianTurn'''
with tempfile.TemporaryDirectory() as tmp:
    script=Path(tmp)/"Test.swift"
    tools=Path("Mac/Pilot/LiveTools.swift").read_text()
    pipeline=tools[tools.index("  var surface: DesktopSurface?"):tools.index("  static func coordinates(")]
    script.write_text(wire+fake.replace("// INSERT_ACTUAL_FRAME_PIPELINE",pipeline)+turn)
    binary=Path(tmp)/"probe"
    subprocess.run(["swiftc","-parse-as-library",str(script),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)

# A visual action receives coordinates, never a title to match.
launch=Path("Mac/Pilot/Applications.swift").read_text()
with tempfile.TemporaryDirectory() as tmp:
    script=Path(tmp)/"main.swift"
    script.write_text("import Foundation\nenum Tools {typealias Object=[String:Any]\n"+tools[tools.index("  static let instructions"):tools.index("  var sketchAction:")]+tools[tools.index("  static func coordinates"):tools.index("  func call(")]+''' }
let names=Tools.declarations(lowercase:true).compactMap{$0["name"] as? String}
precondition(names==["open","observe","act","say"])
precondition(Tools.coordinates("左边的标题")==nil)
precondition(Tools.coordinates(" 481, 321 ")==[481,321])
precondition(Tools.coordinates("1001,20")==nil)
print("PASS visual only pointer protocol, no label lookup")
''')
    subprocess.run(["swift",str(script)],check=True)

# Compile the actual spoken command parser. Never adjust real device settings.
commands=Path("Mac/Pilot/Commands.swift").read_text()
orders=Path("Mac/Pilot/SystemOrders.swift").read_text()
with tempfile.TemporaryDirectory() as tmp:
    script=Path(tmp)/"main.swift"
    script.write_text("import Foundation\nenum Command {\n"+
        commands[commands.index("  static let separators"):commands.index("  static func fragment")]+"}\nenum Spoken {\n"+
        launch[launch.index("  static func strip("):launch.index("  static func launchName")]+
        "}\n"+orders[orders.index("struct SystemOrder:"):orders.index("  struct Device")]+"}\n"+'''
precondition(SystemOrder.parse("为我调低电脑音量。")==SystemOrder(.sound,.adjust(-10)))
precondition(SystemOrder.parse("给我放大音量。")==SystemOrder(.sound,.adjust(10)))
precondition(SystemOrder.parse("大一点音量，现在是静音状态。")==SystemOrder(.sound,.adjust(10)))
precondition(SystemOrder.parse("提高系统亮度")==SystemOrder(.light,.adjust(10)))
precondition(SystemOrder.parse("不要调低电脑音量")==nil)
precondition(SystemOrder.parse("输入调低电脑音量")==nil)
print("PASS volume and brightness parsing without hardware access")
''')
    subprocess.run(["swift",str(script)],check=True)

# Reproduce a model asking for a keyboard action over a music window.
vision=Path("Mac/Pilot/LocalVision.swift").read_text()
with tempfile.TemporaryDirectory() as tmp:
    script=Path(tmp)/"Route.swift"
    script.write_text("import Foundation\nenum Command {\n"+
        commands[commands.index("  static let separators"):commands.index("  static func fragment")]+
        commands[commands.index("  static func allowedTyping"):commands.index("struct Utterance")]+
        "enum Spoken {\n"+launch[launch.index("  static func strip("):launch.index("  static func launchName")]+
        launch[launch.index("  static func negated("):launch.index("enum WindowVerb")]+
        vision[vision.index("enum SearchField {"):vision.index("  static func toolbar(")]+"}\n"+
        orders[orders.index("struct SystemOrder:"):orders.index("  struct Device")]+"}\n"+'''
final class MacSurface {
    var queries=[String]()
    func searchOnce(_ query:String) async throws ->String? {queries.append(query);return "ok"}
}
final class Tools {
    let recoverMisses=true
    var speech=""
    let surface:Any=MacSurface()
    var attemptedSearch=false
    var submitted=false
    func call(_ name:String,_ args:[String:String])async throws ->[String:Any] {
        precondition(name=="system" && args.isEmpty)
        return ["status":"ok"]
    }
''' + tools[tools.index("  func nativeAction("):tools.index("  var wantsNativeSystem:")]+'''
}
@main struct Test {
    static func main() async throws {
        precondition(SearchField.permits("测试词",goal:"还是想听测试词",modelSearch:true))
        precondition(!SearchField.permits("测试词",goal:"不要搜测试词",modelSearch:true))
        precondition(!SearchField.permits("测试词",goal:"还是想听别的",modelSearch:true))
        precondition(!SearchField.permits("测试词",goal:"还是想听测试词"))
        let t=Tools()
        for phrase in ["为我调低电脑音量。","为我退出示例应用。","调高系统亮度"] {
            t.speech=phrase
            let local=try await t.nativeAction(for:"act")
            precondition(local==nil)
            let explicit=try await t.nativeAction(for:"system")
            precondition(explicit?.tool=="system")
        }
        t.speech="为我搜索《测试词》。"
        let result=try await t.nativeAction(for:"act")
        precondition(result==nil)
        let duplicate=try await t.nativeAction(for:"act")
        precondition(duplicate==nil && (t.surface as! MacSurface).queries.isEmpty)
        t.speech="不要调低电脑音量"
        let rejected=try await t.nativeAction(for:"act")
        precondition(rejected==nil)
        print("PASS system routing, negative instruction, model tool choice preserved")
    }
}
''')
    binary=Path(tmp)/"route"
    subprocess.run(["swiftc","-parse-as-library",str(script),"-o",str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
