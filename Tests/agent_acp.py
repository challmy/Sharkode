"""Offline ACP smoke. Optional official CLI arguments use a temporary home and localhost model."""
import os, tempfile, subprocess, sys, threading, json
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class Model(BaseHTTPRequestHandler):
    count=0
    def do_POST(self):
        body=self.rfile.read(int(self.headers["Content-Length"]))
        Model.count+=1
        self.send_response(200)
        self.send_header("Content-Type","text/event-stream")
        self.end_headers()
        def event(kind,**obj):
            self.wfile.write(('event: '+kind+'\ndata: '+json.dumps(dict(type=kind,**obj))+'\n\n').encode())
        usage=dict(input_tokens=12,output_tokens=4)
        event("message_start",message=dict(type="message",id="msg_fixture",role="assistant",model="deepseek-v4-flash",content=[],stop_reason=None,usage=usage))
        event("content_block_start",index=0,content_block=dict(type="text",text=""))
        event("content_block_delta",index=0,delta=dict(type="text_delta",text="fixture reply"))
        event("content_block_stop",index=0)
        event("message_delta",delta=dict(stop_reason="end_turn",stop_sequence=None),usage=usage)
        event("message_stop")
    def log_message(self,*args): pass
with tempfile.TemporaryDirectory() as tmp:
    base=Path(tmp).resolve()
    binary=base/'check'
    subprocess.run(['swiftc','Shared/Protocol.swift',*sorted(Path('Mac/Agmente').glob('*.swift')),'Mac/AgentHost.swift','Tests/agent_acp.swift','-o',binary],check=True)
    server=ThreadingHTTPServer(('127.0.0.1',0),Model)
    threading.Thread(target=server.serve_forever,daemon=True).start()
    def run(folder,paths,real):
        folder.mkdir()
        env=dict(HOME=str(folder),TMPDIR=str(folder),DSH_HOME=str(folder/'.dsh'),CODEX_HOME=str(folder/'codex'),CLAUDE_CONFIG_DIR=str(folder/'claude'),
                 PATH=os.environ['PATH'],CANVAS_LIVE_CLI=str(int(real)),DEEPSEEK_BASE_URL=f'http://127.0.0.1:{server.server_port}',DEEPSEEK_API_KEY='local-fixture')
        subprocess.run([binary,*paths],env=env,cwd=folder,check=True,timeout=65)
    tools=[]
    for tool in ('dsh','agy','opencode'):
        path=base/tool
        path.write_text('''#!/usr/bin/env python3
import json,sys,os
tool=os.path.basename(sys.argv[0])
assert sys.argv[1:]==dict(dsh=['--profile','acp'],agy=['acp','--process-per-session'],opencode=['acp'])[tool]
def emit(**kw):print(json.dumps(dict(jsonrpc='2.0',**kw)),flush=True)
def chunk(text):emit(method='session/update',params=dict(sessionId='00000000-0000-4000-8000-000000000123',update=dict(sessionUpdate='agent_message_chunk',content=dict(type='text',text=text))))
model='one'
level='high'
def config():
 return dict(configOptions=[dict(id='model',category='model',type='select',currentValue=model,options=[dict(group='a',options=[dict(name=k,value=k) for k in ('one','two')])]),dict(id='reasoning_effort',category='thought_level',type='select',currentValue=level,options=[dict(value='low'),dict(value='high')])])
for line in sys.stdin:
 q=json.loads(line);m=q['method'];p=q['params']
 if m=='initialize':
  caps=dict(sessionCapabilities=dict(list={}))
  if tool=='dsh':caps['sessionCapabilities']['resume']={}
  if tool=='agy':caps.update(loadSession=True,promptCapabilities=dict(image=True))
  res=dict(protocolVersion=1,agentCapabilities=caps)
 elif m=='session/list':res=dict(sessions=[dict(sessionId='00000000-0000-4000-8000-000000000123',cwd=os.getcwd(),title='test',updatedAt='2026-11-20T10:10:10.123Z')] if tool!='dsh' or os.path.exists('created') else [])
 elif m=='session/new':
  open('created','w').close()
  res=dict(sessionId='00000000-0000-4000-8000-000000000123',**config())
 elif m=='session/resume':assert tool=='dsh';res=config()
 elif m=='session/load':assert tool=='agy';chunk('loaded');res={}
 elif m=='session/set_config_option':
  if p['configId']=='model':model=p['value']
  else:level=p['value']
  res=config()
 elif m=='session/prompt':
  assert p['sessionId']=='00000000-0000-4000-8000-000000000123'
  if tool=='agy':
   assert p['prompt'][1]==dict(type='image',mimeType='image/png',data='AQID')
   chunk('image received')
  else:
   if p['prompt'][0]['text']=='fixture':assert (level,model)==('low','two')
   open('count','a').write('1')
   import time
   time.sleep(.12);chunk('fixture ');time.sleep(.12);chunk('reply')
  res=dict(stopReason='end_turn')
 else:raise AssertionError(m)
 emit(id=q['id'],result=res)
''')
        path.chmod(0o700)
        tools.append(path)
    broken=base/'dsh-acp'
    broken.write_text('#!/bin/sh\necho attempted >> attempts\nexit 1\n')
    broken.chmod(0o700)
    run(base/'fixtures',[broken,*tools],False)
    assert (base/'fixtures/attempts').exists()
    assert (base/'fixtures/count').read_text()=='11'
    if len(sys.argv)==3:
        run(base/'official',[Path(n).absolute() for n in sys.argv[1:]],True)
        assert Model.count>=2
        if os.getenv("CANVAS_TEST_GO"):
            check=base/'windows.test'
            subprocess.run(['go','test','-c','-o',check],cwd='Windows',check=True)
            folder=base/'official'
            env=dict(HOME=str(folder),TMPDIR=str(folder),DSH_HOME=str(folder/'.dsh'),PATH=os.environ['PATH'],
                     SHARK_TEST_DSH=str(Path(sys.argv[1]).absolute()),DEEPSEEK_BASE_URL=f'http://127.0.0.1:{server.server_port}',DEEPSEEK_API_KEY='local-fixture')
            subprocess.run([check,'-test.run=^TestCanvasOfficialDSH$','-test.v'],env=env,cwd=folder,check=True,timeout=40)
            assert Model.count>=3
