const panel = document.querySelector("main");
// Preserve the selected group after settings forms redirect or the host refreshes.
const tabs = document.querySelectorAll('.segments input[name="tab"]');
function showSettings(route) {
  const settings=document.querySelector(".preferences");
  if(!settings)return;
  const canvas=route==="canvas" && !!settings.querySelector(".canvas form");
  settings.toggleAttribute("data-canvas",canvas);
  const group=["voice","sky","canvas"].includes(route)?"connection":route;
  for(const tab of tabs)if(tab.value===group)tab.checked=true;
  if(route==="voice" && document.getElementById("pilot-setup"))document.getElementById("pilot-setup").open=true;
}
function routeSettings(route){
  history.replaceState(null,"","#"+route);
  showSettings(route);
  window.scrollTo(0,0);
}
showSettings(location.hash.slice(1));
for(const tab of tabs)tab.addEventListener("click",()=>routeSettings(tab.value));
document.addEventListener("click",e=>{
  const link=e.target.closest("button[data-route]");
  if(link)routeSettings(link.dataset.route);
});
window.openSkySetup=()=>{
 const setup=document.getElementById('sky-setup');
 if(!setup){
   if(new URLSearchParams(location.search).get('page')!=='settings')location.assign(location.pathname+'?page=settings#sky');
   return
 }
 showSettings("sky");
 history.replaceState(null,'','#sky');
 setup.open=true;
 setup.scrollIntoView({block:'center'})
};
if(location.hash==='#sky')window.openSkySetup();
document.addEventListener('toggle',e=>{
 if(e.target.id==='sky-setup'&&!e.target.open&&location.hash==='#sky')history.replaceState(null,'','#connection')
},true);
// Update only the active settings group. Keep drafts (especially API keys) in
// the current DOM, never in history, session storage or a query string.
let saving=false, generation=0;
const preferences=document.querySelector(".preferences");
preferences?.classList.add("enhanced");
preferences?.addEventListener("change",event=>{
  const select=event.target;
  if(select.closest(".pilot-config")){const out=select.form?.querySelector("output");if(out)out.textContent="";}
  if(select.name==="protocol"){
    const f=select.form.elements;
    const preset={qwen:["wss://dashscope.aliyuncs.com/api-ws/v1/realtime","qwen3.8-omni-flash-realtime"],openai:["wss://api.openai.com/v1/realtime","gpt-realtime"],gemini:["wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent","gemini-live-1"]}[select.value];
    f.apiKey.value="";
    f.endpoint.value=preset?.[0]||"";f.model.value=preset?.[1]||"";
    return;
  }
  if(!select.matches("select[name=mode],select[name=shortcut],select[name=language]"))return;
  const submit=select.form.querySelector("button[name=action]");
  if(!submit.disabled)select.form.requestSubmit(submit);
});
preferences?.addEventListener("submit",async e=>{
  const form=e.target, section=form.closest("section"), button=e.submitter;
  if(!section || section.classList.contains("account"))return;
  const data=new URLSearchParams(new FormData(form));
  if(button?.name)data.set(button.name,button.value);
  const action=data.get("action");
  if(action==="language")return;
  e.preventDefault();
  if(saving)return;
  saving=true;generation++;
  form.querySelector(".setting-error")?.remove();
  if(button)button.disabled=true;
  const pluginLabel=action==="dsh-enable"||action==="dsh-remove"?button?.querySelector("strong"):null;
  const previousLabel=pluginLabel?.textContent;
  if(pluginLabel)pluginLabel.textContent="正在配置…";
  try{
    const response=await fetch(location.pathname,{method:"POST",body:data,cache:"no-store"});
    if(!response.ok){
      const reason=await response.text();
      throw new Error(reason.trim()||"设置未保存，请重试。");
    }
    if(response.status===204){
      if(button?.value==="testLive")form.querySelector("output").textContent="实时会话已连通，未传音视频，未保存。";
      return;
    }
    const template=document.createElement("template");
    template.innerHTML=await response.text();
    const root=template.content.querySelector("main");
    const fresh=root?.querySelector(".preferences > section."+section.className);
    if(!fresh||root.dataset.bound!==panel.dataset.bound){location.reload();return;}
    const oldY=scrollY;
    const anchor=button?.offsetHeight?button.getBoundingClientRect().top:null;
    const oldVPN=section.querySelector("#vpn");
    if(oldVPN && fresh.querySelector("#vpn"))fresh.querySelector("#vpn").replaceWith(oldVPN);
    const draft=section.querySelector(".pilot-config"), config=fresh.querySelector(".pilot-config");
    if(draft && config){
      if(action!=="pilot")config.replaceWith(draft);
      else config.open=draft.open;
    }
    if(action==="animation"){
      document.querySelector(".sea")?.remove();
      const sea=template.content.querySelector(".sea");
      if(sea)document.body.prepend(sea);
    }
    const pilot=fresh.querySelector("#pilot-setup");
    if(pilot)pilot.open=!!section.querySelector("#pilot-setup")?.open;
    const sky=fresh.querySelector("#sky-setup");
    if(sky)sky.open=!!section.querySelector("#sky-setup")?.open;
    const gravity=fresh.querySelector("#gravity-setup");
    if(gravity && section.querySelector("#gravity-setup")?.open)gravity.open=true;
    section.replaceChildren(...fresh.childNodes);
    panel.dataset.revision=root.dataset.revision;
    const target=button && Array.from(section.querySelectorAll("button")).find(b=>b.name===button.name && b.value===button.value);
    if(section.offsetHeight){
      target?.focus({preventScroll:true});
      if(target && anchor!=null)window.scrollBy(0,target.getBoundingClientRect().top-anchor);
      else window.scrollTo(0,oldY);
    }
  }catch(error){
    const message=document.createElement("div");
    message.className="setting-error";message.setAttribute("role","alert");
    message.textContent=error.message||"设置未保存，请重试。";
    form.append(message);message.scrollIntoView({block:"nearest"});
  }finally{
    if(pluginLabel)pluginLabel.textContent=previousLabel;
    if(button)button.disabled=false;
    generation++;saving=false;
  }
});

