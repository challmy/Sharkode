"""Exercise actual realtime codecs and live keyboard path without real credentials or input."""
from pathlib import Path
import subprocess, tempfile
root=Path('Mac/Pilot')
wire=(root/'Bailian.swift').read_text().split('import SwiftUI')[0]
surface=(root/'MacSurface.swift').read_text()
src=wire+(root/'RealtimeProtocol.swift').read_text()+'''
struct LabError:Error {init(_ message:String){}}
struct Reobserve:Error {let reason:String}
typealias O=LiveWire.Object
var secure=false
func IsSecureEventInputEnabled()->Bool {secure}
final class Driver {
    var keys=""
    func sendCharacters(_ text:String,validate:()throws->Void) async throws {
        for c in text {try validate();keys.append(c)}
    }
}
class Surface {
    var driver=Driver()
    func ready() throws {}
'''+surface[surface.index('  func liveType'):surface.index('  private func inputTarget')]+r'''
}
let legacy=try JSONDecoder().decode(BailianProfile.self,from:Data(#"{"space":"ws-demo","key":"dummy"}"#.utf8))
let legacyRequest=try legacy.request()
let rtc=try legacy.rtcRequest()
precondition(rtc?.httpMethod=="POST" && rtc?.url?.scheme=="https" && rtc?.url?.path=="/api/v1/webrtc/realtime" && rtc?.value(forHTTPHeaderField:"Content-Type")=="application/sdp")
precondition(legacy.provider == .qwen && legacyRequest.url?.host==LiveWire.endpoint("ws-demo")?.host && legacyRequest.url?.query=="model=qwen3.8-omni-flash-realtime")
let setup=LiveWire.setup([["name":"find","parameters":["type":"object"]]],instructions:"hello",transcribe:true)
for kind in RealtimeProtocol.allCases {
    for bad in ["http://example.org","ws://example.org","wss://example.org/?key=x","https://u:p@example.org","https://example.org/v1/chat/completions"] {
        let p=BailianProfile(provider:kind,address:bad,model:"example",key:"dummy")
        precondition((try? p.request())==nil)
    }
    let profile=BailianProfile(provider:kind,address:"wss://example.org/custom/stream?model=old",model:"custom+2",key:"dummy")
    let p=try JSONDecoder().decode(BailianProfile.self,from:JSONEncoder().encode(profile))
    let r=try p.request()
    precondition(r.url!.path=="/custom/stream" && !r.url!.absoluteString.contains("dummy"))
    var codec=RealtimeCodec(p)
    let packet=try codec.outgoing(setup)!
    let voice=Data(count:3200).base64EncodedString()
    let audio=try codec.outgoing(["type":"input_audio_buffer.append","audio":voice])!
    let image=try codec.outgoing(["type":"input_image_buffer.append","image":"abcdef"])!
    for o in [packet,audio,image] {precondition(JSONSerialization.isValidJSONObject(o))}
    if kind == .gemini {
        precondition(r.value(forHTTPHeaderField:"x-goog-api-key")=="dummy")
        precondition((packet["setup"] as! O)["model"] as? String=="models/custom+2")
        precondition(audio["realtimeInput"] != nil && image["realtimeInput"] != nil)
        let ack=try codec.incoming(["setupComplete":O()])
        precondition(ack.first?["type"] as? String=="session.updated")
        var events=try codec.incoming(["serverContent":["inputTranscription":["text":"测试"]]])
        let calls:[O]=["a","b"].map{["id":$0,"name":"find","args":["target":"字段"]]}
        events += try codec.incoming(["toolCall":["functionCalls":calls]])
        precondition(events.compactMap{$0["type"] as? String}==["input_audio_buffer.speech_started","input_audio_buffer.speech_stopped","conversation.item.input_audio_transcription.completed","response.created","response.function_call_arguments.done","response.function_call_arguments.done","response.done"])
        for id in ["a","b"] {
            let feedback=try codec.outgoing(["type":"conversation.item.create","item":["call_id":id,"output":"{}"]])
            if id=="a" {precondition(feedback==nil)}
            else {precondition(((feedback!["toolResponse"] as! O)["functionResponses"] as! [O]).count==2)}
        }
        let continuation=try codec.outgoing(["type":"response.create"])
        precondition(continuation==nil)
    } else {
        precondition(r.value(forHTTPHeaderField:"Authorization")=="Bearer dummy" && r.url?.query=="model=custom%2B2")
        precondition(Data(base64Encoded:audio["audio"] as! String)!.count==(kind == .openAI ? 4800:3200))
        if kind == .openAI {
            precondition((packet["session"] as! O)["type"] as? String=="realtime")
            precondition(image["type"] as? String=="conversation.item.create")
        }
    }
    print("PASS",kind)
}
let surface=Surface()
try await surface.liveType("https://example.invalid/data")
precondition(surface.driver.keys=="https://example.invalid/data")
secure=true
do {try await surface.liveType("blocked");fatalError()} catch is Reobserve {}
precondition(surface.driver.keys=="https://example.invalid/data")
print("PASS keyboard without AX editor, secure input preserved")
'''
with tempfile.TemporaryDirectory() as tmp:
    f=Path(tmp)/'test.swift'
    f.write_text(src)
    subprocess.run(['swift',str(f)],check=True)
