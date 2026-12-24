// Run with Playwright installed: node Tests/CanvasSelection.cjs [canvas.html extracted from APK]
// No network or real account. The Android selection menu calls sendSelection().
const {chromium}=require('playwright'),fs=require('fs'),assert=require('node:assert/strict')
async function main(){
 const browser=await chromium.launch({executablePath:process.env.CHROME})
 try{
  for(const width of [360,412]){
   const page=await browser.newPage({viewport:{width,height:790},reducedMotion:'reduce',isMobile:true,hasTouch:true})
   page.setDefaultTimeout(3500)
   const errors=[]
   page.on('pageerror',e=>errors.push(String(e)))
   await page.route('**/*',route=>route.abort())
   await page.evaluate(()=>{
    const source={id:'origin',key:'origin',title:'出行计划',workspace:'weekend',project:'旅行',phase:'idle'}
    const other={...source,id:'other',title:'海报设计',updated:1750000000}
    window.demo={requests:[],pending:'',state:'accepted',serial:0}
    window.Shark={
     target:()=>'',watched:()=>'[]',messageID:()=>String(++demo.serial),
     pendingSelection:()=>demo.pending,
     resolveSelection:id=>{if(id!==demo.pending)return false;demo.pending='';return true},
     rpc:(key,raw)=>{
      const q=JSON.parse(raw)
      demo.requests.push(q)
      let result={}
      if(q.op==='list')result={supportsDispatch:true,computer:'示例 Mac',providers:['Codex'],
       threads:[source,other,{...other,title:'进行中',id:'busy',phase:'running'}],
       workspaces:[{id:'weekend',name:'旅行'}]}
      if(q.op==='read')result={thread:source,lines:[]}
      if(q.op==='dispatch'){
       demo.pending=q.id
       if(demo.state==='lost')return reply(key,null,'断线')
       result={receipt:demo.state}
      }
      if(q.op==='receipt')result={receipt:demo.state==='lost'?'unknown':demo.state}
      setTimeout(()=>reply(key,result,null),0)
     }
    }
   })
   await page.setContent(fs.readFileSync(process.argv[2]||'Android/assets/canvas.html','utf8'))
   await page.waitForFunction(()=>rooms.length>0)
   await page.evaluate(()=>{
    enter(rooms[0]);compose(true)
    selectedFiles=[{name:'草图.png',local:true,id:'phone'},{name:'资料.pdf',id:'mac'}];paintTray()
   })
   const piece='制作一张周末海报 🦈\n保留原文',text='未选内容 '+piece+' 其他内容'
   await page.fill('#entry',text)
   const choose=()=>page.evaluate(piece=>{
    const field=el('entry'),start=field.value.indexOf(piece)
    field.focus();field.setSelectionRange(start,start+piece.length)
    return sendSelection()
   },piece)
   const click=name=>page.locator('#panel').getByRole('button',{name,exact:true}).click()
   const requests=()=>page.evaluate(()=>demo.requests.filter(q=>!['read','list','watch'].includes(q.op)))
   const unchanged=async()=>{
    assert.equal(await page.inputValue('#entry'),text)
    assert.deepEqual(await page.evaluate(()=>[room.id,draft,...selectedFiles.map(f=>f.id)]),['origin',text,'phone','mac'])
   }
   await choose();await click('Codex');await click('新建对话');await click('旅行')
   assert.equal(await page.textContent('.selectionPreview'),piece)
   await click('取消');assert.deepEqual(await requests(),[]);await unchanged()
   await choose();await click('Codex');await click('继续历史对话')
   assert.equal(await page.locator('#panel [aria-label="出行计划"]').count(),0)
   assert(await page.locator('#panel [aria-label="进行中"]').isDisabled())
   await click('海报设计')
   await page.waitForFunction(()=>panel.offsetHeight > innerHeight*.8)
   if(process.env.EVIDENCE)await page.screenshot({path:process.env.EVIDENCE+'/confirm-'+width+'.png'})
   await page.evaluate(()=>{demo.state='lost'})
   await click('确认发送');await click('重新查询回执')
   await page.waitForSelector('#panel [aria-label="重新查询回执"]')
   await page.evaluate(()=>{backCanvas();demo.state='accepted'})
   await choose()
   const sent=await requests()
   assert.deepEqual(sent.map(q=>q.op),['dispatch','receipt','receipt','receipt'])
   assert.deepEqual(sent[0],{op:'dispatch',thread:'other',id:'1',provider:'Codex',workspace:'weekend',text:piece})
   assert(sent.slice(1).every(q=>q.id==='1'&&q.thread===''&&!q.text))
   assert(!(await page.evaluate(()=>demo.pending)))
   await unchanged()
   await choose();await click('Codex');await click('新建对话');await click('旅行')
   await page.evaluate(()=>{const b=panel.querySelector('[aria-label="确认发送"]');b.click();b.click()})
   await page.waitForFunction(()=>shade.hidden)
   assert.deepEqual((await requests()).slice(4),[{...sent[0],id:'2',thread:''}])
   await unchanged();assert.deepEqual(errors,[])
   console.log('PASS',width,'cancel, preview, busy, lost reply, lookup, double confirm, draft and files')
   await page.close()
  }
 }finally{await browser.close()}
}
main().catch(e=>{console.error(e);process.exitCode=1})