// Recheck the integration after the owner returns from Automations. Do not
// rebuild the whole panel or disturb drafts and scroll positions.
window.addEventListener('focus',async ()=>{
  const setup=document.getElementById('gravity-setup');
  const hint=document.querySelector('.gravity-request');
  if(saving || (!hint && !setup?.closest('[data-canvas]')))return;
  const start=generation;
  try {
    const response=await fetch(location.pathname+location.search,{cache:'no-store'});
    if(!response.ok)return;
    const template=document.createElement('template');
    template.innerHTML=await response.text();
    if(saving || generation!==start || template.content.querySelector('main')?.dataset.bound!==panel.dataset.bound)return;
    if(hint && !template.content.querySelector('.gravity-request'))hint.remove();
    const fresh=template.content.querySelector('#gravity-setup');
    if(setup && fresh && setup.querySelector('summary').textContent!==fresh.querySelector('summary').textContent){
      fresh.open=setup.open;
      setup.replaceWith(fresh);
    }
  } catch {}
});

let nextCheck=0;
async function syncPanel() {
  try {
    const start=generation;
    const res = await fetch(location.pathname + "/revision"+(document.getElementById("sky-setup")?.open?"?sky=1":""), {cache:"no-store"});
    if (!res.ok) return;
    const state = await res.json();
    if(saving || generation!==start)return;
    if(document.querySelector("#release-notice button:disabled"))return;
    if(state.skyCheck&&document.getElementById("sky-progress")){
      document.getElementById("sky-install").hidden=state.skyCheck!=="audio";
      const guide={audio:"未检测到唯一可用的 CABLE Input。已安装时请检查重复设备或重启。",input:"未检测到唯一的 CABLE Output 麦克风。请在 Windows 声音设置中检查录音设备是否已启用。",chat:"音频组件已就绪，请打开 ChatGPT。",ready:"请确认已授权传音，且 SkyDive 已选择 CABLE Output 并开启麦克风。"};
      document.getElementById("sky-progress").textContent=[state.skyAudio,state.skyDetail||guide[state.skyCheck]].filter(Boolean).join(" ");
    }
    const outcome=document.getElementById("pilot-last");
    if(outcome && outcome.textContent!==state.pilotLast)outcome.textContent=state.pilotLast||"";
    const privacy = document.querySelector("#privacy-keys");
    const privacyChanged = privacy && state.privacy && (
      privacy.dataset.active !== String(state.privacy.Active) ||
      document.querySelector('button[value="privacy"]').getAttribute("aria-checked") !== String(state.privacy.Allowed)
    );
    if (privacyChanged || Number(panel.dataset.revision) !== state.revision) {
      if (state.bound && panel.dataset.bound === "no") location.replace(location.pathname);
      else location.reload();
      return;
    }
    if(panel.dataset.bound==="yes" && new URLSearchParams(location.search).get("page")==="code" && panel.querySelector(".qr") && Date.now()>=nextCheck){
      nextCheck=Date.now()+20000;
      await fetch(location.pathname,{method:"POST",body:new URLSearchParams({action:"check-code"})});
    }
    const indicator = panel.querySelector(".presence");
    indicator.textContent = state.status;
    indicator.dataset.tone = state.tone;
  } finally { setTimeout(() => syncPanel().catch(() => {}), 1500); }
}
setTimeout(() => syncPanel().catch(() => {}), 1500);
document.addEventListener("keydown", e => {
  if (e.key === "Escape" && new URLSearchParams(location.search).get("page") === "code") location.href = location.pathname;
});

