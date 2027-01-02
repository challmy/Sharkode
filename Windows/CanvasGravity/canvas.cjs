// Run only as an explicitly installed global Antigravity sidecar. No network listener.
const fs = require('node:fs'), path = require('node:path'), os = require('node:os')
const {execFile} = require('node:child_process')
const dir = path.join(os.homedir(), '.gemini', 'config', 'sidecars', 'sharkode-canvas')
const queue = path.join(dir, 'inbox')
const exe = process.env.ANTIGRAVITY_AGENTAPI_EXE
if (!exe || !path.isAbsolute(exe) || !process.env.ANTIGRAVITY_LS_ADDRESS || !process.env.ANTIGRAVITY_CSRF_TOKEN)
  throw Error('请由 Antigravity 启动此组件')
fs.mkdirSync(queue,{recursive:true,mode:0o700})
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i
function dispatch(name) {
  if (!name.endsWith('.request') || !uuid.test(name.slice(0,-8))) return
  const input=path.join(queue,name), result=input.slice(0,-8)+'.result'
  let q
  try {
    const st=fs.lstatSync(input)
    if (!st.isFile() || st.size>90000 || Math.abs(Date.now()-st.mtimeMs)>3000) return
    q=JSON.parse(fs.readFileSync(input))
    fs.unlinkSync(input) // claim before invoking agentapi, never replay after a restart
  } catch { return }
  if (typeof q.session!=='string' || !uuid.test(q.session) || typeof q.text!=='string' ||
      !q.text.trim() || q.text.includes('\0') || Buffer.byteLength(q.text)>12000) return
  execFile(exe,['agentapi','send-message','--as-user',q.session,q.text],
    {windowsHide:true,timeout:8000,maxBuffer:1024*1024},(err,out)=>{
      let status='unknown'
      try {
        const r=JSON.parse(out)
        if (r.error) status='rejected'
        else if (!err && r.response && typeof r.response==='object') status='accepted'
      } catch {}
      try { fs.writeFileSync(result,status,{flag:'wx',mode:0o600}) } catch {}
    })
}
function sweep() {
  for (const name of fs.readdirSync(queue)) {
    if (!uuid.test(name.split('.')[0]) || !/\.(request|result)$/.test(name)) continue
    try {
      if (Date.now()-fs.lstatSync(path.join(queue,name)).mtimeMs>30000) fs.unlinkSync(path.join(queue,name))
      else dispatch(name)
    } catch {}
  }
  fs.writeFileSync(path.join(queue,'ready'),'1',{mode:0o600})
}
fs.watch(queue,(_,name)=>{ if (name) dispatch(name) })
sweep()
setInterval(sweep,2000)
