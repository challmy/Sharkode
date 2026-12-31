"""Exercise the packaged Canvas UI against a deterministic, local HostClient stand-in."""
import sys,zipfile,base64, pathlib, shutil, subprocess, tempfile
root=pathlib.Path(__file__).resolve().parents[1]
chrome=shutil.which('chromium') or '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
mock="""<meta charset=utf-8><script>
let removed=[],sent=0,post=null,stub={title:'项目 A',key:'1'.repeat(32),id:'x',provider:'Codex',preview:'**最后一条**',phase:'idle'};
window.Shark={forget(id){removed.push(id)},messageID:()=>"mock-id",target:()=>'',watched:()=>'[]',vibrate(){},record(){},rpc(id,raw){
const q=JSON.parse(raw);let data={threads:[stub],thread:stub,lines:[{role:'assistant',id:'2',text:'**重点** <img src=x>'}],receipt:'accepted'};
if(q.op==='send'){sent++;post=q;if(q.thread!=='x'||sent===1&&q.text!=='测试')throw Error('wrong destination')}
if(q.op==='watch')data={completed:true};
queueMicrotask(()=>reply(id,data,null))
}};
const storage=new Map();
Shark.saveDraft=(thread,text,request,ticket)=>{
 storage.set(thread,{text,request});
 if(ticket)queueMicrotask(()=>reply(ticket,true,null))
};
Shark.readDraft=(thread,stamp)=>{
 const {text='',request=''}=storage.get(thread)||{};
 queueMicrotask(()=>restoreDraft(stamp,text,request))
};
</script>"""
test="""<script>
setTimeout(async()=>{
let ok=(x)=>{if(!x)throw Error('assertion')};
try{
for(const provider of ['Antigravity IDE','Google Antigravity','Antigravity 桌面','Antigravity ACP','Anti Gravity'])ok(groupName({provider})==='Antigravity');
ok(groupName({provider:'DeepSeek-Harness'})==='DeepSeek Harness');
ok(feed.querySelector('p').textContent==='最后一条');
feed.querySelector('button').click();await new Promise(r=>setTimeout(r,30));
ok(feed.querySelector('b').textContent==='重点'&&!feed.querySelector('img'));
ok(getComputedStyle(feed.querySelector('.assistant')).backgroundImage!=='none');
{
 const dest={...stub,id:'dest',title:'目标'}, saved=rpc, oldRooms=rooms;
 rooms=[stub,dest,{...dest,id:'ro',access:'只读',title:'禁止发送'}];
 let sentText=[],busy=false;
 rpc=async(op,args)=>{if(op==='read')return {thread:{...dest,phase:busy?'running':'idle'}};
 sentText.push(args);return {receipt:'accepted'}};
 for(const occupied of [true,false]){
  busy=occupied;feed.querySelector('.forward-link').click();
  const area=panel.querySelector('textarea');area.setSelectionRange(2,4);
  panel.querySelector('button').click();
  ok(!panel.textContent.includes('禁止发送'));
  [...panel.querySelectorAll('button')].find(b=>b.textContent.includes('目标')).click();
  const confirm=panel.querySelector('button');confirm.click();confirm.click();
  await new Promise(r=>setTimeout(r,10));closeSheet();
  ok(sentText.length===(busy?0:1))
 }
 ok(sentText[0].text==='重点'&&sentText[0].thread==='dest'&&!sentText[0].fileIDs&&room.id==='x');
 const prevProjects=projects,prevProviders=providers;
 projects=[{id:'work',name:'工程'}];providers=['Codex'];
 const calls=[];
 rpc=async(op,args)=>{calls.push([op,args]);return {thread:dest,receipt:'accepted'}};
 forwardSelection('前文🦈后文');const field=panel.querySelector('textarea');field.setSelectionRange(2,4);
 for(let step=0;step<4;step++)panel.querySelector('button').click();
 await new Promise(r=>setTimeout(r,10));closeSheet();
 ok(calls.map(c=>c[0]).join(',')==='create,read,send'&&calls[0][1].workspace==='work'&&calls[2][1].text==='🦈');
 projects=prevProjects;providers=prevProviders;
 rooms=oldRooms;rpc=saved
}
let original=feed.querySelector('.assistant'),bold=original.querySelector('b');
lines.push({role:'assistant',id:'stream',text:'partial'});paint(false);
for(let i=0;i<100;i++){lines[1].text+='x';paint(false)}
ok(original===feed.querySelector('.assistant')&&bold===original.querySelector('b')&&feed.querySelectorAll('.assistant').length===2);
lines.unshift({role:'user',id:'early',text:'first'});paint(true);ok(feed.firstChild.dataset.id==='early'&&original===feed.children[1]);
lines=[{id:'stale' ,role:'user',text:'old'}];let originalRPC=rpc;
rpc=async()=>({thread:stub,more:true,lines:[{id:'new',role:'assistant',text:'recovered'}]});
await read();ok(lines.length===1&&lines[0].id==='new'&&more);
rpc=async()=>({thread:{...stub,id:'wrong'},lines:[{id:'bad',text:'other'}]});
await read();ok(room.id==='x'&&lines[0].id==='new');
let resolveStale;rpc=()=>new Promise(resolve=>resolveStale=resolve);
let delayed=read();sleepCanvas();ok(sleeping&&!loading);
let wakeReads=0;
rpc=async(op,params)=>{wakeReads++;ok(op==='read'&&!params.eventCursor);return {thread:stub,lines:[],question:{id:'resume',title:'approve'}}};
wakeCanvas();await Promise.resolve();ok(question?.id==='resume'&&wakeReads===1);
resolveStale({thread:stub,lines:[],question:{id:'expired'}});await delayed;
ok(question?.id==='resume'&&wakeReads===1);question=null;
Shark.linePosition=text=>JSON.stringify({count:new TextEncoder().encode(text).length,digest:'mock'});
rpc=async(op,q)=>({thread:stub,partialLine:!q.offsets.long,lines:[{id:'long',role:'assistant',...(q.offsets.long?{text:'结尾',offset:7}:{text:'测🙂'})}]});
await read();ok(lines.at(-1).text==='测🙂结尾');
room.canSearch=true;
let resolveOld;
rpc=async(op,p)=>{
 ok(op==='read'&&p.timeline);
 if(p.searchText==='old')return new Promise(done=>resolveOld=done);
 if(!p.searchText)return {cursor:'questions',lines:[{id:'query',role:'user',text:'问题'}]};
 return {cursor:'matches',lines:[{id:'long',role:'assistant',text:'新结果'}]}
};
await timeline();ok(panel.textContent.includes('问题'));
const searchField=panel.querySelector('input');searchField.value='old';searchField.oninput();
await new Promise(done=>setTimeout(done,320));searchField.value='新';searchField.oninput();
await new Promise(done=>setTimeout(done,320));
resolveOld({cursor:'matches',lines:[{id:'late',role:'assistant',text:'旧答案'}]});await Promise.resolve();
ok(panel.textContent.includes('助手 · 新结果')&&!panel.textContent.includes('旧答案'));
panel.querySelector('button').click();ok(shade.hidden);
rpc=originalRPC;
stub.phase='running';await read();ok(!el('working').hidden);
stub.phase='turn_finished';await read();ok(el('working').hidden);
compose(true);
{
 const saved=rpc,previous=rooms,entry=el('entry'),dest={...stub,id:'other',title:'目标'};
 rooms=[stub,dest];let calls=[];
 rpc=async(op,args)=>{calls.push([op,args]);if(op==='send')throw 'lost';return {thread:dest,receipt:'accepted'}};
 entry.value='前文选中后文';entry.oninput();entry.setSelectionRange(2,4);entry.dispatchEvent(new Event('select'));
 [...dock.querySelectorAll('button')].find(b=>b.textContent==='转发').click();
 [...panel.querySelectorAll('button')].find(b=>b.textContent.includes('目标')).click();
 panel.querySelector('button').click();await new Promise(r=>setTimeout(r,620));
 ok(calls.map(c=>c[0]).join(',')==='read,send,receipt'&&calls[1][1].id===calls[2][1].id&&calls[1][1].text==='选中'&&draft===entry.value&&panel.textContent.includes('已发送'));
 closeSheet();rpc=saved;rooms=previous
}
el('entry').value='测试';el('entry').oninput();el('entry').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',shiftKey:true}));ok(sent===0);
el('entry').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',isComposing:true}));ok(sent===0);
el('entry').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter'}));await send();
await new Promise(r=>setTimeout(r,10));ok(sent===1&&draft==='');
pickedFile('stale',{id:'wrong',name:'file',local:true});ok(selectedFiles.length===0&&removed.includes('wrong'));
pickedFile('x',{id:'local',name:'photo.jpg',local:true});ok(el('tray').children.length===1);
el('tray').querySelector('button').click();ok(selectedFiles.length===0&&removed.includes('local'));
pickedFile('x',{id:'local2',name:'file.pdf',local:true});selectedFiles.push({id:'remote',name:'work.txt'});await send();
ok(sent===2&&post.fileIDs[0]==='local2'&&post.macIDs[0]==='remote'&&!selectedFiles.length);
let richFixture=document.createElement('div');rich(richFixture,['|a|b|','|---|---|','|c|d|','```','<b>x</b>','```'].join(String.fromCharCode(10)));
ok(richFixture.querySelectorAll('td').length===2&&richFixture.querySelector('pre').textContent==='<b>x</b>');
richFixture.replaceChildren();
rich(richFixture,['## **标题**','1. 一','   - ~~内容~~','','|列|值|','|:---|---:|','|a'+String.fromCharCode(92)+'|b|*内容*|','','~~~js','**原文**','~~~','![图](https://example.org/) <iframe>'].join(String.fromCharCode(10)));
ok(richFixture.querySelector('h2 b')&&richFixture.querySelector('ol ul s')&&richFixture.querySelector('td').textContent==='a|b'&&richFixture.querySelector('td em')&&!richFixture.querySelector('img,iframe')&&richFixture.querySelector('pre').textContent==='**原文**');
compose(true);el('entry').value='软键盘' ;el('entry').oninput();
el('entry').dispatchEvent(new InputEvent('beforeinput',{inputType:'insertParagraph',cancelable:true}));await new Promise(r=>setTimeout(r,10));ok(sent===3&&post.text==='软键盘');
{
 // Windows rejects before dispatch, then confirms the rejection for the original ID.
 const bridge=Shark.rpc,calls=[],quota='Core 和 Canvas 共用的发送次数已用完，请在设置中查看会员与次数。';
 Shark.rpc=(ticket,raw)=>{
  const q=JSON.parse(raw);
  if(q.op!=='send'&&q.op!=='receipt')return bridge(ticket,raw);
  calls.push(q);
  queueMicrotask(()=>q.op==='send'?reply(ticket,null,quota):reply(ticket,{receipt:'rejected'},null))
 };
 compose(true);el('entry').value='稍后发送';el('entry').oninput();await send();
 const [post,lookup]=calls,entry=el('entry'),saved=storage.get(stub.id);
 ok(calls.length===2&&post.op==='send'&&post.thread===stub.id&&post.text==='稍后发送');
 ok(lookup.op==='receipt'&&post.id&&lookup.id===post.id&&lookup.thread===post.thread);
 ok(el('note').textContent===quota&&saved.text==='稍后发送'&&!saved.request);
 ok(entry?.value===saved.text&&!entry.readOnly&&!entry.disabled&&!el('send').disabled);
 entry.value+='。';entry.oninput();ok(draft==='稍后发送。'&&calls.length===2);
 Shark.rpc=bridge
}
{
 const saved=rpc,save=Shark.saveDraft,messageID=Shark.messageID,ids=[],queries=[];
 let sequence=0,status='lost',release;
 Shark.messageID=()=>'request-'+(++sequence);
 rpc=async(op,q)=>{
  if(op==='send'){
   ids.push(q.id);
   if(status==='upload')return {receipt:'rejected',reason:'已停止上传'};
   throw '发送回复丢失'
  }
  if(op==='receipt'){
   queries.push(q.id);
   if(status==='lost')throw '回执丢失';
   if(status==='delayed')return new Promise(done=>release=done);
   return {receipt:status}
  }
  if(op==='read'&&room.id==='other')return {thread:room,lines:[]};
  return saved(op,q)
 };
 const tick=()=>new Promise(done=>setTimeout(done,10));
 draft='只发送一次';compose(true);
 await send();await send();
 ok(ids.length===1&&queries.length===1&&queries[0]===ids[0]&&!canSend()&&draft==='只发送一次');
 ok(storage.get('x').request===ids[0]&&storage.get('x').text===draft);
 status='unknown';sleepCanvas();wakeCanvas();await tick();
 ok(!canSend()&&queries.length===2&&queries[1]===ids[0]);
 // Simulate a fresh WebView with only the saved draft available.
 backCanvas();drafts.clear();status='pending';enter(stub);
 ok(!canSend()&&!el('entry'));await tick();await send();
 ok(draft==='只发送一次'&&!canSend()&&ids.length===1&&queries[2]===ids[0]);
 status='accepted';dock.querySelector('[aria-label="查询回执"]').click();await tick();
 ok(queries[3]===ids[0]&&ids.length===1&&!draft&&!storage.get('x').request);
 // A definite rejection keeps the original attachments and lets the user retry.
 pickedFile('x',{id:'img',local:true,name:'图.png'});status='lost';await send();
 ok(storage.get('x').request===ids[1]&&!canSend()&&selectedFiles.length===1);
 status='rejected';await checkReceipt();
 ok(canSend()&&selectedFiles.length===1&&!storage.get('x').request);
 // A failed durable save must never reach the host. Upload rejection can be retried.
 Shark.saveDraft=(t,text,id,ticket)=>ticket?reply(ticket,null,'保存失败'):save(t,text,id,ticket);
 await send();ok(ids.length===2&&canSend());Shark.saveDraft=save;
 status='upload';await send();ok(ids.length===3&&canSend()&&el('note').textContent==='已停止上传');
 status='accepted';await send();ok(ids.length===4&&!selectedFiles.length&&!canSend());
 // A late receipt must not clear another thread. Resolving by hand is never a send.
 status='lost';draft='核对队列';await send();status='delayed';const delayed=checkReceipt();
 backCanvas();enter({...stub,id:'other'});await tick();draft='另一个会话';
 release({receipt:'accepted'});await delayed;
 ok(draft==='另一个会话'&&canSend()&&storage.get('x').request===ids[4]);
 backCanvas();status='unknown';enter(stub);await tick();
 ok(!canSend()&&draft==='核对队列');
 dock.querySelector('[aria-label="手动核对"]').click();
 panel.querySelector('[aria-label="确认未送达，恢复编辑"]').click();
 ok(canSend()&&draft==='核对队列'&&ids.length===5&&!storage.get('x').request);
 rpc=saved;Shark.messageID=messageID
}
await reminders(room);ok(panel.textContent.includes('等待审批'));closeSheet();backCanvas();ok(!room&&feed.querySelector('.card'));
rooms=[{...stub,provider:undefined},{...stub,id:'live',liveID:'desktop',provider:'ChatGPT'},{...stub,id:'claude',provider:'Claude Code'}];
fan.click();ok(choices.children.length===3);
let codex=choices.querySelector('[aria-label^="Codex"]');ok(codex.querySelector('img')&&codex.textContent==='2');
codex.click();ok(filter==='Codex'&&feed.querySelectorAll('.card').length===2);
rooms=[stub,{...stub,id:'a',phase:'approval'},{...stub,id:'b',phase:'running'}];cards();
ok(feed.querySelectorAll('.hero').length===2&&feed.querySelectorAll('.compact').length===1);
for(let [w,h] of [[320,568],[393,850],[850,393],[700,920]])for(let x of [36,w/2,w-36])for(let y of [110,h/2,h-46])for(let count=1;count<=12;count++){
 let points=layoutOptions(count,x,y,w,h);
 ok(!points.length||points.length===count);
 points.forEach((a,i)=>{ok(a.x>=44&&a.x<=w-44&&a.y>=108&&a.y<=h-112);for(let b of points.slice(i+1))ok(Math.hypot(a.x-b.x,a.y-b.y)>67)})
}
enter(stub);await new Promise(r=>setTimeout(r,20));
ok(el('threads').children.length===3);
ok(matchMedia('(min-width:740px)').matches===(el('rail').offsetWidth>0));
if(el('rail').offsetWidth)ok(head.getBoundingClientRect().left>=el('rail').offsetWidth);
draft='切换前';selectedFiles=[{}];el('threads').children[1].click();ok(room.id==='x');
selectedFiles=[];el('threads').children[1].click();ok(room.id==='a'&&drafts.get('x').text==='切换前');
question={id:'qa',title:'请求',detail:'测试'};decision();ok(panel.classList.contains('decision'));
closeSheet();backCanvas();providers=['Antigravity 桌面'];projects=[];create();
ok(panel.querySelector('button').textContent.includes('独立文字'));
document.title='PASS';
}catch(e){document.title='FAIL '+e.stack}
},80)
</script>"""
with tempfile.TemporaryDirectory() as tmp:
    path=pathlib.Path(tmp)/'qa.html'
    html='<script>'+(root/'ThirdParty/markdown-it/markdown-it.umd.min.js').read_text()+'\n</script>'+(root/'Android/assets/canvas.html').read_text()
    html=html.replace('/*ICONS*/{}','{"codex":"AA==","all":"AA=="}')
    if len(sys.argv)>1:
        with zipfile.ZipFile(sys.argv[1]) as z:
            html=z.read('assets/canvas.html').decode()
            assert '/*ICONS*/' not in html and 'mountDither' in html
    path.write_text(mock+html.replace('__MARK__',base64.b64encode((root/'Web/media/wordmark.png').read_bytes()).decode())+test)
    for width in (360,740,1100):
        out=subprocess.check_output([chrome,'--window-size='+str(width)+',830','--headless','--no-first-run','--disable-background-networking','--user-data-dir='+tmp+'/profile','--virtual-time-budget=3000','--dump-dom',path.as_uri()],stderr=subprocess.DEVNULL,timeout=30).decode()
        assert '<title>PASS</title>' in out,out[out.find('<title>'):out.find('<title>')+350]
    print('PASS Canvas list, safe rich text, send once, receipt recovery, reminders, back and filters, attachments, groups and 432 fan layouts')