const updateCopy=({
 "zh-Hans":["更新并重启","稍后","检查并下载所需文件，完成后将重启 Sharkode，远程连接会短暂中断。","正在下载并校验…","正在重启…","未能完成更新。请检查网络和安装目录的写入权限，或下载完整包。","下载完整包"],
 "zh-Hant":["更新並重新啟動","稍後","下載所需檔案後會重新啟動 Sharkode，遠端連線將短暫中斷。","正在下載並驗證…","正在重新啟動…","更新失敗，請檢查網路及資料夾寫入權限。","下載完整套件"],
 ja:["更新して再起動","あとで","必要なファイルを取得後、Sharkode が再起動し、接続が一時的に切れます。","ダウンロードと検証中…","再起動中…","ネットワークとフォルダの書き込み権限を確認してください。","完全版をダウンロード"],
 ko:["업데이트 및 재시작","나중에","필요한 파일을 받은 후 앱이 재시작되며 연결이 잠시 끊깁니다.","다운로드 및 확인 중…","재시작 중…","네트워크 및 폴더 쓰기 권한을 확인하세요.","전체 파일 다운로드"],
 es:["Actualizar y reiniciar","Más tarde","Al terminar la descarga, Sharkode se reiniciará y la conexión se interrumpirá brevemente.","Descargando y verificando…","Reiniciando…","Comprueba la red y los permisos de escritura.","Descargar ZIP completo"]
})[document.documentElement.lang]||["Update and restart","Later","Sharkode will restart after downloading the required files. Remote access will pause briefly.","Downloading and verifying…","Restarting…","Check your network and folder permissions, or download the full ZIP.","Download full ZIP"];
async function latestRelease(){
 const r=await fetch(location.pathname+"/published-release",{cache:"no-store"});
 if(!r.ok)throw Error();
 return r.json();
}
function offerUpdate(n,notes="",required=false){
 if(document.getElementById("release-notice"))return;
 const dlg=document.createElement("dialog");dlg.id="release-notice";dlg.dataset.required=String(required);dlg.dataset.build=String(n.build);
 const add=tag=>dlg.appendChild(document.createElement(tag));
 add("h3").textContent="Sharkode "+n.version+" ("+n.build+")";
 if(notes)add("p").textContent=notes;
 const status=add("p");status.setAttribute("role","status");status.textContent=updateCopy[2];
 const progress=add("progress");progress.max=100;progress.hidden=true;
 const file=add("a");file.href=n.url;file.target="_blank";file.rel="noopener";file.textContent=updateCopy[6];file.hidden=true;
 const actions=add("footer"),later=document.createElement("button"),go=document.createElement("button");
 later.textContent=updateCopy[1];go.textContent=updateCopy[0];if(!required)actions.append(later);actions.append(go);
 later.onclick=()=>dlg.close();
 dlg.oncancel=e=>{if(required||go.disabled)e.preventDefault()};
 dlg.onclose=()=>{dlg.remove();if(!required)localStorage.setItem("sharkode.release."+n.build,"1")};
 go.onclick=async()=>{
  go.disabled=later.disabled=true;file.hidden=true;status.textContent=updateCopy[3];
  progress.hidden=false;progress.removeAttribute("value");
  try{
   const r=await fetch(location.pathname+(n.packaged?"":"/install-release"),{
    method:"POST",body:new URLSearchParams(n.packaged?{action:"open-update"}:{build:n.build})});
   if(!r.ok)throw Error();
   if(n.packaged){if(!required)dlg.close();else{go.disabled=false;progress.hidden=true;status.textContent=updateCopy[2]}return}
   const reader=r.body.getReader(),decoder=new TextDecoder();
   let buffer="";
   for(;;){
    const {value,done}=await reader.read();
    if(done)throw Error();
    buffer+=decoder.decode(value,{stream:true});
    const lines=buffer.split("\n");buffer=lines.pop();
    for(const line of lines){
     if(line==="restart"){status.textContent=updateCopy[4];return}
     if(line==="error")throw Error();
     if(Number(line)>0)progress.value=Number(line);
    }
   }
  }catch{
   progress.hidden=true;go.disabled=later.disabled=false;status.textContent=updateCopy[5];file.hidden=false;
  }
 };
 document.body.append(dlg);dlg.showModal();
}
async function releaseCheck(){
 try{
  if(document.hidden)return;
  const r=await fetch(location.pathname+"/update-notice",{cache:"no-store"});
  if(r.status!==200&&r.status!==204)return;
  const notice=r.status===200?await r.json():null;
  const current=document.getElementById("release-notice");
  if(current){
   if(current.querySelector("footer button:disabled"))return;
   if(!notice?.required&&current.dataset.required!=="true")return;
   if(notice?.required&&current.dataset.required==="true"&&Number(current.dataset.build)>=notice.minimumBuild)return;
   current.close();current.remove();
  }
  if(!notice||(!notice.required&&localStorage.getItem("sharkode.release."+notice.build)))return;
  const n=await latestRelease();
  if(n.available&&(notice.required?n.build>=notice.minimumBuild:n.build===notice.build))offerUpdate(n,notice.notes,notice.required);
 }catch{}
}
releaseCheck();setInterval(releaseCheck,90000);document.addEventListener("visibilitychange",releaseCheck);
const manual=document.querySelector("#manual-update");
if(manual)manual.onclick=async()=>{
 const result=document.querySelector("#update-result");
 manual.disabled=true;result.textContent="…";
 try{
  const n=await latestRelease();
  result.textContent=n.available?"":manual.dataset.current;
  if(n.available)offerUpdate(n);
 }catch{result.textContent=manual.dataset.error}finally{manual.disabled=false}
};
const vpn = document.querySelector("#vpn");
if (vpn) {
  const rules = vpn.querySelector("#vpn-rules"), copy = vpn.querySelector("#vpn-copy");
  const test = vpn.querySelector("#vpn-test"), result = vpn.querySelector("#vpn-result");
  async function readVPN(suffix) {
    const response = await fetch(location.pathname + "/vpn" + suffix, {cache:"no-store"});
    if (!response.ok) throw Error();
    return response.json();
  }
  vpn.addEventListener("toggle", async () => {
    if (!vpn.open) return;
    copy.disabled = true;
    try {
      const data = await readVPN("");
      rules.textContent = data.rules;
      vpn.querySelector("#vpn-exe").textContent = data.application;
      copy.disabled = false;
    } catch { result.textContent = "无法读取直连规则，请重新展开。"; }
  });
  copy.onclick = async () => {
    try { await navigator.clipboard.writeText(rules.textContent); result.textContent = "已复制直连规则"; }
    catch { result.textContent = "请选中上方规则并手动复制。"; }
  };
  test.onclick = async () => {
    test.disabled = true;
    result.textContent = "测试中…";
    try {
      const data = await readVPN("?test=1");
      result.textContent = (data.ok ? "服务器可达" : "服务器检查失败") + " · 近 15 秒：" + data.path;
    } catch { result.textContent = "无法完成连接测试"; }
    finally { test.disabled = false; }
  };
}
