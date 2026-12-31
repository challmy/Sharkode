"""Exercise the phone sender with a synthetic backlog over real local P2P."""
from pathlib import Path
import subprocess
import tempfile

voice=Path("Phone/Voice.swift").read_text()
sender=voice[voice.index("@MainActor private struct SkySender"):voice.index("@MainActor final class SkyTalk")]
src="""import Foundation
import SharkPeer
struct LinkError:Error {init(_ message:String){}}
class Blocked {
    var busy=true
    func micReady()->Bool {true}
    func sendMic(_ packet:Data) throws {if busy {throw LinkError("busy")}}
}
"""+sender+sender.replace("SkySender","BlockedSender").replace("link:PeerLink","link:Blocked").split("private struct SkyReceipt")[0]+"""
@main struct Test {
    @MainActor static func main() async throws {
        let blocked=Blocked()
        var probe=BlockedSender(), receipt=SkyReceipt()
        let start=ContinuousClock.now
        receipt.confirm(audio:true,at:start)
        for _ in 0..<15 {
            let sent=try await probe.send(Data(count:657),on:blocked)
            precondition(!sent)
        }
        precondition(!receipt.expired(at:start.advanced(by:.seconds(3)),pilot:true,continuous:true))
        precondition(receipt.expired(at:start.advanced(by:.seconds(5)),pilot:true,continuous:true))
        let recovery=Task { @MainActor in try await Task.sleep(for:.milliseconds(250));blocked.busy=false }
        let retried=try await probe.send(Data(count:661),on:blocked,retryBusy:true)
        try await recovery.value
        precondition(retried)
        let resumed=try await probe.send(Data(count:657),on:blocked)
        precondition(resumed && !receipt.expired(at:start.advanced(by:.milliseconds(350))))
        receipt.confirm(audio:true,at:start.advanced(by:.milliseconds(350)))
        precondition(!receipt.expired(at:start.advanced(by:.milliseconds(900))))
        precondition(receipt.expired(at:start.advanced(by:.milliseconds(1250))))
        precondition(!receipt.expired(at:start.advanced(by:.milliseconds(1500)),pilot:true))
        precondition(receipt.expired(at:start.advanced(by:.milliseconds(2200)),pilot:true))
        print("15 blocked packets recovered; missing acknowledgements expire")
        let a=PeerLink("",ifacePrefix:"")!, b=PeerLink("",ifacePrefix:"")!
        defer {a.close();b.close()}
        var error:NSError?
        let offer=a.offer(&error)
        let answer=b.answer(offer,error:&error)
        precondition(error==nil)
        try a.accept(answer)
        precondition(a.ready(5000))
        try a.openVoiceMic()
        for _ in 0..<100 where !a.micReady() || !b.micReady() {try await Task.sleep(for:.milliseconds(10))}
        let reader=Task.detached {
            var count=0
            while count<540 {
                guard try b.readMic(500).count==657 else {break}
                count+=1
            }
            return count
        }
        var send=SkySender(),total=0
        for _ in 0..<60 {
            for _ in 0..<9 {
                if try await send.send(Data(count:657),on:a) { total+=1 }
            }
        }
        let received=try await reader.value
        print("Sent",total,"received",received,"of 540")
        precondition(total==540 && received==540)
        // Numbered Pilot audio must survive a cold Mac UI stall and keep its
        // release marker behind every frame of the same turn.
        let turn=Data(repeating:42,count:16)
        let mac=Task.detached {
            try await Task.sleep(for:.milliseconds(440))
            for i in 0..<120 {
                let packet=try b.readMic(800)
                precondition(packet.count==661 && packet.first==28 && packet[20]==UInt8(i))
                if i%4==0 {try b.sendMic(Data([9])+turn)}
            }
            let finish=try b.readMic(800)
            precondition(finish==Data([23])+turn+Data([0,0,0,120]))
        }
        let phone=Task.detached {
            for _ in 0..<30 {
                let ack=try a.readMic(1750)
                precondition(ack==Data([9])+turn)
            }
        }
        for i in 0..<120 {
            let packet=Data([28])+turn+Data([0,0,0,UInt8(i)])+Data(count:640)
            let ok=try await send.send(packet,on:a)
            precondition(ok)
            try await Task.sleep(for:.milliseconds(20))
        }
        try a.sendMic(Data([23])+turn+Data([0,0,0,120]))
        try await mac.value
        try await phone.value
        print("PASS Pilot hold 120/120 frames and 30 ACKs after a 440ms Mac stall; release arrived last")
    }
}
"""
with tempfile.TemporaryDirectory() as tmp:
    f=Path(tmp)/"Burst.swift"
    f.write_text(src)
    subprocess.run(["swiftc","-parse-as-library","-F","ThirdParty/SharkPeer.xcframework/macos-arm64_x86_64","-framework","SharkPeer",str(f),"-o",tmp+"/run"],check=True)
    subprocess.run([tmp+"/run"],check=True)
