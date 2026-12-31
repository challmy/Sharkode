"""Exercise the installed Codex app-server with an isolated local Responses fixture."""
import os, tempfile, threading, subprocess, json, time
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class Model(BaseHTTPRequestHandler):
    count=0
    def do_POST(self):
        try: self.respond()
        except (BrokenPipeError, ConnectionResetError):
            if getattr(self,"sequence",0) < 2: raise  # Steering can cancel the original model stream.
    def respond(self):
        data=self.rfile.read(int(self.headers.get('Content-Length','0')))
        if not Model.count: Model.payload=data
        Model.count+=1
        self.sequence=Model.count
        if Model.count in (2,3,5): time.sleep(1.0)
        self.send_response(200)
        self.send_header('Content-Type','text/event-stream')
        self.end_headers()
        def send(kind,**kw):
            self.wfile.write(('event: '+kind+'\ndata: '+json.dumps(dict(type=kind,**kw))+'\n\n').encode())
            self.wfile.flush()
        item=dict(type='message',role='assistant',id='msg_1',content=[])
        send('response.created',response=dict(id='resp_1',status='in_progress',output=[]))
        send('response.output_item.added',output_index=0,item=item)
        for part in ['hel','lo','星'*6000]:
            send('response.output_text.delta',output_index=0,item_id='msg_1',content_index=0,delta=part)
            time.sleep(.12)
        item['content']=[dict(type='output_text',text='hello'+'星'*6000)]
        send('response.output_item.done',output_index=0,item=item)
        send('response.completed',response=dict(id='resp_1',status='completed',output=[item]))
with tempfile.TemporaryDirectory(dir='/tmp') as folder:
    root=Path(folder).resolve()
    home=root/'local'
    home.mkdir()
    server=ThreadingHTTPServer(('127.0.0.1',0),Model)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    (home/'config.toml').write_text(f'''model = "gpt-5.4"
model_provider = "fixture"
[model_providers.fixture]
name = "Local"
base_url = "http://127.0.0.1:{server.server_port}/v1"
wire_api = "responses"
[projects."{root}"]
trust_level = "trusted"
''')
    env=dict(CODEX_HOME=str(home),HOME=str(root),PATH=os.environ['PATH'],TMPDIR=folder)
    binary=Path(folder)/'chat'
    source=root/'Host.swift'
    source.write_text(Path('Mac/AgentHost.swift').read_text()+'\n'+Path('Tests/agent_shared.swift').read_text())
    subprocess.run(['swiftc' ,'Shared/Protocol.swift',*sorted(Path('Mac/Agmente').glob('*.swift')),source,'Tests/agent_chat.swift','-o',binary],check=True)
    # A separate Codex client deliberately keeps the thread open when idle.
    def desktop():
        while not (root/'ready').exists(): time.sleep(.02)
        tid=(root/'ready').read_text()
        cli=next(x for x in [Path('/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex'),Path('/Applications/Codex.app/Contents/Resources/codex'),Path('codex')] if x.exists() or str(x)=='codex')
        with subprocess.Popen([cli,'app-server'],cwd=root,env=env,stdin=-1,stdout=-1,stderr=-3,text=True) as proc:
            def rpc(method,**params):
                print(json.dumps(dict(id=1,method=method,params=params)),file=proc.stdin,flush=True)
                while True:
                    msg=json.loads(proc.stdout.readline())
                    if 'id' in msg: return msg
            rpc('initialize',clientInfo=dict(name='desktopFixture',version='1'))
            print(json.dumps(dict(method='initialized')),file=proc.stdin,flush=True)
            for _ in range(30):
                res=rpc('thread/resume',threadId=tid,cwd=str(root))
                if 'result' in res: break
                time.sleep(.05)
            assert 'result' in res,res.get('error')
            if (root/'ipc-test').exists():
                from agent_follower import serve
                assert 'result' in rpc('turn/start',threadId=tid,input=[dict(type='text',text='desktop original')])
                serve(root,tid,rpc)
                proc.stdin.close()
                proc.wait(timeout=5)
                return
            (root/'occupied').touch()
            for _ in range(2):
                while True:
                    msg=json.loads(proc.stdout.readline())
                    if msg.get('method')=='turn/completed':break
            turns=rpc('thread/read',threadId=tid,includeTurns=True)['result']['thread']['turns']
            assert len(turns)==3 and 'phone while idle' in json.dumps(turns[1]) and 'phone while busy' in json.dumps(turns[2])
            assert 'result' in rpc('turn/start',threadId=tid,input=[dict(type='text',text='desktop followup')])
            while True:
                msg=json.loads(proc.stdout.readline())
                if msg.get('method')=='turn/completed':break
            proc.stdin.close()
            proc.wait(timeout=5)
            (root/'done').touch()
    threading.Thread(target=desktop,daemon=True).start()
    subprocess.run([str(binary)],cwd=root,env=env,check=True,timeout=55)
    assert Model.count==6,Model.count
    assert json.loads(Model.payload).get("reasoning",{}).get("effort")
    assert b"test.txt" in Model.payload and b"input_image" in Model.payload
    Model.count=0
    new=root/'second'
    new.mkdir()
    local=new/'local'
    local.mkdir()
    env.update(CODEX_HOME=str(local),HOME=str(new))
    (local/'config.toml').write_text((home/'config.toml').read_text().replace(str(root),str(new)))
    sock=local/'app-server-control/app-server-control.sock'
    sock.parent.mkdir(mode=0o700)
    cli=next(x for x in [Path('/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex'),Path('/Applications/Codex.app/Contents/Resources/codex'),Path('codex')] if x.exists() or str(x)=='codex')
    proc=subprocess.Popen([cli,'app-server','--listen','unix://'+str(sock)],cwd=new,env=env,stderr=-3)
    try:
        for _ in range(100):
            if sock.exists():break
            time.sleep(.02)
        subprocess.run([str(binary),'--shared'],cwd=new,env=env,check=True,timeout=45)
    finally:
        proc.terminate()
        proc.wait(timeout=5)

    Model.count=0
    first_root=root
    root=first_root/'ipc'
    root.mkdir()
    local=root/'local'
    local.mkdir()
    env.update(CODEX_HOME=str(local),HOME=str(root))
    (local/'config.toml').write_text((home/'config.toml').read_text().replace(str(first_root),str(root)))
    (root/'ipc-test').touch()
    worker=threading.Thread(target=desktop,daemon=True)
    worker.start()
    subprocess.run([str(binary),'--ipc'],cwd=root,env=env,check=True,timeout=45)
    worker.join(timeout=6)
