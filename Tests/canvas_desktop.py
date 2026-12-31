"""Synthetic catalog and loopback-only Antigravity service. Never read real conversations."""
import json, sqlite3, subprocess, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

calls = []
class Fixture(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def do_POST(self):
        assert self.path == '/product.v1.ConversationService/CreateConversation'
        assert self.headers['x-antigravity-csrf-token']=='fixture'
        data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        text = data['prompt'][0]['text']
        assert data == {'prompt':[{'text':text}]}
        calls.append(text)
        if text=='redirect':
            self.send_response(307)
            self.send_header('Location','/forbidden')
        else:
            if text=='timeout': time.sleep(.6)
            self.send_response(200)
        self.end_headers()
        try:
            self.wfile.write(json.dumps({'conversation':{'id':'bad' if text=='invalid' else '983312fc-250b-446b-a627-43ae20ccd894'}}).encode())
        except OSError: pass

with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp)
    server=ThreadingHTTPServer(('127.0.0.1',0),Fixture)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    with sqlite3.connect(root/'state_5.sqlite') as c:
        c.execute('create table threads(id text primary key,title text,archived integer)')
        c.executemany('insert into threads values(?,?,?)',[('b','database',0),('c','archived',1),('d','other',0)])
    (root/'session_index.jsonl').write_text('bad\n'+''.join(json.dumps(dict(id=k,thread_name=v))+'\n' for k,v in [('a','old'),('a','latest'),('d','excluded')]))
    src=Path('Mac/AgentHost.swift').read_text()
    a=src.index('  static func discover() -> Self? {',src.index('private struct GravityDesktop'))
    b=src.index('  private final class LocalOnly',a)
    src=src[:a]+f'  static func discover() -> Self? {{ Self(pid:1,port:{server.server_port},token:"fixture") }}\n'+src[b:]
    src=src.replace('timeoutInterval:12)','timeoutInterval:0.25)')
    src+=r'''
extension AgentHost {
  @MainActor fileprivate func fixture(_ home:URL) async throws {
    let names=CanvasNames.titles(["a","b","c"],home:home)
    precondition(names==["a":"latest","b":"database"])
    root=FileManager.default.homeDirectoryForCurrentUser.path
    discoverAll=true
    desktopService=GravityDesktop.discover()
    for text in ["ok","invalid","redirect","timeout"] {
      let q=ChatCall(op:.create,provider:Self.independent)
      let first=try await perform(q,folder:"",auto:true)
      let again=try await perform(q,folder:"",auto:true)
      let id=first.thread!.id
      precondition(again.thread?.id==id)
      let msg=ChatCall(op:.send,thread:id,text:text)
      let t=Task {try await self.perform(msg,folder:"",auto:true)}
      await Task.yield()
      let other=try await perform(msg,folder:"",auto:true)
      let result=try await t.value
      let receipt=text=="ok" ? "accepted":"unknown"
      precondition([other.receipt,result.receipt].contains(receipt))
      let repeated=try await perform(msg,folder:"",auto:true)
      precondition(repeated.receipt==receipt)
      do { _=try await perform(ChatCall(op:.send,thread:id,text:"again"),folder:"",auto:true); fatalError("resent") } catch {}
    }
  }
}
@main struct Check {
  @MainActor static func main() async throws {
    try await AgentHost().fixture(URL(fileURLWithPath:FileManager.default.currentDirectoryPath))
  }
}
'''
    (root/'Agent.swift').write_text(src)
    subprocess.run(['swiftc','Shared/Protocol.swift',*sorted(Path('Mac/Agmente').glob('*.swift')),root/'Agent.swift','-o',root/'check'],check=True)
    subprocess.run([root/'check'],cwd=root,check=True,timeout=15)
    server.shutdown()
    assert calls==['ok','invalid','redirect','timeout'],calls
    print('PASS scoped catalog, duplicate drafts, concurrent sends, invalid reply, redirect and timeout')
