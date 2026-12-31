"""Exercise read-only Canvas imports using only temporary synthetic records."""
from pathlib import Path
import os, tempfile, sqlite3, json, subprocess
with tempfile.TemporaryDirectory() as folder:
    base = Path(folder).resolve()
    db = base/'Cursor/User/globalStorage/state.vscdb'
    db.parent.mkdir(parents=True)
    with sqlite3.connect(db) as c:
        c.execute('create table cursorDiskKV (key text primary key, value blob)')
        for key, value in [('composerData:a',dict(composerId='a',fullConversationHeadersOnly=[dict(bubbleId='b')])),
                           ('composerData:z',dict(composerId='z',isArchived=True)),
                           ('bubbleId:a:b',dict(type=1,text='Cursor question'))]:
            c.execute('insert into cursorDiskKV values (?,?)',(key,json.dumps(value)))
    record = base/'Code/User/workspaceStorage/project/chatSessions/sample.json'
    record.parent.mkdir(parents=True)
    record.write_text(json.dumps(dict(requests=[dict(message=dict(text='Question'),response=[dict(value='Answer')])])))
    (record.parent/'ignored.json').symlink_to(record)
    (base/'sessions').mkdir()
    def event(role,text):
        return dict(type='event_msg',payload=dict(type='item_completed',item=dict(type=role,content=[dict(type='text',text=text)])))
    noise = dict(type='tool',data='x'*90000)
    (base/'sessions/rollout-test.jsonl').write_text(''.join(json.dumps(x)+'\n' for x in [
        event('UserMessage','first'), noise, event('AgentMessage','latest'), noise]))
    (base/'example.jsonl').write_text(''.join(json.dumps(x)+'\n' for x in [
        dict(cwd='/tmp',role='user',content='first'),noise,dict(role='assistant',content='latest'),noise]))
    sid='11111111-2222-3333-4444-555555555555'
    for source in ['antigravity','antigravity-cli']:
        log=base/'.gemini'/source/'brain'/sid/'.system_generated/logs/transcript.jsonl'
        log.parent.mkdir(parents=True)
        log.write_text(''.join(json.dumps(row)+'\n' for row in [
            dict(type='USER_INPUT',content='<USER_REQUEST>hello</USER_REQUEST><metadata>private</metadata>'),
            dict(type='TOOL',content='hidden'),
            dict(type='PLANNER_RESPONSE',step_index=3,content='partial'),
            dict(type='PLANNER_RESPONSE',step_index=3,content='## Answer\n|a|b|\n|---|---|\n|1|2|\ntoken=example999')]))
        (log.parents[3]/('2'+sid[1:])).symlink_to(log.parents[2])
    dbpath=base/'.gemini/antigravity/conversation_summaries.db'
    with sqlite3.connect(dbpath) as c:
        c.execute('create table conversation_summaries(conversation_id,title,preview,last_modified_time,workspace_uris,nesting_depth,killed)')
        c.execute("insert into conversation_summaries values(?, 'title','preview','2026-01-01','',0,0)",(sid,))
        c.execute("insert into conversation_summaries values('deleted','deleted','','2026-01-01','',0,1)")
    launcher=base/'Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh'
    launcher.parent.mkdir(parents=True)
    launcher.touch(mode=0o700)
    fixture = base/'Fixture.swift'
    source=Path('Mac/AgentHost.swift').read_text().replace('let home = fm.homeDirectoryForCurrentUser','let home = URL(fileURLWithPath:CommandLine.arguments[1])').replace('let home = FileManager.default.homeDirectoryForCurrentUser.path','let home = CommandLine.arguments[1]')
    fixture.write_text(source+'''
@main struct CheckImports {
  @MainActor static func main() {
    precondition(AgentHost.tool("dsh") != nil)
    let summary = LocalRecord.scan(all:true,imports:[]).filter{$0.source=="Antigravity"}
    precondition(summary.count == 1 && summary.first?.path == "")
    let authorized = LocalRecord.scan(all:true,imports:[],history:true,unscoped:true).filter{$0.source=="Antigravity"}
    precondition(authorized.count == 1 && authorized.first?.path.hasSuffix("transcript.jsonl") == true)
    print("PASS dsh discovery, opt-in history and hidden conversations")
    let base = URL(fileURLWithPath:CommandLine.arguments[1])
    let logs = LocalRecord.gravityFiles(home:base)
    precondition(logs.count == 1)
    let turns = LocalRecord.gravity(logs.values.first!)
    precondition(turns.count == 2 && turns.first?.text == "hello")
    precondition(turns.last?.text == "## Answer\\n|a|b|\\n|---|---|\\n|1|2|\\n[REDACTED]")
    print("PASS Antigravity local history, filtering, redaction and Markdown")
    let path = base.appendingPathComponent("sessions/rollout-test.jsonl").path
    precondition(DesktopTranscript.latest(path:path,id:"test") == "latest")
    precondition(DesktopTranscript.latest(path:path,id:"other") == nil)
    let history = LocalRecord.read(base.appendingPathComponent("example.jsonl"),"Claude Code")
    precondition(history?.title == "first" && history?.preview == "latest")
    let all = LocalRecord.editors(base)
    precondition(all.count == 2)
    for entry in all {
      let url = URL(fileURLWithPath:entry.path)
      if entry.source == "Cursor" {
        precondition(LocalRecord.cursor(url,id:"a").first?.rows.first?.text == "Cursor question")
      } else {
        let rows = LocalRecord.editor(url,entry.source,full:true)?.rows
        precondition(rows?.first?.text == "Question" && rows?.last?.text == "Answer")
      }
    }
    print("editor and Cursor imports OK")
  }
}
''')
    binary = base/'check'
    subprocess.run(['swiftc','Shared/Protocol.swift',*sorted(Path('Mac/Agmente').glob('*.swift')),fixture,'-o',binary],check=True)
    subprocess.run([binary,base],check=True,env=dict(os.environ,CODEX_HOME=str(base)))

# Run the Windows reader's exact query against a disposable SQLite fixture.
import re
source = (Path(__file__).resolve().parents[1]/'Windows/canvas_sources.go').read_text()
sql = re.search(r'const gravitySQL = "([^"]+)"', source)[1]
with sqlite3.connect(':memory:') as c:
    c.execute('create table conversation_summaries(conversation_id,title,preview,last_modified_time,nesting_depth,killed)')
    c.executemany('insert into conversation_summaries values(?,?,?,?,?,?)',
        [(str(i),'A'*95,'文'*350,'2026-01-01',0,0) for i in range(90)] +
        [('skip','nested','','2026-01-02',1,0),('skip','deleted','','2026-01-03',0,1)])
    rows = c.execute(sql).fetchall()
    assert len(rows)==80 and all(i!='skip' and len(t)==80 and len(v)==320 for i,t,v,_ in rows)
print('PASS Windows Antigravity summary query')
