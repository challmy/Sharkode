"""Use the actual locally installed Claude CLI against loopback and an isolated ACP fixture."""
import json, os, subprocess, tempfile, threading
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Model(BaseHTTPRequestHandler):
    received_image=False
    def do_POST(self):
        request=self.rfile.read(int(self.headers.get("Content-length",0)))
        if b"image/png" in request and b"sonnet" in request: Model.received_image=True
        usage=dict(input_tokens=8,output_tokens=2)
        msg=dict(type="message",id="msg_fixture",role="assistant",model="claude-sonnet-4-6",content=[],stop_reason=None,usage=usage)
        self.send_response(200)
        self.send_header("Content-Type","text/event-stream")
        self.end_headers()
        def event(kind,**obj):
            self.wfile.write(("event: "+kind+"\ndata: "+json.dumps(dict(type=kind,**obj))+"\n\n").encode())
        event("message_start",message=msg)
        if b"sharkode_write_fixture" in request and b"tool_result" not in request.split(b'"messages":')[-1].split(b'"tools":')[0]:
            event("content_block_start",index=0,content_block=dict(type="tool_use",id="toolu_fixture",name="Write",input={}))
            event("content_block_delta",index=0,delta=dict(type="input_json_delta",partial_json=json.dumps(dict(file_path=str(root/"local-only.txt"),content="ok"))))
            event("content_block_stop",index=0)
            event("message_delta",delta=dict(stop_reason="tool_use",stop_sequence=None),usage=usage)
            event("message_stop")
            return
        event("content_block_start",index=0,content_block=dict(type="text",text=""))
        event("content_block_delta",index=0,delta=dict(type="text_delta",text="fixture reply"))
        event("content_block_stop",index=0)
        event("message_delta",delta=dict(stop_reason="end_turn",stop_sequence=None),usage=usage)
        event("message_stop")
    def log_message(self,*args): pass

with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp).resolve()
    binary=root/'chat'
    subprocess.run(['swiftc','Shared/Protocol.swift',*sorted(Path('Mac/Agmente').glob('*.swift')),'Mac/AgentHost.swift','Tests/agent_library.swift','-o',binary],check=True)
    server=ThreadingHTTPServer(('127.0.0.1',0),Model)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    acp=root/"adapter"
    acp.write_text("""#!/usr/bin/env python3
import sys,json,os
def emit(**kw): print(json.dumps(dict(jsonrpc="2.0",**kw)),flush=True)
def chunk(text):emit(method='session/update',params=dict(sessionId='a',update=dict(sessionUpdate='agent_message_chunk',content=dict(type='text',text=text))))
for line in sys.stdin:
 q=json.loads(line)
 m=q.get('method')
 if m=='initialize':res=dict(protocolVersion=1,agentCapabilities=dict(loadSession=True))
 elif m=='session/list':res=dict(sessions=[dict(sessionId='a',cwd=os.getcwd(),title='fixture')])
 elif m=='session/load':chunk("history");res={}
 elif m=='session/prompt':
  pending=q['id']
  emit(id='ask',method='session/request_permission',params=dict(sessionId='a',options=[dict(kind='allow_once',optionId='once')],toolCall=dict(title='fixture')))
  continue
 elif q['id']=='ask':
  assert q['result']['outcome']['optionId']=='once'
  chunk("fixture reply")
  emit(id=pending,result=dict(stopReason='end_turn'))
  continue
 else:res={}
 emit(id=q['id'],result=res)
""")
    acp.chmod(0o700)
    home=root/'local'
    home.mkdir()
    (home/'claude').mkdir()
    env=dict(CODEX_HOME=str(home),CLAUDE_CONFIG_DIR=str(home/'claude'),HOME=str(root),PATH=os.environ['PATH'],TMPDIR=tmp,
             ANTHROPIC_BASE_URL=f"http://127.0.0.1:{server.server_port}",ANTHROPIC_API_KEY="local-fixture",
             CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",DISABLE_AUTOUPDATER="1")
    subprocess.run([binary],env=env,cwd=root,check=True,timeout=70)
    assert Model.received_image
