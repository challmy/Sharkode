const $ = (selector) => document.querySelector(selector);
const esc = (x) =>
  String(x ?? "").replace(
    /[&<>"']/g,
    (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c],
  );
const num = (x) => Number(x).toLocaleString("zh-CN");
const date = (seconds) => seconds===253402300799?"永久":(seconds ? new Date(seconds * 1000).toLocaleDateString("zh-CN") : "—");
const status = (u) => (u.Disabled ? "已停用" : u.BenefitsPaused ? "权益暂停" : "正常");
const badge = (u) =>
  '<span class="badge ' +
  (u.Disabled ? "stop" : u.BenefitsPaused ? "hold" : "live") +
  '">' +
  status(u) +
  "</span>";
const nav = {"friends":"好友邀请","sponsors":"广告管理","phone-announcement":"系统通知","updates":"版本更新提醒","overview": "运营总览", "accounts": "账户管理", "team": "团队与角色", "audit": "审计日志", "routes": "路由指标", "voice-usage":"语音控制", "email-access": "登录方式", "devices": "绑定设备", "policy": "权益策略", "offers": "会员礼品码", "transactions": "订单管理", "mail": "电子通讯（Newsletter）", "editorial": "内容编辑", "support": "支持工单", "settings": "账户与设置"};
let section,
  epoch = 0,
  listing = 0,
  accountQuery = "",
  filter = "",
  page = 1,
  selected = "",
  detailVersion = 0,
  timer;
const msg = (text) => ($("#notice").textContent = text);
async function request(path, body) {
  const r = await fetch(
    "api/" + path,
    body
      ? {
          method: "POST",
          headers: { "Content-Type": "application/json", "X-Sharkode-Admin": "1" },
          body: JSON.stringify(body),
        }
      : {},
  );
  if (r.status === 401) {
    location.reload();
    throw Error("会话已结束");
  }
  if (!r.ok) throw Error((await r.text()).trim() || "操作未完成（" + r.status + "）");
  return r.status === 204 ? null : r.json();
}
function metric(label, value) {
  return "<div><small>" + label + "</small><strong>" + num(value) + "</strong></div>";
}
function audit(log) {
  return log.length
    ? '<ul class="audit">' +
        log
          .map(
            (l) =>
              "<li><time>" +
              esc(new Date(l.At).toLocaleString("zh-CN", { hour12: false })) +
              "</time><span>" +
              esc(l.Action) + (l.Actor?" · "+esc(l.Actor):"") +
              "</span><b>" +
              esc(l.User) +
              "</b></li>",
          )
          .join("") +
        "</ul>"
    : '<p class="empty">还没有操作记录</p>';
}
let span = 7;
const recordConfig = {
  devices:{subject:"设备标识",states:{bound:"已绑定",revoked:"已解绑"},placeholder:"搜索设备标识或账号"},
  transactions:{states:{revoked:"已撤销"},placeholder:"搜索交易号、商品或账号"},
  audit:{subject:"操作内容",states:{},placeholder:"搜索操作、备注或账号"}
};
const sourceLabels={friend:"好友邀请",lifetime:"永久买断",store:"App Store 订阅",gift:"礼品码兑换",admin:"后台赠送",unknown:"来源待核实",none:"无当前会员"};
const sourceTag=key=>'<span class="member-tag tag-'+esc(key)+'">'+esc(sourceLabels[key])+'</span>';
const sourceTags=u=>(u.Sources?.length?u.Sources:["none"]).map(sourceTag).join(" ");
const registered=u=>u.RegisteredAt?(u.RegistrationEstimated?"约 ":"")+beijing(u.RegisteredAt*1000):"未留存";
let accountSort="registered_desc";
let memberSource="",registeredFrom="",registeredTo="";
function pagerSize(kind){const n=Number(localStorage.getItem("pageSize."+kind));return [10,25,50,100].includes(n)?n:25}
function pagerHTML(){return '<nav class="pager collection-pager" aria-label="分页"><span data-range aria-live="polite"></span><label>每页 <select data-size>'+[10,25,50,100].map(n=>'<option value="'+n+'">'+n+' 条</option>').join("")+'</select></label><button data-prev>上一页</button><span data-pages></span><label>第 <input data-page type="number" min="1" aria-label="页码"> 页</label><button data-jump>跳转</button><button data-next>下一页</button></nav>'}
function bindPager(kind,onPage){
 const root=$("#view .collection-pager"),get=k=>root.querySelector("[data-"+k+"]");
 const input=get("page"),size=get("size");size.value=pagerSize(kind);
 let current=1,pages=1;
 const jump=()=>{if(!input.reportValidity())return;onPage(Number(input.value))};
 input.required=true;input.onkeydown=e=>{if(e.key==="Enter")jump()};get("jump").onclick=jump;
 get("prev").onclick=()=>onPage(Math.max(1,current-1));get("next").onclick=()=>onPage(Math.min(pages,current+1));
 size.onchange=()=>{localStorage.setItem("pageSize."+kind,size.value);onPage(1)};
 return (page,total)=>{current=page;pages=Math.max(1,Math.ceil(total/Number(size.value)));input.max=pages;input.value=current;
 const group=get("pages");group.replaceChildren();let last=0;
 for(const n of [...new Set([1,current-1,current,current+1,pages])].filter(n=>n>=1&&n<=pages).sort((a,b)=>a-b)){
   if(n-last>1)group.append(" … ");
   const button=document.createElement("button");button.textContent=n;button.setAttribute("aria-label","第 "+n+" 页");
   if(n===current){button.setAttribute("aria-current","page");button.disabled=true}
   button.onclick=()=>onPage(n);group.append(button);last=n;
 }
 get("range").textContent="共 "+num(total)+" 条 · "+num(pages)+" 页";get("prev").disabled=current<=1;get("next").disabled=current>=pages};
}
let accountPager;
function txMoney(price, currency) {
  const code = String(currency || "");
  const value = (price / 1000).toLocaleString("zh-CN", {minimumFractionDigits:2, maximumFractionDigits:3});
  return (code === "CNY" ? "¥" : code ? esc(code)+" " : "币种未知 ") + value;
}
const txPlans = [
  ["org.example.communityapp.pro.monthly","month","月卡"],
  ["org.example.communityapp.pro.quarterly","quarter","季卡"],
  ["org.example.communityapp.pro.yearly","year","年卡"],
  ["org.example.communityapp.pro.lifetime","diamond","永久买断"],
  ["org.example.communityapp.pro.lifetime.launch","diamond","首发买断"],
  ["org.example.communityapp.pro.lifetime.returning","diamond","月季卡买断"],
  ["org.example.communityapp.pro.lifetime.annual","diamond","年卡买断"]
];
function txSummary(s,selected) {
  if (!s) return "";
  const money=Object.entries(s.Amounts).sort(([a],[b])=>a.localeCompare(b)).map(([code,value])=>'<span>'+(code==='CNY'?'CNY ':'')+txMoney(value,code)+'</span>');
  if(selected==="revoked")return '<p class="tx-revoked-total">已撤销 '+num(s.Revoked)+' 笔，已从交易额中扣除。</p>';
  const plans=txPlans.filter(([sku])=>!sku.includes(".lifetime")||s.Plans?.[sku]).map(([sku,tier,label])=>{
    const count=s.Plans?.[sku]||0;
    return '<div class="tx-'+tier+'"><span>'+label+'</span><i aria-hidden="true"><b style="width:'+100*count/Math.max(1,s.Positive)+'%"></b></i><strong>'+num(count)+' 笔</strong></div>';
  }).join("");
  const converted=s.CNYCents!=null;
  const total=converted?'<strong>'+(s.RateDate?'≈ ':'')+txMoney(s.CNYCents*10,"CNY")+'</strong>':"";
  const detail=converted&&!s.RateDate?"":money.join("");
  const source=s.RateSource==="ExchangeRate-API"?'<a href="https://www.exchangerate-api.com" target="_blank" rel="noopener noreferrer">ExchangeRate-API</a>':'欧洲央行';
  const note=s.RateDate?source+" 参考汇率 · "+esc(s.RateDate):s.Positive&&!converted?(s.MissingCurrency?"存在币种未知的订单，暂不折算":"汇率暂不可用，仅显示原币金额"):"";
  return '<div class="tx-overview"><div class="tx-totals"><span>付费交易额'+(s.RateDate?' · 折合人民币':'')+'</span><div>'+(total||detail||'<strong>—</strong>')+'</div>'+
    (total&&detail?'<div class="tx-original">'+detail+'</div>':'')+
    '<small>'+(note?note+'<br>':'')+'含安卓按档位匹配的金额，已排除撤销交易。</small></div>'+
    '<div class="tx-breakdown" aria-label="付费交易笔数">'+plans+'</div></div>';
}
function txDate(time) {
  if(time===253402300799000)return "永久";
  if(!time)return "—";
  const t=new Date(time);
  if(!Number.isFinite(+t))return "—";
  return t.toLocaleString("sv-SE",{timeZone:"Asia/Shanghai",hour12:false});
}
function txType(r) {
  if(r.Reason==="ENTITLEMENT")return "支付宝 · 即刻收权益";
  if(r.Source==="android")return "支付宝 · App 支付";
  if(r.Description?.startsWith("org.example.communityapp.pro.lifetime"))return "永久买断";
  if(r.Source==="gift")return "礼品码兑换";
  if(r.Reason==="RENEWAL")return "自动续费";
  if(r.FirstPaid)return "首次付费";
  if(r.Reason==="PURCHASE")return "主动购买";
  return "App Store 订阅";
}
function orderDetails(r) {
  const rights=r.Reason==="ENTITLEMENT";
  const fields=rights?[["权益记录编号",r.ID],["生效时间",txDate(r.At)],["最近核验",txDate(r.SignedAt)],["金额来源",r.ListPrice?"按会员档位匹配":"金额待核实"]]:
    [["订单号",r.ID],[r.Source==="android"?"支付确认时间":"签署时间",txDate(r.SignedAt)]];
  if(r.Trade)fields.push(["支付宝交易号",r.Trade]);
  fields.push(["账号",r.User],["权益到期",r.Description.startsWith("org.example.communityapp.pro.lifetime")?"永久":txDate(r.Until*1000)]);
  if(!rights)fields.push(["商品编号",r.Description]);
  return fields.map(([label,value])=>'<span>'+label+' <code>'+esc(value)+'</code></span>').join("");
}
async function purchaseHistory(box,user,page=1) {
  box.innerHTML=loadingPanel("正在读取交易记录…");
  try {
    const args=new URLSearchParams({owner:user,source:"all",sort:"purchase",page,pageSize:10});
    const {rows,total,summary}=await request("records/transactions?"+args);
    if(!box.isConnected)return;
    if(!total){box.textContent="这个账号暂无订单记录。";return}
    const sums=Object.entries(summary.Amounts).map(([c,n])=>txMoney(n,c));
    box.innerHTML='<div class="history-head"><span>共 '+num(total)+' 笔 · 付费 '+num(summary.Positive)+' 笔</span><strong>'+sums.join(" / ")+'</strong></div>'+
      '<p>按购买或生效时间倒序 · 北京时间 · 合计不含已撤销交易</p>'+
      rows.map(r=>{
        const plan=txPlans.find(([sku])=>sku===r.Description)?.[2]||r.Description;
        const amount=r.Price==null||r.Price<0?"金额待核实":txMoney(r.Price,r.Currency);
        return '<details><summary><span>'+esc(plan)+' · '+txType(r)+'<small>'+(r.At?(r.Reason==="ENTITLEMENT"?"生效于 ":"")+txDate(r.At):"购买时间待核实")+'</small></span><strong>'+
          (r.State==="revoked"?"已撤销 · ":"")+amount+'</strong></summary><div class="order-fields">'+orderDetails(r)+'</div></details>';
      }).join("")+(total>10?'<div class="history-head"><button data-prev>上一页</button>'+page+' / '+Math.ceil(total/10)+'<button data-next>下一页</button></div>':"");
    for(const [attr,n] of [["prev",page-1],["next",page+1]]){
      const btn=box.querySelector("[data-"+attr+"]");
      if(btn){btn.disabled=n<1||n>Math.ceil(total/10);btn.onclick=()=>purchaseHistory(box,user,n)}
    }
  } catch(e) {
    box.textContent=e.message+" ";
    const retry=document.createElement("button");
    retry.textContent="重试";
    retry.onclick=()=>purchaseHistory(box,user,page);
    box.append(retry);
  }
}
function txRow(r,i) {
  const user=String(r.User||""), apple=/^apple-[a-f0-9]{30}$/i.test(user);
  const owner=user&&user!=="待关联账号"?'<button class="user" title="'+esc(user)+'" data-owner="'+esc(user)+'">'+esc(apple?"Apple "+user.slice(6,12).toUpperCase():user)+(r.PaidCount>1?'<small class="repeat-count">付费 '+num(r.PaidCount)+' 笔</small>':'')+'</button>':"待关联账号";
  const [,tier,plan]=txPlans.find(([sku])=>sku===r.Description)||["","other",r.Description];
  const revoked=r.State==="revoked", unknown=r.Price==null||r.Price<0;
  const label=revoked?"已撤销":r.Reason==="ENTITLEMENT"?(r.Until && r.Until*1000<=Date.now()?"权益到期":"权益已核验"):unknown?"待核实":r.Price===0?"零元":"付费";
  const stamp=(r.At?txDate(r.At):"待核实").split(" "), id="tx-detail-"+i;
  const amount=unknown&&r.Source==="android"?"金额未提供":unknown?'<button class="quiet" data-amount="'+esc(r.ID)+'">核实金额</button>':txMoney(r.Price,r.Currency);
  return '<tr class="tx-row tx-'+tier+(revoked?' tx-revoked':unknown||r.Price===0?' tx-muted':'')+'"><td class="tx-plan"><span><i aria-hidden="true"></i>'+esc(plan)+'</span></td>'+
    '<td class="tx-money">'+amount+'</td><td class="tx-owner">'+owner+'</td><td class="tx-source">'+txType(r)+'</td>'+
    '<td class="tx-state"><span class="badge '+(revoked||unknown?'hold':r.Price===0?'':'live')+'">'+label+'</span></td>'+
    '<td class="tx-time">'+(r.Reason==="ENTITLEMENT"&&r.At?"生效 ":"")+esc(stamp[0])+' <span>'+esc(stamp[1]||"")+'</span></td>'+
    '<td class="tx-more"><button class="quiet" aria-expanded="false" aria-label="展开交易详情" aria-controls="'+id+'" data-detail="'+id+'"></button></td></tr>'+
    '<tr hidden id="'+id+'" class="tx-detail"><td colspan="7"><div>'+orderDetails(r)+'</div></td></tr>';
}
function orderDates(){
  return `<div class="tx-dates" role="group" aria-label="生效日期（北京时间）">
    <div class="trend-switch">${[["all","全部"],["today","今天"],["yesterday","昨日"],["week","近 7 天"],["month","近 30 天"],["thisMonth","本月"],["lastMonth","上月"],["custom","自定义"]].map(([value,label])=>'<button data-range="'+value+'" aria-pressed="'+(value==="all")+'">'+label+'</button>').join("")}</div>
    <form id="tx-period" hidden><input aria-label="起始日期" type="date" required> 至 <input aria-label="结束日期" type="date" required><button>查询</button></form>
    <small>北京时间</small></div>`;
}
function records(kind) {
  const tx=kind==="transactions";
  const config=recordConfig[kind];
  const states=Object.entries(config.states);
  $("#view").innerHTML=(tx?orderDates():"")+'<div class="tools"><label>搜索<input id="record-search" type="search" maxlength="80" placeholder="'+config.placeholder+'"></label>'+
    (kind==="transactions"?'<label>交易分类<select id="tx-source"><option value="all">全部交易</option><option value="orders">苹果与安卓</option><option value="android">安卓 · 支付宝</option><option value="store">App Store 订阅与买断</option><option value="gift">礼品码兑换</option></select></label>'+
      '<label>会员方案<select id="tx-plan"><option value="">全部方案</option><option value="安卓时长会员">安卓时长会员</option>'+txPlans.map(([id,,label])=>'<option value="'+id+'">Pro '+label+'</option>').join('')+'</select></label>':'')+
    (states.length?'<label>状态<select id="record-state"><option value="">全部状态</option>'+states.map(([k,v])=>'<option value="'+k+'">'+v+'</option>').join('')+'</select></label>':'')+
    (tx?'<button type="button" id="tx-sort" value="purchase">生效时间 ↓</button>':'')+
    '</div>'+(tx?'<section class="tx-summary" aria-label="筛选结果汇总" aria-live="polite"></section>':'')+
    '<div class="table-wrap"><table><thead><tr>'+(tx?'<th>会员方案</th><th>交易金额</th><th>所属账号</th><th>交易来源</th><th>状态</th><th id="tx-time-head" aria-sort="descending">生效时间</th><th>操作</th>':
    '<th>'+config.subject+'</th><th>所属账号</th><th>'+(kind==="audit"?"操作时间":"状态")+'</th>')+'</tr></thead><tbody id="record-rows"></tbody></table></div>'+
    pagerHTML();
  let currentPage=1,period=null,calendar;
  if(tx){
    const tools=$("#view .tools");
    for(const label of tools.querySelectorAll("label")){
      const control=label.querySelector("input,select");
      control.setAttribute("aria-label",label.firstChild.textContent);
      label.firstChild.remove();
    }
    const panel=document.createElement("div");
    panel.className="income-panel";
    panel.innerHTML='<section class="income-calendar" aria-label="收入日历"></section>';
    panel.append($(".tx-summary"));
    $(".tx-dates").after(panel);
    calendar=incomeCalendar($(".income-calendar"),range=>{
      setPeriod("grid",range);reset();
    });

    $("#record-search").placeholder="搜索账号、交易号或商品";
  }
  const updatePager=bindPager(kind,n=>{currentPage=n;read()});
  async function read(){
    const version=++listing;
    const args=new URLSearchParams({q:$("#record-search").value, state:$("#record-state")?.value||"",page:currentPage,pageSize:pagerSize(kind)});
    if(tx){
      for(const key of ["source","plan","sort"])args.set(key,$("#tx-"+key).value);
      args.set("calendar","1");
      if(period)for(const [k,v] of Object.entries(period))args.set(k,v);
    }
    const current=()=>section===kind&&version===listing;

    loadTable($("#record-rows"));$("#record-rows").setAttribute("aria-busy","true");msg("");
    try {
      const out=await request("records/"+kind+"?"+args);
      if(!current())return;
      const stamp=t=>esc(new Date(t).toLocaleString("zh-CN",{hour12:false}));
      if(tx){
        const summary=$(".tx-summary");
        summary.innerHTML=txSummary(out.summary,args.get("state"));
        calendar.update(out.summary);
      }
      $("#record-rows").innerHTML=out.rows.length?out.rows.map(tx?txRow:r=>'<tr><td class="record-text">'+esc(r.Description)+'</td><td>'+
       (r.User?'<button class="user" data-owner="'+esc(r.User)+'">'+esc(r.User)+'</button>':'全局')+'</td><td>'+
       (kind==="audit"?stamp(r.At):'<span class="badge '+(r.State==="revoked"?'hold':'live')+'">'+esc(config.states[r.State])+'</span>')+'</td></tr>').join(''):
       '<tr><td class="empty" colspan="'+(tx?7:3)+'">'+(tx||args.get("q")||args.get("state")?'没有匹配记录，可重置筛选':'暂无'+nav[kind]+'记录')+'</td></tr>';
      if(currentPage>1&&!out.rows.length){currentPage=Math.max(1,Math.ceil(out.total/out.pageSize));return read()}
      updatePager(currentPage,out.total);
    }catch(e){if(current()){msg(e.message);if(tx){calendar.update(null);$(".tx-summary").replaceChildren();}$("#record-rows").replaceChildren()}}
    finally{if(current())$("#record-rows").setAttribute("aria-busy","false")}
  }
  const reset=()=>{clearTimeout(timer);currentPage=1;read()};
  const clear=document.createElement("button");clear.textContent="重置筛选";
  clear.onclick=()=>{
    $("#record-search").value="";
    if(states.length)$("#record-state").value="";
    if(tx){
      $("#tx-source").value="all";$("#tx-plan").value="";
      sortByTime(false);$("#tx-period").reset();setPeriod("all");
    }
    reset();
  };
  $("#view .tools").append(clear);
  $("#record-search").oninput=()=>{listing++;clearTimeout(timer);timer=setTimeout(reset,180)};
  if(states.length)$("#record-state").onchange=reset;
  function sortByTime(oldest){
    const btn=$("#tx-sort");
    btn.value=oldest?"purchaseAsc":"purchase";
    btn.textContent="生效时间 "+(oldest?"↑":"↓");
    btn.title=oldest?"最早在前，点击切换为最新在前":"最新在前，点击切换为最早在前";
    btn.setAttribute("aria-label","生效时间，"+btn.title);
    $("#tx-time-head").setAttribute("aria-sort",oldest?"ascending":"descending");
  }
  function setPeriod(key,range=null){
    period=range;
    calendar.period(range,key==="grid");
    for(const b of document.querySelectorAll(".tx-dates [data-range]"))b.setAttribute("aria-pressed",String(b.dataset.range===key));
    $("#tx-period").hidden=key!=="custom";
  }
  if(tx){
    sortByTime(false);
    $("#tx-sort").onclick=()=>{sortByTime($("#tx-sort").value==="purchase");reset()};
    const form=$("#tx-period"),[start,end]=form.querySelectorAll("input");
    start.max=end.max=lastDays(1).end;
    form.onsubmit=e=>{
      e.preventDefault();
      const span=(Date.parse(end.value)-Date.parse(start.value))/86400000;
      if(span<0||span>=90){msg("请选择连续 1 至 90 天。");return}
      setPeriod("custom",{start:start.value,end:end.value});reset();
    };
    $(".tx-dates").onclick=e=>{
      const key=e.target.dataset.range;
      if(!key)return;
      if(key==="custom"){
        form.hidden=false;start.value=period?.start||lastDays(7).start;end.value=period?.end||lastDays(1).end;
        start.focus();return;
      }
      const today=lastDays(1).end,first=today.slice(0,8)+"01";
      if(key==="thisMonth"||key==="lastMonth"){
        const last=dayString(Date.parse(first)-86400000);
        setPeriod(key,key==="thisMonth"?{start:first,end:today}:{start:last.slice(0,8)+"01",end:last});
        reset();return;
      }
      const yesterday=lastDays(2).start;
      setPeriod(key,key==="all"?null:key==="yesterday"?{start:yesterday,end:yesterday}:lastDays({today:1,week:7,month:30}[key]));
      reset();
    };
  }
  for(const field of document.querySelectorAll("#view select[id^=tx-]"))field.onchange=reset;
  $("#record-rows").onclick=async e=>{
    const detail=e.target.closest("[data-detail]");
    if(detail){
      const row=document.getElementById(detail.dataset.detail);
      row.hidden=!row.hidden;detail.setAttribute("aria-expanded",String(!row.hidden));
      detail.setAttribute("aria-label",row.hidden?"展开交易详情":"收起交易详情");return;
    }
    const amount=e.target.closest("[data-amount]");
    if(amount){amount.disabled=true;try{
      const v=await request("transactions/"+encodeURIComponent(amount.dataset.amount)+"/amount");
      if(!amount.isConnected)return;
      if(v.price==null){amount.disabled=false;msg("苹果未提供这笔交易的金额");return}
      const row=amount.closest("tr");
      row.classList.toggle("tx-muted",v.price===0);row.querySelector(".tx-money").innerHTML=txMoney(v.price,v.currency);
      if(!row.classList.contains("tx-revoked"))row.querySelector(".tx-state").innerHTML=v.price===0?'<span class="badge">零元</span>':'<span class="badge live">付费</span>';
      msg("本次查询结果仅在当前页显示，未计入汇总。");
    }catch(error){if(section===kind)msg(error.message);amount.disabled=false}return}
    const owner=e.target.closest("[data-owner]");if(owner)openAccount(owner.dataset.owner,tx?"history":"summary");
  };
  if (ledgerRecordQuery) { $("#record-search").value=ledgerRecordQuery;ledgerRecordQuery=""; }
  read();
}
async function loadRows() {
  const token = ++listing,
    params = new URLSearchParams({ q: accountQuery, status: filter, page: String(page),pageSize:pagerSize("accounts"),sort:accountSort,source:memberSource,from:registeredFrom,to:registeredTo });
  loadTable($("#rows"));$("#rows").setAttribute("aria-busy", "true");
  try {
    const s = await request("accounts?" + params);
    if (token !== listing || section !== "accounts") return;
    if (!s.Rows.length && page > 1) {
      page = Math.max(1, Math.ceil(s.Total / s.PageSize));
      return loadRows();
    }
    $("#rows").innerHTML = s.Rows.length
      ? s.Rows.map(
          (u) =>
            '<tr><td><button class="user" data-name="' +
            esc(u.User) +
            '">' +
            esc(u.User) +
            "</button></td><td>" +
            badge(u) + "</td><td>"+registered(u)+"</td><td>"+sourceTags(u)+
            "</td><td>" +
            date(u.Until) +
            "</td><td>" +
            num(u.Credits) +
            "</td><td>" +
            num(u.Devices) +
            "</td><td>" +
            num(u.Confirmed) +
            '</td><td><button class="quiet" data-name="' +
            esc(u.User) +
            '" aria-label="管理 ' +
            esc(u.User) +
            '">管理 →</button></td></tr>',
        ).join("")
      : '<tr><td colspan="9" class="empty">没有符合条件的账号</td></tr>';
    accountPager(page,s.Total);
    msg("");
  } catch (e) {
    if (token === listing && section === "accounts") { $("#rows .sk-row")?.remove(); msg(e.message); }
  } finally {
    if (token === listing && section === "accounts") $("#rows").removeAttribute("aria-busy");
  }
}
function loadingPanel(label){
  return '<div class="sk-panel" role="status" aria-label="'+esc(label)+'"><i></i><i></i><i></i><i></i></div>';
}
function loadTable(body){
  if(body.rows.length)return;
  const columns=body.closest('table').tHead.rows[0].cells.length;
  body.innerHTML='<tr class="sk-row"><td colspan="'+columns+'">'+loadingPanel("正在加载列表")+'</td></tr>';
}
function accounts() {
  $("#view").innerHTML =
    '<div class="tools"><label>查找账号<input id="search" type="search" placeholder="输入账号名或其中一部分" maxlength="96"></label><label>状态<select id="filter"><option value="">全部状态</option><option value="active">正常</option><option value="paused">权益暂停</option><option value="disabled">已停用</option></select></label><label>会员来源<select id="member-source"><option value="">全部来源</option>'+Object.entries(sourceLabels).map(([k,v])=>'<option value="'+k+'">'+v+'</option>').join("")+'</select></label><label>注册起日<input id="reg-from" type="date"></label><label>注册止日<input id="reg-to" type="date"></label><label>排序<select id="account-sort"><option value="registered_desc">最近注册优先</option><option value="registered_asc">最早注册优先</option><option value="until_asc">到期日从早到晚</option><option value="until_desc">到期日从晚到早</option><option value="name">账号名称顺序</option></select></label><button id="reset-account">重置筛选</button></div><div class="table-wrap"><table><thead><tr>' +
    ["账号", "状态", "注册时间（北京）", "会员来源", "会员到期", "剩余次数", "设备", "已发送", "操作"]
      .map((h) => "<th>" + h + "</th>")
      .join("") +
    '</tr></thead><tbody id="rows"></tbody></table></div>'+pagerHTML();
  accountPager=bindPager("accounts",n=>{page=n;loadRows()});
  $("#account-sort").value=accountSort;
  $("#account-sort").onchange=e=>{accountSort=e.target.value;page=1;loadRows()};
  $("#member-source").value=memberSource;$("#reg-from").value=registeredFrom;$("#reg-to").value=registeredTo;
  const applyDates=()=>{memberSource=$("#member-source").value;registeredFrom=$("#reg-from").value;registeredTo=$("#reg-to").value;$("#reg-from").max=registeredTo;$("#reg-to").min=registeredFrom;page=1;loadRows()};
  for(const id of ["#member-source","#reg-from","#reg-to"])$(id).onchange=applyDates;
  $("#reset-account").onclick=()=>{accountSort="registered_desc";accountQuery=filter=memberSource=registeredFrom=registeredTo="";clearTimeout(timer);page=1;accounts()};
  $("#search").value = accountQuery;
  $("#filter").value = filter;
  $("#search").oninput = (e) => {
    accountQuery = e.target.value;
    page = 1;
    listing++;
    clearTimeout(timer);
    timer = setTimeout(loadRows, 180);
  };
  $("#filter").onchange = (e) => {
    filter = e.target.value;
    page = 1;
    loadRows();
  };
  $("#rows").onclick = (e) => {
    const b = e.target.closest("[data-name]");
    if (b) openAccount(b.dataset.name);
  };
  loadRows();
}
const cardNumber = n => String(n).padStart(6, "0");
const labels = {
  setLifetimeNumber: "修改永久会员编号",
  credits: "调整发送次数",
  memberDays: "设置赠送会员天数",
  giftPermanent:"赠送永久 Pro（不计收入）",removePermanentGift:"撤回永久赠送（保留付费权益）",
  pauseBenefits: "暂停付费权益",
  resumeBenefits: "恢复付费权益",
  disable: "停用账号",
  enable: "启用账号",
};
const quota = (n) => (n === -1 ? "不限" : num(n));
function profile(u,panel="summary") {
  const choices = [
    "credits",
    "memberDays",
    ...(u.GiftPermanent || u.PaidPermanent ? ["setLifetimeNumber"] : []),
    ...(u.GiftPermanent?["removePermanentGift"]:u.PaidPermanent||u.Disabled||u.BenefitsPaused?[]:["giftPermanent"]),
    u.BenefitsPaused ? "resumeBenefits" : "pauseBenefits",
    u.Disabled ? "enable" : "disable",
  ];
  $("#profile").innerHTML =
    '<div class="profile-tabs" role="group" aria-label="账号管理栏目"><button data-panel="summary">账号概览</button>'+(identity.Role==='support'?'':'<button data-panel="history">交易记录</button><button data-panel="benefits">权益操作</button>')+'<button data-panel="audit">操作记录</button></div><section data-content="summary">'+badge(u) +
    '<dl class="facts">' +
    [
      ["注册时间（北京）", registered(u)],
      ["会员来源", (u.Sources?.length?u.Sources:["none"]).map(k=>sourceLabels[k]).join("、")],
      ...(u.LifetimeNumber ? [[u.GiftPermanent || u.PaidPermanent ? "永久会员编号" : "保留编号", cardNumber(u.LifetimeNumber)]] : []),
      ["剩余次数", num(u.Credits)],
      ["累计发送", num(u.Confirmed)],
      ["绑定设备", num(u.Devices)],
      ...watchDetails(u.RouteWeek),
      ...(u.RelayToday ? [["今日中转时长",lineDuration(Math.floor(u.RelayToday.Micros/1e6))],["今日中转下行",volume(u.RelayToday.Bytes)],["今日最近中转操作",u.RelayToday.LastInput?beijing(u.RelayToday.LastInput*1000):"暂无上报"]] : []),
      ["赠送权益到期", date(u.GrantUntil)],
      ["订阅到期", date(u.SubscriptionUntil)],
      ["限额执行", u.Enforced ? "已开启" : "未开启"],
      [
        "有效规则 · 每日 / 期限 / 设备",
        [u.Limits.Daily, u.Limits.Period, u.Limits.Devices].map(quota).join(" / "),
      ],
    ]
      .map(([k, v]) => "<div><dt>" + k + "</dt><dd>" + v + "</dd></div>")
      .join("") +
    '</dl></section><section data-content="history" class="purchase-history" hidden></section><section data-content="benefits" hidden><form id="change"><h3>调整此账号</h3><label>操作<select id="action">' +
    choices.map((k) => '<option value="' + k + '">' + labels[k] + "</option>").join("") +
    '</select></label><label id="amount-field"><span></span><input type="number" step="1" id="amount"></label><label id="number-field" hidden><span></span><input id="card-number" type="text" inputmode="numeric" maxlength="6" pattern="[0-9]{1,6}" autocomplete="off"><small>输入 1 至 999999，自动补足六位。改号后原编号为此账号保留。</small></label><label>操作备注（选填）<input id="reason" maxlength="120" placeholder="将保存在操作记录中"></label><button class="primary">检查变更</button></form><div id="confirm-box"></div></section><section data-content="audit" hidden><h3>最近操作</h3>' +
    audit(u.Log)+'</section>';
  const switchPanel=key=>{
    const box=$("#profile .purchase-history");
    if(key==="history" && !box.hasChildNodes() && identity.Role!=="support")purchaseHistory(box,u.User);
    $("#profile").querySelectorAll("[data-content]").forEach(el=>el.hidden=el.dataset.content!==key);
    $("#profile").querySelectorAll("[data-panel]").forEach(el=>el.setAttribute("aria-pressed",String(el.dataset.panel===key)));
  };
  $("#profile").querySelectorAll("[data-panel]").forEach(el=>el.onclick=()=>switchPanel(el.dataset.panel));
  switchPanel(panel);
  if(identity.Role==="support"){$("#change").remove();return;}
  const form = $("#change"),
    action = $("#action"),
    number = $("#card-number"),
    amount = $("#amount");
  function amountMode() {
    const credits = action.value === "credits",
      days = action.value === "memberDays";
    const editing = action.value === "setLifetimeNumber";
    number.disabled = !editing && action.value !== "giftPermanent";
    $("#number-field").hidden = number.disabled;
    number.required = editing;
    number.value = "";
    number.placeholder = editing ? "输入新编号" : u.LifetimeNumber ? "留空沿用原编号" : "留空自动分配";
    $("#number-field span").textContent = "永久会员编号" + (u.LifetimeNumber ? " · 当前 " + cardNumber(u.LifetimeNumber) : "");
    $("#amount-field").hidden = !(credits || days);
    amount.required = credits || days;
    amount.disabled = !amount.required;
    amount.min = credits ? -Math.min(1000000, Math.max(0, u.Credits)) : 0;
    amount.max = days ? 3650 : 1000000;
    amount.value = "";
    $("#amount-field span").textContent = credits
      ? "增减次数（负数为扣除）"
      : "从今天起计算的赠送天数（0 为结束赠送）";
  }
  action.onchange = amountMode;
  amountMode();
  form.onsubmit = (e) => {
    e.preventDefault();
    const key = action.value,
      n = Number(amount.value);
    if (key === "credits" && n === 0) {
      $("#detail-note").textContent = "请输入非零的调整次数";
      return;
    }
    const body = {
      User: u.User,
      Action: key,
      Value: amount.disabled ? 0 : n,
      Reason: $("#reason").value.trim(),
      RequestID: crypto.randomUUID(),
      Previous: {
        Credits: u.Credits,
        GrantUntil: u.GrantUntil,
        Disabled: u.Disabled,
        BenefitsPaused: u.BenefitsPaused,
      },
    };
    let consequence =
      key === "credits"
        ? "余额将变为 " + num(u.Credits + n) + " 次"
        : key === "memberDays"
          ? "赠送期限将设为从今天起 " + n + " 天"
          : labels[key];
    if (!number.disabled) {
      const old = u.LifetimeNumber || 0;
      body.Previous.LifetimeNumber = old;
      if (number.value) {
        const next = Number(number.value);
        if (!Number.isInteger(next) || next < 1 || next > 999999 || (number.required && next === old)) {
          $("#detail-note").textContent = next === old && old ? "新编号与当前编号相同" : "请输入 000001 至 999999 之间的编号";
          return;
        }
        body.LifetimeNumber = next;
        consequence += " · " + (old && old !== next ? cardNumber(old) + " → " : "") + cardNumber(next);
      } else {
        consequence += old ? " · 沿用 " + cardNumber(old) : " · 自动分配编号";
      }
    }
    $("#detail-note").textContent = "";
    form.hidden = true;
    const box = $("#confirm-box");
    box.innerHTML =
      '<div class="confirm"><h3>' +
      esc(u.User) +
      "</h3><p>" +
      consequence +
      '</p><button id="apply" class="primary">确认变更</button> <button id="back">返回编辑</button></div>';
    $("#back").onclick = () => {
      box.replaceChildren();
      form.hidden = false;
    };
    $("#apply").onclick = async (e) => {
      const b = e.currentTarget;
      b.disabled = true;b.dataset.pending="true";$("#close").disabled=true;
      $("#back").disabled = true;
      try {
        await request("customer", body);
        if (selected === u.User) {
          await openAccount(u.User);
          $("#detail-note").textContent = "已保存变更";
        }
        if (section === "accounts") await loadRows();
      } catch (err) {
        $("#detail-note").textContent = err.message;
        b.disabled = false;
        $("#back").disabled = false;
      } finally { delete b.dataset.pending;$("#close").disabled=false }
    };
  };
}
async function openAccount(name,panel="summary") {
  const version = ++detailVersion;
  selected = name;
  $("#detail-title").textContent = name;
  $("#profile").innerHTML=loadingPanel("正在读取账号…");
  $("#detail-note").textContent = "";
  if (!$("#detail").open) $("#detail").showModal();
  try {
    const u = await request("accounts/" + encodeURIComponent(name));
    if (version === detailVersion && $("#detail").open) profile(u,panel);
  } catch (e) {
    if (version === detailVersion) $("#profile").textContent = e.message;
  }
}
$("#close").onclick = () => $("#detail").close();
$("#detail").onclose = () => {
  selected = "";
  detailVersion++;
};
function contactFields(prefix){
  const group=prefix==="group";
  return `
      <label>字段标题<input id="${prefix}Title" maxlength="32" placeholder="${group?"例如 群号、入群口令":"例如 微信号、客服邮箱"}"></label>
      <label>字段内容<input id="${prefix}Value" maxlength="256" placeholder="用户可一键复制此内容"></label>
      <label>补充说明（选填）<textarea id="${prefix}Text" rows="3" maxlength="500" placeholder="${group?"例如 入群步骤或验证要求":"例如 服务时间或添加好友时的备注"}"></textarea></label>
      <label>图片或二维码<input id="${prefix}Image" type="file" accept="image/png,image/jpeg"></label>
      <img alt="图片预览" id="${prefix}Preview" style="max-width:180px;max-height:180px" hidden>
      <button type="button" id="${prefix}Clear" hidden>移除图片</button>
      <p>支持 PNG、JPEG，最长边 2048 像素，最大 650 KB。内容、说明和图片均留空时隐藏对应入口。</p>
  `;
}
function contactImage(form,prefix,initial){
  const previewImage=$("#"+prefix+"Preview"),clear=$("#"+prefix+"Clear"),input=$("#"+prefix+"Image");
  let image=initial||null;
  function preview(){
    previewImage.hidden=clear.hidden=!image;
    if(image)previewImage.src="data:image/"+(image.startsWith("iVBOR")?"png":"jpeg")+";base64,"+image;
    else previewImage.removeAttribute("src");
  }
  preview();
  clear.onclick=()=>{image=null;input.value="";preview()};
  input.onchange=async e=>{
    const file=e.target.files[0];if(!file)return;
    input.disabled=true;
    try{
      if(file.size>650000||!["image/jpeg","image/png"].includes(file.type))throw Error("请选择 650 KB 以内的 PNG 或 JPEG 图片");
      form.querySelectorAll("button").forEach(b=>b.disabled=true);
      const data=await new Promise((resolve,reject)=>{const r=new FileReader();r.onload=()=>resolve(r.result);r.onerror=reject;r.readAsDataURL(file)});
      const img=new Image();img.src=data;await img.decode();
      if(Math.max(img.width,img.height)>2048)throw Error("图片最长边不能超过 2048 像素");
      image=data.split(",")[1];preview();
    }catch(err){msg(err.message||"图片读取失败");e.target.value=""}
    finally{input.disabled=false;form.querySelectorAll("button").forEach(b=>b.disabled=false)}
  };
  return ()=>image;
}
function memberGroupPanel(a){
  $("#view").insertAdjacentHTML("beforeend",`
    <form id="memberGroup" class="panel" style="margin-top:24px">
      <h2>普通 Pro 会员群</h2>
      <p>仅有效期内的普通 Pro 可查看，包括获赠的限时会员。永久 Pro 单独显示下方的专属客服。</p>
      ${contactFields("group")}
      <button type="submit" class="primary">保存会员群</button>
    </form>`);
  const form=$("#memberGroup"),selectedImage=contactImage(form,"group",a.Image);
  $("#groupTitle").value=a.ContactTitle||"";
  $("#groupValue").value=a.ContactValue||"";
  $("#groupText").value=a.Text||"";
  form.onsubmit=e=>{
    e.preventDefault();
    const ContactTitle=$("#groupTitle").value.trim(),ContactValue=$("#groupValue").value.trim();
    if(!!ContactTitle!==!!ContactValue)return msg("请同时填写字段标题和内容，或同时留空");
    const body={Revision:a.Revision,ContactTitle,ContactValue,Text:$("#groupText").value.trim(),Image:selectedImage()};
    const visible=body.Text||body.ContactValue||body.Image;
    workspaceForm("普通 Pro 会员群","<p>"+(visible?"更新普通 Pro 会员页的入群方式。":"隐藏普通 Pro 会员群入口。")+"永久 Pro 专属客服和上架状态保持不变。</p><button class='primary'>确认保存</button>",()=>request("member-group",body));
  };
}
function permanentPanel(a,android,apple) {
  const price=apple.Regular?"¥798":"¥498，符合条件的月卡或季卡老用户 ¥468，年卡老用户 ¥318";
  const channels=[
    {key:"android",name:"安卓",sale:android,copy:"支付宝买断 ¥798。",note:"已发起的支付仍可完成。"},
    {key:"apple",name:"苹果",sale:apple,copy:"App Store 中国大陆买断 "+price+"。",note:"下架不影响已购权益。"}
  ];
  $("#view").insertAdjacentHTML("beforeend",`
    <section id="campaign" class="panel" style="margin-top:24px">
      ${channels.map(({key,name,sale,copy,note})=>`
        <h2>${name} · 永久 Pro　<span class="badge${sale.Hidden?" stop":""}">${sale.Hidden?"已下架":"已上架"}</span></h2>
        <p>${copy}${note}</p>
        <button type="button" id="${key}Lifetime">${sale.Hidden?"上架":"下架"}${name}买断</button>
        <hr>`).join("")}
      <form id="permanentContact">
        <h3>永久会员专属客服</h3>
        ${contactFields("support")}
        <button type="submit" class="primary">保存专属客服</button>
      </form>
    </section>`);
  const form=$("#permanentContact");
  let edited=false;
  form.oninput=()=>{edited=true};
  $("#supportClear").addEventListener("click",()=>{edited=true});
  for (const {key,name,sale,copy} of channels) {
    $("#"+key+"Lifetime").onclick=()=>{
      const action=sale.Hidden?"上架":"下架";
      const detail=sale.Hidden?copy:"停止新购，已购和获赠的权益保持有效。";
      const warning=edited?'<p>确认后，未保存的客服修改会丢失。</p>':"";
      workspaceForm(action+name+"永久 Pro","<p>仅修改"+name+"买断入口，立即生效。"+detail+"</p>"+warning+'<button class="primary">确认'+action+'</button>',
        ()=>request(key+"-lifetime",{Hidden:!sale.Hidden,Revision:sale.Revision}));
    };
  }
  $("#supportTitle").value=a.ContactTitle||"";
  $("#supportValue").value=a.ContactValue||"";
  $("#supportText").value=a.Text||"";
  const oldWechat=/^微信号?\s*[:：•·]\s*([a-zA-Z0-9_-]+)$/.exec((a.Text||"").trim());
  if(!a.ContactValue && oldWechat){
    $("#supportTitle").value="微信号";
    $("#supportValue").value=oldWechat[1];
    $("#supportText").value="";
  }
  const selectedImage=contactImage(form,"support",a.Image);
  form.onsubmit=e=>{
    e.preventDefault();
    const ContactTitle=$("#supportTitle").value.trim(),ContactValue=$("#supportValue").value.trim();
    if(!!ContactTitle!==!!ContactValue)return msg("请同时填写字段标题和内容，或同时留空");
    const body={Revision:a.Revision,ContactTitle,ContactValue,Text:$("#supportText").value.trim(),Image:selectedImage()};
    const visible=body.Text||body.ContactValue||body.Image;
    workspaceForm("永久会员专属客服","<p>"+(visible?"更新":"隐藏")+"永久会员专属客服入口。买断上架状态保持不变。</p><button class='primary'>确认保存</button>",()=>request("permanent-contact",body));
  };
}

function policy(s) {
  const config = s.policy;
  $("#view").innerHTML =
    '<form id="rules"><label class="toggle"><input id="enforced" type="checkbox">执行全局额度限制 <span id="quota-state" class="badge"></span></label><p id="quota-help" class="context-note" aria-live="polite"></p><div class="plans">' +
    ["Free"]
      .map(
        (group, i) =>
          '<section class="panel"><h2>' +
          ["普通账号", "有效会员"][i] +
          "</h2>" +
          [
            ["Daily", "每日发送上限"],
            ["Period", i ? "会员期限内发送上限" : "累计发送上限"],
            ["Devices", "绑定设备上限"],
          ]
            .map(
              ([k, n]) =>
                '<div class="limit"><label>' +
                n +
                '<input type="number" min="0" max="' +
                { Daily: 1000000, Period: 100000000, Devices: 10000 }[k] +
                '" step="1" required id="' +
                group +
                k +
                '"></label><label class="toggle"><input type="checkbox" id="' +
                group +
                k +
                'All">不限</label></div>',
            )
            .join("") +
          "</section>",
      )
      .join("") +
    '<section class="panel"><h2>Sharkode Pro</h2><p>月付、季付和年付权益相同。会员有效期内，发送和绑定设备均不限。</p></section></div><section class="panel"><h2>免费账号 · AI 任务提醒</h2><p>北京时间每天零点重置。每个账号同一事件只记一次，Pro 不限。任务进行中的状态更新不计次。</p><label class="toggle"><input type="checkbox" id="TaskRemindersProOnly">全部仅限 Pro</label><div id="taskRules"></div></section><section class="panel"><h2>其他功能</h2><label class="toggle"><input type="checkbox" id="PrivacyProOnly">隐私屏仅限 Pro</label><label class="toggle"><input type="checkbox" id="FullscreenProOnly">全屏模式仅限 Pro</label><div class="limit"><label>文件上传<select id="uploadMode"><option value="free">不限</option><option value="daily">每日限次</option><option value="off">仅 Pro</option></select></label><input id="uploadDaily" type="number" min="1" max="1000000" required aria-label="文件上传每日次数"></div><p>按免费账号每天成功保存的文件数计算，北京时间零点重置。Pro 不限。每日限次需要新版电脑端，全屏限制需要支持对应策略的手机端。普通整屏观看不受影响。</p><p>多显示器切换对所有账号开放。隐私屏始终需要电脑端授权。</p></section><button class="primary">保存全局规则</button></form>';
  memberGroupPanel(s.memberGroup||{Revision:0});
  permanentPanel(s.permanentContact,s.androidSale,s.appleSale);
  friendsPanel();
  const rules=$("#rules");
  const modes={"":"所有用户可用",pro:"仅 Pro 会员可用",off:"所有用户禁用"};
  const relay=document.createElement("section");
  relay.className="panel";
  relay.innerHTML='<h2>官方画面中转</h2><p>官方画面中转权限与用户自建节点分别设置。</p>'+
    Object.entries(modes).map(([value,title])=>'<label class="relay-choice"><input type="radio" name="relayMode" value="'+value+'"><span>'+title+'<small>'+({"":"保持当前兼容性，所有账号均可回退。",pro:"仅有效 Pro 可使用官方中转，独立设置私有节点权限。",off:"所有账号停用官方中转，仍可直连或使用获准的私有节点。"}[value])+'</small></span></label>').join("")+
    '<p>只限制画面。登录、绑定、直连协商和控制指令保持可用。旧版可能反复重连，两端均为旧版的未标记截图可能仍有流量。</p>';
  const save=rules.querySelector("button.primary");
  rules.insertBefore(relay,save);
  for(const radio of relay.querySelectorAll("input"))radio.checked=radio.value===(config.RelayMode||"");
  const sky=document.createElement("section");
  sky.className="panel";
  sky.innerHTML='<h2>Skydive 实时传音</h2><label class="toggle"><input type="checkbox" id="SkydiveProOnly">Skydive 实时传音仅限 Pro</label><p>关闭时，所有账号均可使用。开启后，仅 Pro 会员可以进入实时传音。普通语音指令不受影响。</p><p>手机端须支持此策略。安卓从 0.8.47 起支持，旧版客户端不受此限制。</p>';
  rules.insertBefore(sky,save);
  const nodePolicy=document.createElement("section");
  nodePolicy.className="node-policy";
  nodePolicy.innerHTML='<h2>私有中转</h2><p>用户自备服务器，按账号限制可绑定的节点数。每次连接只使用选中的一台。</p>';
  relay.append(nodePolicy);
  const nodeTiers=["Free","Pro"].map((tier,i)=>{
    const title=i?"Pro 会员":"免费用户",key="PrivateRelay"+tier;
    const oldOn=!["off",i?"free":"pro"].includes(config.PrivateRelayMode);
    const oldLimit=config[key]||(i?16:1);
    const row=document.createElement("div");
    row.className="node-tier";
    row.innerHTML='<label><input type="checkbox" role="switch">'+title+'</label>'+
      '<label>每个账号<input type="number" min="1" max="100" step="1" required aria-label="'+title+'私有节点上限">台</label>';
    const [on,limit]=row.querySelectorAll("input");
    on.checked=oldOn;
    limit.value=oldLimit;
    on.onchange=()=>{if(!on.checked&&!limit.validity.valid)limit.value=oldLimit;limit.disabled=!on.checked;};
    on.onchange();
    nodePolicy.append(row);
    return {title,key,on,limit,oldOn,oldLimit};
  });
  nodePolicy.insertAdjacentHTML("beforeend","<p>每组可设 1–100 台。调低上限后按绑定顺序保留可用节点，超出的配置不删除。停用后不再签发新凭证，已建立的连接可能继续。</p>");
  const panels=Array.from(rules.querySelectorAll(":scope > section"));
  const quotaPanel=document.createElement("div");
  rules.prepend(quotaPanel);
  quotaPanel.append($("#enforced").parentElement,$("#quota-help"),rules.querySelector(".plans"));
  const tabs=[
    ["quota","基础额度",quotaPanel],["skydive","Skydive 实时传音",sky],["relay","智能中转",relay],["tasks","AI 提醒",panels[0]],["files","文件与屏幕",panels[1]],
    ["permanent","永久 Pro",$("#campaign")],["group","会员群",$("#memberGroup")],["friends","邀请好友",$("#friend-settings")]
  ];
  const bar=document.createElement("div");
  bar.className="policy-tabs";bar.setAttribute("role","group");bar.setAttribute("aria-label","权益分类");
  $("#view").prepend(bar);
  function showPolicyTab(key){
    for(const [name,,node] of tabs){
      node.hidden=name!==key;
      bar.querySelector('[data-policy="'+name+'"]').setAttribute("aria-pressed",String(!node.hidden));
    }
    rules.hidden=!rules.contains(tabs.find(t=>t[0]===key)[2]);
    sessionStorage.setItem("sharkode.policy.tab",key);
    const hash=key==="skydive"?"#policy/skydive":"#policy";
    if(location.hash!==hash)history.replaceState(null,"",hash);
  }
  for(const [name,label,node] of tabs){
    const b=document.createElement("button");b.textContent=label;b.dataset.policy=name;
    b.onclick=()=>showPolicyTab(name);bar.append(b);
    node.addEventListener("invalid",()=>showPolicyTab(name),true);
  }
  const saved=location.hash==="#policy/skydive"?"skydive":sessionStorage.getItem("sharkode.policy.tab");
  showPolicyTab(tabs.some(t=>t[0]===saved)?saved:"quota");

  const features = {PrivacyProOnly:"隐私屏", FullscreenProOnly:"全屏模式", SkydiveProOnly:"Skydive 实时传音"};
  for (const key of Object.keys(features)) $("#"+key).checked = config[key];
  const upload=$("#uploadMode"),count=$("#uploadDaily");
  const oldUpload=config.FileUploadProOnly?0:config.FileUploadDaily||-1;
  upload.value=oldUpload===0?"off":oldUpload>0?"daily":"free";
  count.value=oldUpload>0?oldUpload:5;
  upload.onchange=()=>{count.disabled=count.hidden=upload.value!=="daily"};
  upload.onchange();
  const names={Input:"需要补充信息",Approval:"等待审批",Completed:"本轮回复或任务完成",Failure:"任务失败"};
  const keys=Object.keys(names),all=$("#TaskRemindersProOnly");
  const previous=k=>config.CustomTasks?config.Tasks[k]:config.TaskRemindersProOnly?0:-1;
  const mode=k=>$("#mode"+k),daily=k=>$("#daily"+k);
  const update=()=>{
    all.checked=keys.every(k=>mode(k).value==="off");
    for(const k of keys)daily(k).hidden=daily(k).disabled=mode(k).value!=="daily";
  };
  for(const k of keys){
    $("#taskRules").insertAdjacentHTML("beforeend",'<div class="limit"><label>'+names[k]+'<select id="mode'+k+'"><option value="off">仅 Pro</option><option value="daily">每日限次</option><option value="free">不限</option></select></label><input aria-label="'+names[k]+'每日次数" type="number" min="1" max="1000000" required id="daily'+k+'"></div>');
    mode(k).value=previous(k)<0?"free":previous(k)===0?"off":"daily";
    daily(k).value=previous(k)>0?previous(k):5;mode(k).onchange=update;
  }
  all.onchange=()=>{for(const k of keys)mode(k).value=all.checked?"off":"free";update()};update();
  const toggle=$("#enforced"),state=$("#quota-state"),help=$("#quota-help");
  function showQuotaState(){
    state.textContent=(toggle.checked?"开启":"关闭")+(toggle.checked!==config.Enforced?" · 未保存":"");
    state.className="badge "+(toggle.checked?"live":"hold");
    help.textContent=toggle.checked?"仅限制普通账号的发送和新增设备。Pro 不限。":"普通账号与会员均不限制发送次数和新增绑定设备数。发送仍计数，账号停用及设备撤销仍有效。";
  }
  toggle.checked=config.Enforced;toggle.setAttribute("aria-describedby","quota-help");
  toggle.onchange=showQuotaState;showQuotaState();
  for (const g of ["Free"])
    for (const k of ["Daily", "Period", "Devices"]) {
      const check = $("#" + g + k + "All"),
        input = $("#" + g + k);
      check.checked = config[g][k] === -1;
      input.value = config[g][k] === -1 ? "" : config[g][k];
      input.disabled = check.checked;
      check.onchange = () => {
        input.disabled = check.checked;
        if (!input.disabled) input.focus();
      };
    }
  $("#rules").onsubmit = async (e) => {
    e.preventDefault();
    const button = e.submitter;
    const body = { Member:{Daily:-1,Period:-1,Devices:-1}, Previous: config, Enforced: $("#enforced").checked };
    for (const g of ["Free"]) {
      body[g] = {};
      for (const k of ["Daily", "Period", "Devices"])
        body[g][k] = $("#" + g + k + "All").checked ? -1 : Number($("#" + g + k).value);
    }
    const differences=[];
    const [freeOn,proOn]=nodeTiers.map(t=>t.on.checked);
    body.PrivateRelayMode=freeOn?(proOn?"":"free"):(proOn?"pro":"off");
    for(const {title,key,on,limit,oldOn,oldLimit} of nodeTiers){
      const n=limit.valueAsNumber;
      if(!Number.isInteger(n)||n<1||n>100){showPolicyTab("relay");msg("每个账号可设 1–100 台私有节点");return}
      body[key]=n;
      const format=(enabled,value)=>enabled?value+" 台":"停用（保留 "+value+" 台）";
      if(on.checked!==oldOn||n!==oldLimit)differences.push([title+" · 私有中转",format(oldOn,oldLimit),format(on.checked,n)]);
    }
    body.RelayMode=rules.elements.relayMode.value;
    if(body.RelayMode!==(config.RelayMode||""))differences.push(["智能中转",modes[config.RelayMode||""],modes[body.RelayMode]]);
    body.CustomTasks=true;body.Tasks={};body.TaskRemindersProOnly=all.checked;
    const describe=n=>n<0?"不限":n===0?"仅 Pro":"每日 "+n+" 次";
    body.FileUploadProOnly=upload.value==="off";
    body.FileUploadDaily=upload.value==="daily"?Number(count.value):0;
    const nextUpload=body.FileUploadProOnly?0:body.FileUploadDaily||-1;
    if(oldUpload!==nextUpload)differences.push(["文件上传",describe(oldUpload),describe(nextUpload)]);
    for(const k of keys){
      const n=body.Tasks[k]=mode(k).value==="free"?-1:mode(k).value==="off"?0:Number(daily(k).value);
      if(n!==previous(k))differences.push([names[k],describe(previous(k)),describe(n)]);
    }
    for (const [key,label] of Object.entries(features)) {
      body[key] = $("#"+key).checked;
      if (body[key] !== config[key]) differences.push([label, config[key] ? "仅 Pro" : "所有账号", body[key] ? "仅 Pro" : "所有账号"]);
    }
    if(body.Enforced!==config.Enforced)differences.push(["额度限制",config.Enforced?"执行":"不执行",body.Enforced?"执行":"不执行"]);
    for(const [g,title] of [["Free","普通账号"]])for(const [k,label] of [["Daily","每日发送"],["Period","期限发送"],["Devices","绑定设备"]]){
      if(body[g][k]!==config[g][k])differences.push([title+" · "+label,quota(config[g][k]),quota(body[g][k])]);
    }
    if(!differences.length){msg("规则没有变化");return}
    workspaceForm("确认权益规则变更",'<p>保存后将对相应账号生效。</p><dl class="revision">'+differences.map(([name,old,value])=>'<div><dt>'+name+'</dt><dd>'+old+' → <strong>'+value+'</strong></dd></div>').join('')+'</dl><button class="primary">确认保存</button>',()=>request("policy",body));
  };
}
function offers(s) {
  $("#view").innerHTML =
    '<section class="panel"><h2>签发会员礼品码</h2><p>' +
    (!s.offersReady
      ? "尚未配置 App Store Connect 凭证。凭证就绪后可生成和下载。"
      : s.storeEnvironment === "Sandbox"
        ? "当前为沙盒环境"
        : "正式礼品码 · 免费领取完整会员期，到期不自动续费。每批至少 500 个，每个码限用一次。") +
    '</p><form id="offers"><fieldset ' +
    (s.offersReady ? "" : "disabled") +
    '><label>商品类型<select id="kind"><option value="member">会员订阅</option></select></label><label>赠送期限<select id="offer"><option value="monthly">一个月会员</option><option value="quarterly">三个月会员</option><option value="yearly">一年会员</option></select></label><label>数量<input id="count" type="number" min="500" max="25000" required value="500"></label><label>到期日期<input type="date" id="expiry" required></label><button class="primary">生成礼品码</button></fieldset></form></section><section class="panel batch"><h2>下载已生成的批次</h2><label>商品类型<select id="download-kind"><option value="member">会员订阅</option></select></label><label>批次 ID<input id="batch" placeholder="输入 App Store Connect 批次 ID"></label><button id="download">下载 CSV</button></section>';
  const updateDownload=()=>$("#download").disabled=!s.offersReady||!/^[a-zA-Z0-9_-]{1,120}$/.test($("#batch").value.trim());
  $("#batch").oninput=updateDownload;updateDownload();
  $("#download").onclick = () => {
    const id = $("#batch").value.trim();
    if (!/^[a-zA-Z0-9_-]{1,120}$/.test(id)) {
      msg("请输入批次 ID");
      return;
    }
    location.href = "api/offers/" + $("#download-kind").value + "/" + id;
  };
  $("#offers").onsubmit = async (e) => {
    e.preventDefault();
    const b = e.submitter;
    b.disabled = true;
    try {
      const out = await request("offers", {
        Type: $("#kind").value,
        Offer: $("#offer").value,
        Count: Number($("#count").value),
        Expiry: $("#expiry").value,
      });
      $("#batch").value = out.id;$("#download-kind").value=$("#kind").value;updateDownload();
      msg("批次已生成");
    } catch (e) {
      msg(e.message);
    } finally {
      b.disabled = false;
    }
  };
}
function emailAccessPanel(data) {
  const enabled=data.enabled, ready=data.deliveryReady;
  $("#view").innerHTML='<section class="panel"><h2>邮箱验证码</h2><p>首次验证邮箱会创建账号。再次验证同一邮箱即可登录。</p><p><span class="badge '+(enabled?'live':'hold')+'">'+(enabled?'入口已开启':'入口已关闭')+'</span> <span class="badge '+(ready?'live':'hold')+'">'+(ready?'外发通道已配置':'外发通道未就绪')+'</span></p><p>'+(enabled && ready?'手机可以申请验证码。':enabled?'外发通道就绪后，手机才能申请验证码。':'手机仍显示「使用邮箱继续」，点击后会提示暂不可用。')+'</p><button id="email-access-change" type="button">'+(enabled?'关闭邮箱登录':'开启邮箱登录')+'</button></section>';
  $("#email-access-change").onclick=()=>workspaceForm(enabled?'关闭邮箱登录':'开启邮箱登录',
    '<p>'+(enabled?'关闭后，尚未使用的登录验证码立即失效。已登录的设备不受影响。':ready?'用户将可以通过邮箱验证码创建账号或登录。':'可以先开启入口。外发通道就绪前，用户仍无法使用邮箱登录。')+'</p><button type="submit">确认'+(enabled?'关闭':'开启')+'</button>',
    async()=>{await request("email-access",{enabled:!enabled,revision:data.revision});});
}
function mailPanel(data) {
  $("#view").innerHTML = '<div class="metrics">' + metric("已确认订阅",data.active) + metric("等待确认",data.pending) + metric("队列中",data.waiting) + '</div><section class="panel"><h2>发送产品通讯</h2><p id="mail-state"></p><form id="mail-compose"><label>邮件主题<input name="title" required maxlength="110"></label><label>正文（支持 ## 小标题、- 列表和 **加粗**）<textarea name="body" rows="6" required maxlength="3500"></textarea></label><button type="submit">预览邮件</button></form><div id="mail-review"></div></section>';
  const contacts=document.createElement("section");contacts.className="panel";
  contacts.innerHTML="<h2>订阅邮箱</h2><table><thead><tr><th>邮箱</th><th>确认状态</th><th>登记日期</th></tr></thead><tbody></tbody></table><button type=button>查看更多</button>";
  const body=contacts.querySelector("tbody"),more=contacts.querySelector("button");let after="";
  function add(page){for(const row of page.rows||[]){const tr=body.insertRow();for(const value of [row.email,row.state,date(row.requested)])tr.insertCell().textContent=value;}after=page.next||"";more.hidden=!after;}
  add(data);more.onclick=async()=>{more.disabled=true;try{add(await request("mail?after="+encodeURIComponent(after)))}catch(e){msg(e.message)}finally{more.disabled=false}};
  $("#view").querySelector(".metrics").after(contacts);
  const sources=document.createElement("section");
  sources.className="panel";sources.innerHTML="<h2>已确认订阅来源</h2>"+(Object.entries(data.sources||{}).map(([key,n])=>"<p>"+esc(key)+" · "+num(n)+"</p>").join("")||"<p>尚无已确认订阅</p>");
  $("#view").append(sources);
  $("#mail-state").textContent = data.ready ? "仅向已确认订阅的地址发送，每封邮件附退订入口。" : (data.confirmReady?"订阅确认邮件已启用。营销群发尚未开启。":"确认邮件与营销群发尚未启用。");
  const form = $("#mail-compose"), review = $("#mail-review");
  let generation=0;
  form.onsubmit = async event => {
    event.preventDefault();
    const title=form.elements.title.value.trim(), body=form.elements.body.value.trim();
    if(!title || !body)return;
    const current=++generation,id=crypto.randomUUID();review.innerHTML=loadingPanel("正在生成邮件预览…");
    let preview,fresh;
    try{[preview,fresh]=await Promise.all([request("mail/preview",{title,body}),request("mail")])}catch(e){if(current===generation)review.textContent=e.message;return}
    if(current!==generation)return;
    const frame=document.createElement("iframe"),reason=document.createElement("p"),send=document.createElement("button");
    frame.title="收件人邮件预览";frame.setAttribute("sandbox","");frame.srcdoc=preview.html;frame.style.cssText="width:100%;height:420px;border:0;border-radius:12px";
    send.textContent="确认发送给 "+num(fresh.active)+" 位订阅者";send.disabled=!fresh.ready||!fresh.active;
    reason.textContent=[!fresh.ready?"批量发信通道尚未启用。":"",!fresh.active?"目前还没有已确认订阅的收件人。":"",fresh.ready&&fresh.active?"点击确认后才会加入队列。":""].filter(Boolean).join(" ");
    review.replaceChildren(frame,reason,send);
    send.onclick = async () => {
      send.disabled = true;
      try {
        const result = await request("mail",{id,title,body});
        review.replaceChildren(); form.reset(); msg("已加入邮件队列 · " + result.queued + " 位订阅者");
      } catch(error) {msg(error.message);send.disabled=false;}
    };
  };
  form.oninput = () => {generation++;review.replaceChildren()};
}
const productTabs = $("#product-tabs");
productTabs.onclick = event => {
  const key=event.target.dataset.product;
  if(key) location.hash=key;
};
async function route() {
  clearTimeout(timer);
  const v = ++epoch;
  listing++;
  section = location.hash==="#policy/skydive"?"policy":location.hash.slice(1);
  $("#view").replaceChildren();document.dispatchEvent(new Event("sharkode:section"));
  if (!identity) return;
  if (!visibleSections().includes(section)) section = visibleSections()[0];
  $("#view").dataset.section=section;
  const product=["phone-announcement","updates","email-access"].includes(section);
  productTabs.hidden=!product;
  for(const tab of productTabs.children)tab.setAttribute("aria-pressed",String(tab.dataset.product===section));
  ledgerRoute(section);
  $("#heading").textContent = product?"产品设置":nav[section];
  document
    .querySelectorAll(".rail nav a")
    .forEach((a) => a.toggleAttribute("aria-current", a.hash === "#" + (product?"phone-announcement":section)));
  msg("");
  $("#refresh").hidden=["offers","policy","overview","routes","settings","sponsors"].includes(section);
  if(Object.hasOwn(recordConfig,section)){records(section);return;}
  if (section === "accounts") {
    accounts();
    return;
  }
  $("#view").innerHTML=loadingPanel("正在载入…");
  try {
    if(section==="friends"){
      const data=await request("friends");
      if(v===epoch) friendActivity(data);
      return;
    }
    if(section==="settings"){ledgerSettings();return;}
    if(section==="sponsors"){
      const data=await request("sponsors?"+new URLSearchParams(ledgerPeriod||lastDays(span)));
      if(v===epoch) sponsorPanel(data);
      return;
    }
    if(section==="support"){
      const rows=await request("support"); if(v!==epoch)return;
      $("#view").innerHTML='<section class="panel"><h2>待回复</h2><p>按收到时间处理，最多展示最早的 100 条。手机反馈可在此回复，用户可在 App 内查看。</p>'+rows.map(r=>'<article><small>'+esc(date(r.At))+'</small><h3>'+esc(r.Email)+'</h3><p style="white-space:pre-wrap;overflow-wrap:anywhere">'+esc(r.Message)+ '</p>'+Array.from({length:r.Images||0},(_,i)=>'<a target="_blank" rel="noopener" href="api/support/image?key='+encodeURIComponent(r.ID+'/'+i)+'">图片 '+(i+1)+'</a> ').join('')+(r.Owner?'<textarea maxlength="2000" aria-label="回复内容">'+esc(r.Reply||'')+'</textarea><button type="button" data-reply="'+esc(r.ID)+'">保存回复</button>':'')+'<button type="button" data-close-ticket="'+esc(r.ID)+'">关闭请求</button></article>').join("")+(rows.length?'':'<p class="empty">没有待处理的请求</p>')+'</section>';
      for(const btn of $("#view").querySelectorAll("[data-reply]"))btn.onclick=async()=>{const Reply=btn.previousElementSibling.value.trim();if(!Reply)return;btn.disabled=true;try{await request("support",{ID:btn.dataset.reply,Reply});msg("回复已保存")}catch(e){msg(e.message)}finally{btn.disabled=false}};
      for(const btn of $("#view").querySelectorAll("[data-close-ticket]"))btn.onclick=async()=>{if(!confirm("确认关闭该请求？手机用户仍可查看已保存的回复，附件将被删除。"))return;btn.disabled=true;try{await request("support",{ID:btn.dataset.closeTicket});await route()}catch(e){btn.disabled=false;msg(e.message)}};
      return;
    }
    if(section==="team"||section==="editorial"){const rows=await request(section);if(v===epoch)(section==="team"?teamPanel:editorialPanel)(rows);return;}
    if(section==="phone-announcement"){
      const [n,push]=await Promise.all([request(section),request("system-push")]);if(v!==epoch)return;
      $("#view").innerHTML='<section class="panel"><h2>系统通知</h2><p>'+ (n.active?'展示中':'展示已关闭') +' · 用于维护、服务变更和版本说明，可说明新增、调整或下架的功能。可仅在 App 内展示，也可同时通知已订阅设备。展示频率：'+(n.frequency==="launch"?"每次重新启动":"每版公告一次")+'。</p><article><h3>'+esc(n.title||"尚无公告")+'</h3><p style="white-space:pre-wrap">'+esc(n.body)+'</p></article><button class="primary" id="edit-announcement">编辑公告</button> '+(n.active?'<button id="withdraw-announcement">关闭展示</button>':'')+'</section>';
      const j=push.job;
      $("#view").insertAdjacentHTML("beforeend",'<section class="panel"><h2>锁屏通知</h2><p>已订阅设备 '+Number(push.subscribed)+' 台 · 苹果已接受 '+Number(j.Accepted)+' · 失败 '+Number(j.Failed)+' · 跳过 '+Number(j.Skipped)+'</p><button id="system-send" class="primary">向订阅设备发送</button></section>');
      const send=$("#system-send");send.disabled=!n.active||!push.subscribed||!!j.Revision;
      send.onclick=async()=>{if(!confirm("发送「"+n.title+"」给 "+push.subscribed+" 台订阅设备？"))return;send.disabled=true;try{await request("system-push",{Revision:n.revision});await route()}catch(e){msg(e.message);await route()}};
      $("#edit-announcement").onclick=()=>workspaceForm("系统通知",'<label>通知类型<select name="category">'+Object.entries({maintenance:"系统维护",release:"版本变动",service:"服务调整"}).map(([k,v])=>'<option value="'+k+'" '+(k===(n.category||"service")?"selected":"")+'>'+v+'</option>').join("")+'</select></label><label>标题<input name="title" maxlength="60" value="'+esc(n.title)+'"></label><label>正文格式<select name="format"><option value="plain">纯文本</option><option value="markdown" '+(n.markdown?'selected':'')+'>Markdown 富文本</option></select></label><label>正文<textarea name="body" rows="8" maxlength="1200">'+esc(n.markdown||n.body)+'</textarea></label><small>富文本支持 **粗体**、*斜体*、行内代码和换行。</small><label>应用内展示频率<select name="frequency"><option value="once">每版公告仅展示一次</option><option value="launch" '+(n.frequency==="launch"?'selected':'')+'>每次重新启动 App 展示一次</option></select></label><button value="draft">'+(n.active?'保存并关闭展示':'保存草稿')+'</button> <button class="primary" value="publish">仅在 App 内发布</button> <button value="push">发布并发送系统通知</button>',async(f,op)=>{
        const markdown=f.format==="markdown"?f.body:"";
        const body=markdown?markdown.replace(/\*\*([^*]+)\*\*|\*([^*]+)\*|`([^`]+)`/g,(_,bold,italic,code)=>bold||italic||code):f.body;
        return request("phone-announcement",{category:f.category,title:f.title,frequency:f.frequency,body,markdown,active:op!=="draft",push:op==="push",revision:n.revision});
      });
      const off=$("#withdraw-announcement");if(off)off.onclick=async()=>{off.disabled=true;try{await request("phone-announcement",{...n,active:false});await route()}catch(e){msg(e.message);off.disabled=false}};return;
    }
    if(section==="updates"){
      const platforms=["ios","macos","windows","android"], names=["iPhone","macOS","Windows","Android"];
      const rows=await Promise.all(platforms.map(p=>request("updates/"+p)));if(v!==epoch)return;
      const beijing=t=>t?new Date((t+28800)*1000).toISOString().slice(0,16):"";
      $("#view").innerHTML='<section class="panel"><h2>版本更新提醒</h2><p>各平台独立生效。强制更新会限制旧版连接，请先确认各地区均可下载。无法识别构建号的旧版会放行。</p>'+rows.map((n,i)=>{
        const state=!n.active?"未发布":n.startsAt>Date.now()/1000?"定时发布 · "+beijing(n.startsAt).replace("T"," ")+" 北京时间":"已发布";
        return '<article><h3>'+names[i]+'</h3><p>'+(n.version?esc(n.version)+' ('+n.build+')':'尚未设置')+' · '+state+(n.active?(n.minimumBuild?' · 强制更新，最低构建号 '+n.minimumBuild:' · 普通更新'):'')+'</p><button data-platform="'+i+'">管理提醒</button></article>';
      }).join("")+'</section>';
      $("#view").querySelectorAll("[data-platform]").forEach(b=>b.onclick=()=>{
        const i=Number(b.dataset.platform),n=rows[i],p=platforms[i];
        workspaceForm(names[i]+" 更新提醒",
          '<label>版本号<input name="version" required placeholder="1.0.4" value="'+esc(n.version)+'"></label>'+
          '<label>目标构建号<input name="build" type="number" min="1" max="99999999" required value="'+(n.build||"")+'"></label>'+
          '<label>更新方式<select name="mode"><option value="normal">普通更新 · 允许稍后</option><option value="force" '+(n.minimumBuild?'selected':'')+'>强制更新 · 旧版暂停连接</option></select></label>'+
          '<div id="release-limit"><label>最低可用构建号<input type="number" min="1" name="minimumBuild" placeholder="留空使用目标构建号" value="'+(n.minimumBuild||"")+'"></label><p>低于此构建号的已识别版本将无法新建远程连接。切回普通更新或撤回即可解除。</p></div>'+
          '<label>生效时间（北京时间，留空立即生效）<input name="startsAt" type="datetime-local" value="'+beijing(n.startsAt)+'"></label>'+
          (p==="android"?'<label>官网 APK 下载地址<input name="downloadURL" type="url" required placeholder="https://download.gateway.example.invalid/downloads/…" value="'+esc(n.downloadURL||"")+'"></label>':'')+
          '<label>更新说明<textarea name="notes" maxlength="900">'+esc(n.notes)+'</textarea></label><p>保存将替换该平台当前策略，定时发布前原策略也会停止。</p><button class="primary" value="publish">发布提醒</button> '+(n.active?'<button value="withdraw" formnovalidate>撤回提醒</button>':''),
          async(f,op)=>{
            const path="updates/"+p;
            if(op==="withdraw")return request(path,{...n,active:false});
            const build=Number(f.build),minimumBuild=f.mode==="force"?Number(f.minimumBuild||build):0;
            const startsAt=f.startsAt?Date.parse(f.startsAt+"+08:00")/1000:0;
            if(!Number.isInteger(startsAt)||minimumBuild>build)throw Error("请检查生效时间和最低构建号。");
            if(minimumBuild&&!confirm(names[i]+" 将于"+(startsAt>Date.now()/1000?beijing(startsAt).replace("T"," ")+" 北京时间":"保存后立即")+"限制构建号低于 "+minimumBuild+" 的版本。已确认新版可下载？"))throw Error("未发布，现有策略不变。");
            return request(path,{version:f.version,build,notes:f.notes,minimumBuild,startsAt,downloadURL:f.downloadURL||"",active:true,revision:n.revision});
          });
        const mode=$("#workspace-form select[name=mode]");
        mode.onchange=()=>{$("#release-limit").hidden=mode.value!=="force";$("#release-limit input").disabled=mode.value!=="force";};
        mode.onchange();
      });return;
    }
    if(section==="email-access"){const data=await request(section);if(v===epoch)emailAccessPanel(data);return;}
    if(section==="mail"){const data=await request("mail");if(epoch===v)mailPanel(data);return;}
    if(section==="voice-usage"){const data=await request(section);if(v===epoch)voicePanel(data);return;}
    if(section==="routes"){ledgerRoutes();return;}
    if(section==="overview"){await loadOverview();return;}
    const s = await request("configuration");
    if (epoch === v) ({ policy, offers })[section](s);
  } catch (e) {
    if (epoch === v) {
      $("#view").textContent = "";
      msg(e.message);
    }
  }
}
$("#refresh").onclick=route;
window.addEventListener("hashchange", route);
$("#logout").onclick = async () => {
  try {
    const r = await fetch("logout", { method: "POST", headers: { "X-Sharkode-Admin": "1" } });
    if (!r.ok) throw Error("退出失败");
    location.replace("./");
  } catch (e) {
    msg(e.message);
  }
};
request("me").then(account=>{
 identity=account;
 $("#operator-name").textContent=roleNames[account.Role]+" · "+account.Name;
 document.querySelectorAll(".rail nav a").forEach(a=>a.hidden=!visibleSections().includes(a.hash.slice(1)));
 document.querySelectorAll(".rail nav small").forEach(label=>{
   let next=label.nextElementSibling;
   while(next?.tagName==="A" && next.hidden)next=next.nextElementSibling;
   label.hidden=next?.tagName!=="A";
 });
 route();
}).catch(e=>msg(e.message));

async function friendsPanel() {
  const anchor=$("#campaign");
  if(!anchor)return;
  const box=document.createElement("section");
  box.className="panel";
  box.style.marginTop="24px";
  box.id="friend-settings";anchor.after(box);
  box.innerHTML=loadingPanel("正在读取好友邀请…");
  async function refresh(){
    try{
      const {rules:p,list}=await request("friends");
      if(!box.isConnected)return;
      const fields=[
        ["Hours","注册后可填（小时）",1,720],["Minutes","有效观看（分钟）",1,1440],
        ["Guest","新人奖励（天）",0,365],["Host","邀请人奖励（天）",0,365],
        ["Bonus","首次付费加赠（天）",0,365]
      ];
      box.innerHTML='<h2>好友邀请　<span class="badge">'+(p.Enabled?'已开启':'已关闭')+'</span></h2>'+
        '<form><label class="toggle"><input name="Enabled" type="checkbox" '+(p.Enabled?'checked':'')+'>开放好友邀请</label>'+
        '<label>仅限测试账号（每行一个，留空向所有人开放）<textarea name="Testers" maxlength="1200">'+esc((p.Testers||[]).join("\n"))+'</textarea></label>'+
        '<p>每日、每月奖励人数和累计天数均不限。新人需绑定电脑、成功发送指令并累计观看。已填码的奖励按填写时的规则保留。关闭后暂停验证，已发奖励保留。</p>'+
        '<div class="plans">'+fields.map(([k,title,min,max])=>'<label>'+title+'<input required type="number" min="'+min+'" max="'+max+'" name="'+k+'" value="'+p[k]+'"></label>').join("")+
        '</div><button class="primary">保存邀请规则</button></form>'+
        '<p><a href="#friends">查看参与记录与奖励 →</a>　共 '+num(list.length)+' 条 · 待复核 '+num(list.filter(x=>x.State==="待复核").length)+' 条</p>';
      const form=box.querySelector("form");
      form.onsubmit=async e=>{
        e.preventDefault();
        const Rules={Revision:p.Revision,Enabled:form.elements.Enabled.checked,Testers:form.elements.Testers.value.trim().split(/\s+/).filter(Boolean)};
        for(const [k] of fields)Rules[k]=Number(form.elements[k].value);
        if(Rules.Enabled&&(!p.Enabled||p.Testers?.length&&!Rules.Testers.length)&&!confirm(Rules.Testers.length?"仅对测试名单开放并发放奖励？":"对所有用户开放好友邀请并发放奖励？"))return;
        try{await request("friends",{Rules});await refresh();msg("邀请规则已保存")}catch(err){msg(err.message)}
      };
    }catch(err){box.textContent=err.message}
  }
  await refresh();
}

// One inbound record per guest. Keep rewards tied to the original invitation terms.
function friendActivity({rules,list}) {
  const view=$("#view"), states=["全部","待复核","待验证","已生效","已拒绝"];
  let active="全部", pageNo=1, busy=false;
  const clock=seconds=>new Date(seconds*1000+8*3600000).toISOString().slice(0,16).replace("T"," ");
  const duration=s=>Math.floor(s/60)+" 分 "+s%60+" 秒";
  const sum=(rows,key)=>rows.reduce((total,x)=>total+x[key],0);
  const statusText=!rules.Enabled?"已关闭":rules.Testers?.length?"仅测试账号":"已开放";
  const root=document.createElement("div");
  root.className="friend-report";
  root.innerHTML=`<div class="panel-heading"><p><span class="badge ${rules.Enabled?'live':'hold'}">${statusText}</span>　按填码时间统计 · 北京时间</p>
    <a href="#policy">活动规则与奖励设置 →</a></div>
    <div class="friend-filter"><input type="search" aria-label="搜索邀请人或新人" placeholder="搜索邀请人或新人账号">
    <label>填写日期 <input type="date" aria-label="起始日期"></label>
    <label>至 <input type="date" aria-label="结束日期"></label><button data-reset>重置</button></div>
    <div class="ledger-stats"></div>
    <div class="policy-tabs" role="group" aria-label="参与状态"></div>
    <div class="ledger-table-scroll"><table><thead><tr><th>填码时间 ↓</th><th>邀请人 / 新人</th><th>验证进度</th>
    <th>奖励天数</th><th>状态与复核</th></tr></thead><tbody></tbody></table></div>${pagerHTML()}`;
  view.replaceChildren(root);
  const find=q=>root.querySelector(q);
  find("a").onclick=()=>sessionStorage.setItem("sharkode.policy.tab","friends");
  const [query,start,end]=root.querySelectorAll(".friend-filter input");
  const pager=bindPager("friends",render);
  const tabs=states.map(state=>{
    const b=document.createElement("button");
    b.dataset.policy=state;
    b.onclick=()=>{active=state;render(1)};
    find(".policy-tabs").append(b);
    return b;
  });
  for(const input of [query,start,end]) input.oninput=()=>render(1);
  find("[data-reset]").onclick=()=>{query.value=start.value=end.value="";active="全部";render(1)};
  function stat(title,value,note){
    return `<section class="ledger-stat"><h2>${title}</h2><b>${value}</b><footer>${note}</footer></section>`;
  }
  function render(page){
    const q=query.value.trim().toLowerCase();
    const rows=list.filter(x=>{
      const day=clock(x.At).slice(0,10);
      return (!start.value||day>=start.value)&&(!end.value||day<=end.value)&&
        [x.From,x.To].some(name=>name.toLowerCase().includes(q));
    });
    const granted=rows.filter(x=>x.State==="已生效"), host=sum(granted,"Earned"), extra=sum(granted,"Extra");
    find(".ledger-stats").innerHTML=stat("填码新人",num(rows.length),num(new Set(rows.map(x=>x.From)).size)+" 位邀请人")+
      stat("已生效",num(granted.length),rows.length?"生效率 "+(100*granted.length/rows.length).toFixed(1)+"%":"暂无填码")+
      stat("邀请人实得",num(host+extra)+" 天","含首付加赠 "+num(extra)+" 天")+
      stat("待复核",num(rows.filter(x=>x.State==="待复核").length),"通过后继续验证");
    tabs.forEach((b,i)=>{
      b.textContent=states[i]+" · "+num(i?rows.filter(x=>x.State===states[i]).length:rows.length);
      b.setAttribute("aria-pressed",String(active===states[i]));
    });
    const matches=rows.filter(x=>active==="全部"||x.State===active);
    const size=pagerSize("friends");
    pageNo=Math.max(1,Math.min(page,Math.ceil(matches.length/size)));
    pager(pageNo,matches.length);
    const shown=matches.slice((pageNo-1)*size,pageNo*size);
    find("tbody").innerHTML=shown.map((x,i)=>{
      const done=x.State==="已生效", review=x.State==="待复核";
      return `<tr><td>${clock(x.At)}</td>
        <td class="friend-users"><strong>${esc(x.From)}</strong><small>↳ ${esc(x.To)}</small></td>
        <td>${x.Confirmed?"指令已确认":"等待成功发送指令"}<small>观看 ${duration(x.Seconds)} / ${x.Terms.Minutes} 分</small></td>
        <td>${done?"邀请人 "+x.Earned+" 天"+(x.Extra?" + 首付 "+x.Extra+" 天":""):"未发放"}<small>新人约定 ${x.Terms.Guest} 天</small></td>
        <td><span class="badge ${done?'live':x.State==="已拒绝"?'stop':'hold'}">${esc(x.State)}</span>
        ${x.Granted?'<small>'+clock(x.Granted)+' 生效</small>':''}
        ${x.Reason?'<small>'+esc(x.Reason)+'</small>':''}
        ${review?'<div><button data-index="'+i+'" data-choice="approve">允许继续验证</button> <button data-index="'+i+'" data-choice="reject">驳回</button></div>':''}</td></tr>`;
    }).join("")||'<tr><td colspan="5" class="empty">'+(end.value&&start.value>end.value?"结束日期不能早于起始日期":list.length?"没有匹配的邀请记录":"暂时还没有人填写邀请码")+'</td></tr>';
    root.querySelectorAll("[data-choice]").forEach(b=>b.onclick=async()=>{
      const x=shown[b.dataset.index];
      if(busy||!confirm(x.To+" · "+b.textContent+"？"))return;
      busy=true;
      let saved=false;
      try{
        await request("friends",{User:x.To,At:x.At,Decision:b.dataset.choice});
        saved=true;
        const data=await request("friends");
        if(!root.isConnected)return;
        list=data.list.sort((a,b)=>b.At-a.At);
        render(pageNo);
        msg("复核结果已保存");
      }catch(err){
        if(root.isConnected)msg(saved?"已保存，请刷新查看最新记录":err.message);
      }finally{busy=false}
    });
  }
  list.sort((a,b)=>b.At-a.At);
  render(1);
}

let voiceMode="pilot", voiceSpan=7, voiceTrend="Users";
function voicePanel({modes,speech}){
  const pilot=voiceMode==="pilot", a=modes[voiceMode], days=a.Days.slice(-voiceSpan);
  const pct=(x,y)=>y?(100*x/y).toFixed(1)+"%":"—";
  const average=(x,y)=>y?(x/y).toFixed(1):"—";
  const button=(key,value,label,selected)=>`<button type="button" data-${key}="${value}" aria-pressed="${selected===value}">${label}</button>`;
  const row=(label,value)=>`<div class="vu-line"><span>${label}</span><strong>${value}</strong></div>`;
  const tile=(name,value,detail)=>`<div><span>${name}</span><b>${value}</b><small>${detail}</small></div>`;
  const max=Math.max(1,...days.map(d=>d[voiceTrend]));
  const split=[["免费",a.Free],["Pro（含赠送）",a.Pro],["永久 Pro",a.Lifetime]];
  const steps=[["进入模式",a.OpenUsers],["电脑就绪",a.ReadyUsers],["开始传音",a.PressUsers],["电脑收到音频",a.Users]];
  if(pilot)steps.push(["收到完成回执",a.DoneUsers]);
  const bars=(values,total)=>values.map(([k,n])=>`<div>${row(k,num(n)+" · "+pct(n,total))}<div class="vu-track"><i style="width:${total?100*n/total:0}%"></i></div></div>`).join("");
  const root=$("#view");
  root.innerHTML=`<section class="vu">
    <style>
    .vu{font-variant-numeric:tabular-nums;color:var(--ink);display:grid;gap:18px;min-width:0}
    .vu .vu-line,.vu .vu-toolbar{display:flex;justify-content:space-between;gap:8px;align-items:center;flex-wrap:wrap}
    .vu .vu-box,.vu .vu-kpis{border:1px solid var(--line);border-radius:18px;padding:20px;min-width:0}
    .vu .vu-kpis,.vu .vu-grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:18px}
    .vu .vu-grid{grid-template-columns:repeat(2,minmax(0,1fr))}
    .vu .vu-kpis b{display:block;font-size:clamp(24px,3vw,40px);letter-spacing:-.04em;margin:6px 0}
    .vu h3{font-size:17px;margin:0 0 12px}.vu small,.vu span,.vu p{font-size:13px;color:var(--quiet)}
    .vu p{margin:8px 0 0;line-height:1.7}.vu .vu-line{padding:7px 0;font-size:14px}
    .vu button{font:inherit;font-size:14px;padding:7px 14px;background:var(--soft);border:0;color:var(--ink);border-radius:22px;cursor:pointer}
    .vu button[aria-pressed=true]{background:var(--ink);color:var(--paper)}
    .vu .vu-track{height:6px;background:var(--active);border-radius:6px;margin-bottom:9px}
    .vu i{background:var(--ink);height:100%;display:block;border-radius:6px}
    .vu .vu-bars{display:flex;gap:3px;height:144px;border-bottom:1px solid var(--line);margin-top:16px}
    .vu .vu-bars button{display:flex;align-items:flex-end;justify-content:center;flex:1;min-width:0;padding:0;background:transparent;border-radius:0;height:100%}
    .vu .vu-bars i{width:min(76%,46px);border-radius:5px 5px 0 0}.vu .vu-bars button:is(:hover,:focus) i{background:#159d88}
    .vu input{max-width:104px;font:inherit;color:inherit;background:var(--soft);border:1px solid var(--line);border-radius:8px;padding:5px}
    @media(max-width:900px){.vu .vu-kpis{grid-template-columns:1fr 1fr}.vu .vu-grid{grid-template-columns:1fr}}
    </style>
    <div class="vu-toolbar"><div>${button("mode","pilot","Pilot",voiceMode)} ${button("mode","skydive","SkyDive",voiceMode)}</div>
    <small>${a.Since?"首次上报 "+esc(a.Since):"尚未收到新版客户端数据"} · 北京时间</small></div>
    ${pilot?`<div class="vu-box"><h3>Pilot 云端听写 · 本月</h3>${speech?
      `<div class="vu-line"><b style="font-size:34px;letter-spacing:-.04em">${num(speech.Requests)} <small>次请求</small></b><small>含旧版、访客及测试，按请求计数，不代表人数</small></div>`+
      row("返回非空终稿 / 新增采样",speech.Recognized+" / "+speech.Samples+" · "+pct(speech.Recognized,speech.Samples))+
      row("采样音频分钟数",(speech.Bytes/1920000).toFixed(2))+
      '<div class="vu-line"><label>估算单价 <input type="number" id="vu-rate" min="0" step="any" placeholder="元 / 分钟"></label><strong id="vu-cost">未设置单价</strong></div><p>仅估算新增采样音频，按实际账单折算单价填写。预留请求包含可能未完成的调用，无法据此推算人数。</p>':"<p>听写汇总暂不可用</p>"}</div>`:""}
    ${!a.Since?`<div class="vu-box"><h3>等待新版手机首次上报</h3><p>iOS 1.0.18（329）或安卓 0.8.70（79）起支持账号统计。进入 ${pilot?"Pilot":"SkyDive"} 后显示体验路径，电脑确认收到声音后计入使用人数。旧版无法追溯人数。</p></div>`:""}
    <div style="display:${a.Since?"grid":"none"};gap:18px;min-width:0">
    <div class="vu-kpis">
    ${tile("体验账号",num(a.Users),"电脑确认收到声音")}
    ${tile("今日使用",num(days.at(-1).Users),num(days.at(-1).Heard)+" 次传音")}
    ${tile("累计使用",num(a.Heard),"人均 "+average(a.Heard,a.Users)+" 次")}
    ${tile("跨日复用",pct(a.Returned,a.Users),num(a.Returned)+" 个账号跨天使用")}</div>
    <div class="vu-box">
    <div class="vu-toolbar"><div>${button("trend","Users","使用人数",voiceTrend)} ${button("trend","Heard","使用次数",voiceTrend)}</div>
    <div>${[7,30].map(n=>button("span",n,n+" 天",voiceSpan)).join(" ")}</div></div>
    <div class="vu-bars">${days.map((d,i)=>`<button data-day="${i}" aria-label="${d.Day}，${d.Users} 人，${d.Heard} 次"><i style="height:${d[voiceTrend]*100/max}%"></i></button>`).join("")}</div>
    <div class="vu-line"><small>${days[0].Day.slice(5)}</small><strong id="vu-point"></strong><small>${days.at(-1).Day.slice(5)}</small></div>
    </div>
    <div class="vu-grid"><div class="vu-box"><h3>体验路径 · 去重账号</h3>${bars(steps,a.OpenUsers)}
    <p>累计到达各阶段的账号占进入账号的比例。预检未回报时仍可尝试传音，各阶段人数可能不递减。</p></div>
    <div class="vu-box"><h3>当前会员构成</h3>${bars(split,a.Users)}
    <p>按当前有效权益分组，含体验及赠送，不代表实际购买人数。</p></div></div>
    <div class="vu-grid"><div class="vu-box"><h3>传音质量</h3>
    ${row("传音确认率",pct(a.Heard,a.Press))}${row("收到音频 / 发起",num(a.Heard)+" / "+num(a.Press))}
    ${row("按下至首次音频回执",a.AckN?average(a.AckMS,a.AckN)+" ms":"—")}
    <p>按住一次算一次发起，包含中途松手和未收到回执的尝试。</p></div>
    <div class="vu-box"><h3>${pilot?"Pilot 执行结果":"SkyDive 统计范围"}</h3>
    ${pilot?row("完成回执 / 已提交",a.Done+" / "+a.Submit+" · "+pct(a.Done,a.Submit))+row("失败 / 需补充 / 未知",[a.Failed,a.Input,a.Submit-a.Done-a.Failed-a.Input].join(" / "))+row("松手至完成回执",a.DoneN?average(a.DoneMS/1000,a.DoneN)+" 秒":"—"):"<p>声音直传电脑。能确认电脑收到音频，无法确认 ChatGPT 是否听懂或完成任务。此通道不使用 Pilot 云端听写。</p>"}</div></div>
    </div>
    <small>仅统计支持上报的手机端。数据按账号去重，断网、提前退出可能漏报。未采集语音、文字或画面。</small></section>`;
  const redraw=()=>voicePanel({modes,speech});
  root.querySelectorAll("[data-mode]").forEach(b=>b.onclick=()=>{voiceMode=b.dataset.mode;redraw()});
  root.querySelectorAll("[data-span]").forEach(b=>b.onclick=()=>{voiceSpan=+b.dataset.span;redraw()});
  root.querySelectorAll("[data-trend]").forEach(b=>b.onclick=()=>{voiceTrend=b.dataset.trend;redraw()});
  const show=d=>$("#vu-point").textContent=!a.Since||d.Day<a.Since?"暂无数据":d.Day.slice(5)+" · "+d.Users+" 人 / "+d.Heard+" 次";
  root.querySelectorAll("[data-day]").forEach(b=>b.onclick=b.onfocus=b.onmouseenter=()=>show(days[b.dataset.day]));
  show(days.at(-1));
  const rate=$("#vu-rate");
  if(rate){
    rate.value=localStorage.getItem("voice-minute-rate")||"";
    rate.oninput=()=>{
      const ok=rate.value!==""&&rate.validity.valid;
      $("#vu-cost").textContent=ok?"估算 ¥"+(speech.Bytes/1920000*Number(rate.value)).toFixed(2):"未设置单价";
      localStorage.setItem("voice-minute-rate",ok?rate.value:"");
    };rate.oninput();
  }
}
