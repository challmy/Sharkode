"""Exercise the actual Swift host gate with an in-memory dispatch and ledger."""
from pathlib import Path
import tempfile,subprocess
src=(Path(__file__).resolve().parents[1]/'Shared/Account.swift').read_text()
gate=src[src.index('@MainActor\nfinal class CanvasSendMeter'):src.index('@MainActor\nenum CloudDevice')]
harness='''
import Foundation
struct RemoteRejection:LocalizedError{
 let reason:String
 var errorDescription:String?{reason}
}
struct ChatCall {
 enum Op{case send,receipt,answer,list,read,follow,interrupt,create}
 var op:Op
 var thread="room"
 var session:UUID?
 var id=UUID()
}
enum Request {case chat(ChatCall)}
struct Snapshot{var agentPage:Page?}
struct Page {var receipt:String}
enum Reply {case state(Snapshot),rejected(String)}
'''
test='''
@main struct QA {
 @MainActor static func main() async{
  let meter=CanvasSendMeter()
  var log=[String](), dispatched=0,seen=Set<UUID>(),limit=false,failed=false,offline=false
  var key:UUID?
  func measure(_ id:UUID,_ phase:String) async throws {
   log.append(phase)
   if phase=="reserve"{
    key=id
    if limit {throw RemoteRejection(reason:"limit")}
    if offline {throw URLError(.timedOut)}
   } else {precondition(key==id)}
  }
  func handle(_ req:Request)async->Reply{
   guard case .chat(let q)=req else {fatalError()}
   if q.op == .send {
    dispatched+=1
    if failed{return .rejected("failed")}
    seen.insert(q.id)
   }
   return .state(Snapshot(agentPage:Page(receipt:seen.contains(q.id) ? "accepted":"unknown")))
  }
  func run(_ call:ChatCall)async{_ = await meter.run(call,measure:measure,handle:handle)}
  for op in [ChatCall.Op.list,.read,.receipt,.create,.answer,.interrupt,.follow]{await run(ChatCall(op:op))}
  precondition(log.isEmpty)
  let message=ChatCall(op:.send)
  limit=true;await run(message);precondition(log==["reserve"] && dispatched==0)
  limit=false;offline=true;log=[];await run(message)
  precondition(log==["reserve","release"] && dispatched==0)
  offline=false;failed=true;log=[];await run(message)
  precondition(log==["reserve","release"] && dispatched==1)
  failed=false;log=[];await run(message);await run(message)
  precondition(log==["reserve","commit"] && dispatched==2)
  print("PASS Canvas Swift quota: non-sends, denial, lost reservation, failure, delivery, duplicate")
 }
}
'''
with tempfile.TemporaryDirectory() as td:
 f=Path(td)/'meter.swift'
 f.write_text(harness+gate+test)
 subprocess.run(['swiftc','-parse-as-library',str(f),'-o',td+'/meter'],check=True)
 subprocess.run([td+'/meter'],check=True)
