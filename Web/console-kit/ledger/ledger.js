// All period comparisons use the same number of Beijing reporting days.
let ledgerRecordQuery="",ledgerPeriod=null,ledgerDraft=null;
const dayString=t=>new Date(t).toISOString().slice(0,10);
function lastDays(n){const t=Date.now()+8*3600000;return {start:dayString(t-(n-1)*86400000),end:dayString(t)}}
const ledgerQuery=()=>ledgerPeriod?"overview?"+new URLSearchParams(ledgerPeriod):"overview?days="+span;
const glyph=n=>'<i aria-hidden="true" class="li" style="--glyph:url(/console-kit/ledger/icons/'+n+'.svg)"></i>';
const expl=t=>'<span tabindex="0" class="hint" aria-label="'+esc(t)+'" data-tip="'+esc(t)+'">'+glyph("info")+'</span>';
const pct=r=>r?.viewers && Number.isFinite(r.everDirect)?100*r.everDirect/r.viewers:null;
const attemptRate=r=>r?.attempt?100*r.direct/r.attempt:null;
const traffic=r=>Number(r?.ws||0)+Number(r?.rpc||0);
const units=[[1e12,'TB'],[1e9,'GB'],[1e6,'MB'],[1e3,'KB'],[1,'B']];
const unit=n=>units.find(([scale])=>n>=scale)||units.at(-1);
const volume=n=>{const [scale,u]=unit(n);return (scale===1?n:(n/scale).toFixed(2))+' '+u};
const percent=n=>n==null?'—':n.toFixed(2)+'%';
function comparison(a,b,days,points=false){
 if(b==null||a==null||(!points&&!b))return '较前 '+days+' 天　<span>暂无可比数据</span>';
 const diff=points?a-b:100*(a-b)/b;
 return '较前 '+days+' 天　<strong>'+(diff>0?'+':'')+diff.toFixed(points?2:1)+(points?' 个百分点':'%')+'</strong> <em class="'+(diff>=0?'up':'down')+'">'+(diff>0?'▲':diff<0?'▼':'')+'</em>';
}
const beijing=t=>new Intl.DateTimeFormat('sv-SE',{timeZone:'Asia/Shanghai',dateStyle:'short',timeStyle:'medium',hour12:false}).format(new Date(t));
const metricPaths={
 '注册用户':'M15 20v-2a5 5 0 0 0-5-5H7a5 5 0 0 0-5 5v2M12 7a3.5 3.5 0 1 1-7 0 3.5 3.5 0 0 1 7 0M18 6v6m-3-3h6',
 '绑定设备':'M4 4h16q2 0 2 2v9q0 2-2 2H4q-2 0-2-2V6q0-2 2-2M12 17v4m-5 0h10',
 '已绑定用户':'M10 13a5 5 0 0 0 7 0l3-3a5 5 0 0 0-7-7l-2 2m3 6a5 5 0 0 0-7 0l-3 3a5 5 0 0 0 7 7l2-2',
 '发送过消息的用户':'M3 5q0-2 2-2h14q2 0 2 2v10q0 2-2 2H9l-6 4ZM7 8h10M7 12h6',
 '期间发送用户':'M3 12h4l3-9 4 18 3-9h4',
 'Pro 会员':'M2 6l5 5 5-8 5 8 5-5-3 11H5ZM6 21h12',
 '首屏直连率':'M3 8h17l-4-4m5 12H4l4 4',
 '中继流量':'M4 20V10m8 10V4m8 16v-7',
 '等待电脑接单':'M12 3a9 9 0 1 0 .1 0M12 7v5l4 2',
 '等待电脑回复':'M3 10l7-6v5q10 0 11 11-4-6-11-5v4Z',
 '接单前超时':'M3 4h18M3 20h18M6 4q0 6 6 8-6 2-6 8m12-16q0 6-6 8 6 2 6 8',
 '接单后超时':'M12 3a9 9 0 1 0 .1 0M12 7v6m0 3v.1'
};
function statIcon(title){
 return '<svg class="ledger-symbol" viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="'+metricPaths[title]+'"/></svg>';
}
// Live account counts are deduplicated per path. Rows describe computers, not unique users.
function routePanel(kind,title){
 return `<section id="${kind}-pane" class="line-pane ledger-box">
   <header><div class="line-name"><i></i><h2>${title}账号</h2><b id="${kind}-count" data-live="${kind}">—</b></div>
     <span class="line-size"></span></header>
   <div class="line-search">${glyph('search')}<input type="search" id="${kind}-filter" placeholder="搜索账号或设备" aria-label="搜索${title}账号"></div>
   <div class="line-list" id="${kind}-diagnostics" aria-label="${title}列表">${loadingPanel('正在获取连接')}</div>
 </section>`;
}
const issueLabels={failure:'连接失败',error:'中转错误'};
const issueReasons={
  relay_pro_required:'普通用户无中转权限',relay_disabled:'中转已关闭',direct_required:'仅允许直连',
  relay_check:'中转权限核验失败',roomTimeout:'中转双方未及时接入',pickupTimeout:'电脑接收请求超时',replyTimeout:'电脑回复超时',
  decodeError:'画面解码失败',captureError:'电脑采集失败',timeoutBeforeAnswer:'等待应答超时',timeoutSignal:'应答后超时',
  timeoutPair:'线路配对后超时',timeoutChannel:'通道建立后超时',timeoutPacket:'收到数据后超时',timeoutFrame:'收到画面后超时',timeoutDecode:'解码后显示超时'
};
function monitorPanel(){
 const issues=identity.Role==='owner'?Object.keys(issueLabels):[];
 return `<section id="live-routes" class="relay-detail">
 <header class="line-heading"><div><h2>实时连接</h2>
   <span class="line-status" role="status">正在更新</span>
   <div class="metric-controls">${refreshIcon('实时连接')}</div></div>
   <div class="trend-switch" role="group" aria-label="显示名单">
    <button data-policy="all" aria-pressed="true">全部</button><button data-policy="direct" aria-pressed="false">直连 <span data-count="direct">—</span></button><button data-policy="relay" aria-pressed="false">中转 <span data-count="relay">—</span></button>
    ${issues.map(k=>'<button data-policy="'+k+'" aria-pressed="false">'+issueLabels[k]+' <span data-count="'+k+'">—</span></button>').join('')}
   </div></header>
 <div class="line-panes">${routePanel('direct','直连')}${routePanel('relay','中转')}${issues.map(k=>routePanel(k,issueLabels[k])).join('')}</div>
 <p class="line-note">直连和中转显示近 16 秒活跃账号，每 5 秒更新。异常显示近 1 小时记录，每类最多 500 条，同一电脑同一原因保留最近一次，按账号去重计数。已恢复表示同一账号、同一电脑在异常后上报过直连画面，不代表当前仍在线。</p>
 <div class="live-usage ledger-box">
   <div><span>今日官方中转流量</span><b data-live="traffic">—</b><small data-live="parts"></small></div>
   <div><span>免费账号用量</span><b data-live="freeUsage">—</b></div>
   <div><span>Pro 账号用量</span><b data-live="proUsage">—</b></div>
   <div><span>服务器发送速度</span><b data-live="speed">—</b><small>含下载等其他流量 · 私有中转 <b data-live="private">—</b> 个账号</small></div>
   <small data-live="older" hidden></small>
 </div></section>`;
}
const routeReasons={
 gather:'手机未能准备好直连地址',signal:'未能与电脑协商',ice:'直连通道未建立',ice_answer:'电脑返回的连接信息无法使用',
 ice_channel:'已找到线路，数据通道未打开',ice_family:'手机和电脑没有共同的网络地址类型',
 ice_dual6:'双方都有 IPv6，未能建立直连',ice_noMap:'双方均未上报公网映射地址',
 ice_phoneMap:'手机未上报公网映射地址',ice_hostMap:'电脑未上报公网映射地址',ice_bothMap:'双方有公网映射地址，未能建立直连',
 media:'未收到直连画面',direct:'本次曾通过直连出画',unknown:'已尝试直连，等待结果'
};
function watchShare(d=0,r=0){return d+r?(100*d/(d+r)).toFixed(2)+'%':'—'}
function watchDetails(w){
   if(!w)return [];
   const info=[];
   info.push(['近 7 天直连时长占比',watchShare(w.DirectUs,w.RelayUs)],['近 7 天直连 / 中转',lineDuration(Math.floor(w.DirectUs/1e6))+' / '+lineDuration(Math.floor(w.RelayUs/1e6))],['近 7 天中转转直连',num(w.Switches)+' 次'],
   ['近 7 天首次直连',funnelRate(w.FirstHits,w.Opens)],['Wi-Fi 首次直连',funnelRate(w.WifiFirst,w.Wifi)],['蜂窝首次直连',funnelRate(w.CellFirst,w.Cell)],
   ['中转先出画后转直连',funnelRate(w.Promoted,w.RelayFirst)],['中转后重试上报',num(w.Retries||0)+' 次']);
   if(w.FailureAt)info.push(['最近失败上报',beijing(w.FailureAt*1000)+' · '+(routeReasons[w.Failure]||'未分类')]);
   return info;
}
function lineDuration(seconds){
 const h=Math.floor(seconds/3600),m=Math.floor(seconds/60)%60;
 return h?h+' 小时 '+m+' 分':m?m+' 分 '+seconds%60+' 秒':seconds+' 秒';
}
const lineBytes=row=>(row.bytes||0)+(row.stillBytes||0)+(row.pullBytes||0);
function lineItem(node,row,direct,rate,issue){
 const account=row.account||'账号未提供',tier=row.tier||'会员状态未知';
 const devices=[row.phone,row.computer].filter(Boolean).join(' → ')||'设备信息未上报';
 const seen=row.lastSeen?beijing(row.lastSeen*1000).slice(-8):'';
 const recent=row.attemptAt&&Date.now()/1000-row.attemptAt<=row.seconds+2;
 const reason=recent&&Object.hasOwn(routeReasons,row.stage)?routeReasons[row.stage]:'暂无本轮直连结果';
 const previous=row.stage==='unknown'&&row.previousAt&&Object.hasOwn(routeReasons,row.previous);
 const encoder={ready:'已就绪',cooldown:'等待重试',helper:'组件未通过校验'}[row.encoder];
 const info=[['账号',account],['会员',tier+' · '+(row.payment||'支付待核实')],['设备',devices]];
 if(encoder)info.push(['画面编码',encoder]);
 const recovery=row.recoveredAt?'已恢复直连':'暂未确认恢复';
 const message=issueReasons[row.stage]||'原因未上报';
 if(issue){
   info.splice(1,1);
   info.push(['最近发生',beijing(row.lastSeen*1000)+'（北京时间）'],['原因',message],['后续直连',row.recoveredAt?recovery+' · '+beijing(row.recoveredAt*1000)+'（北京时间）':recovery]);
 }else if(direct)info.push(['最近上报',seen?seen+'（北京时间）':'暂无记录']);
 else{
   info.push(['直连情况',reason],['近 60 秒直连尝试',Number.isFinite(row.attempts)?row.attempts+' 次':'—'],
     ['本次中转画面',volume(lineBytes(row))],['其中视频',volume(row.bytes||0)],['截图及其他画面请求',volume((row.stillBytes||0)+(row.pullBytes||0))]);
   if(previous)info.push(['上次直连',routeReasons[row.previous]]);
 }
 info.push(...watchDetails(row.week));
 if(row.today)info.push(['今日中转时长',lineDuration(Math.floor(row.today.Micros/1e6))],['今日中转下行',volume(row.today.Bytes)],['今日最近中转操作',row.today.LastInput?beijing(row.today.LastInput*1000):'暂无上报']);
 if(!node.firstChild){
   node.innerHTML='<summary><span class="line-user"><strong></strong><small></small></span><span class="line-facts"><span></span><small></small></span>'+glyph('chevron-down')+'</summary><dl></dl>';
 }
 const set=(selector,value)=>{const el=node.querySelector(selector);if(el.textContent!==value)el.textContent=value};
 set('strong',account);
 set('.line-user small',devices);
 set('.line-facts span',issue?message:tier);
 set('.line-facts small',issue?seen+' · '+recovery:lineDuration(row.seconds||0)+(direct?'':' · '+(rate==null?'采样中':volume(Math.round(rate))+'/s')));
 node.querySelector('strong').title=account;
 node.querySelector('.line-user small').title=devices;
 const body=info.map(([label,value])=>'<div><dt>'+label+'</dt><dd>'+esc(value)+'</dd></div>').join('');
 if(node.lastContent!==body){node.querySelector('dl').innerHTML=body;node.lastContent=body}
}
function watchNetwork(){
 const panel=$('#live-routes'),status=panel.querySelector('.line-status'),refresh=panel.querySelector('.metric-controls button');
 const set=(k,value)=>panel.querySelector('[data-live="'+k+'"]').textContent=value;
 const tabs=panel.querySelectorAll('[data-policy]'),owner=identity.Role==='owner';
 const panels=['direct','relay',...(owner?Object.keys(issueLabels):[])].map(kind=>{
   const pane=panel.querySelector('#'+kind+'-pane'),input=pane.querySelector('input'),list=pane.querySelector('.line-list');
   const issue=!!issueLabels[kind],label=issueLabels[kind]||(kind==='direct'?'直连':'中转');
   if(issue)pane.hidden=true;
   let rows,rates,limit=30;
   const more=document.createElement('button');
   more.className='line-more';more.hidden=true;pane.append(more);
   function render(){
     const key=input.value.trim().toLowerCase();
     const matches=key?rows?.filter(row=>[row.account,row.phone,row.computer,issue?(row.recoveredAt?'已恢复直连':'暂未确认恢复'):''].some(v=>v?.toLowerCase().includes(key))):rows;
     pane.querySelector('.line-size').textContent=rows?(key?'匹配 '+num(matches.length)+' / ':'')+num(rows.length)+(issue?' 条记录':' 台电脑'):'';
     more.hidden=!matches||matches.length<=limit;
     if(!more.hidden)more.textContent='再显示 '+Math.min(30,matches.length-limit)+' 条';
     if(!matches?.length){
       list.innerHTML='<p>'+(!owner?'仅负责人可查看账号明细':!rows?'暂时无法获取名单':key?'没有匹配的'+label+'账号':(issue?'近 1 小时暂无':'近 16 秒暂无')+label+'记录')+'</p>';
       return;
     }
     // Keep open details, keyboard focus and scroll position across polls.
     const existing=new Map([...list.children].map(el=>[el.dataset.id,el]));
     const visible=matches.slice(0,limit);
     const wanted=new Set(visible.map(row=>String(row.number)));
     for(const [id,node] of existing)if(!wanted.has(id))node.remove();
     if(!list.childElementCount)list.replaceChildren();
     visible.forEach((row,i)=>{
       const id=String(row.number),node=existing.get(id)||document.createElement('details');
       node.dataset.id=id;
       lineItem(node,row,kind==='direct',rates.get(row.number),issue);
       if(list.children[i]!==node)list.insertBefore(node,list.children[i]||null);
     });
   }
   input.oninput=()=>{limit=30;list.scrollTop=0;render()};
   more.onclick=()=>{limit+=30;render()};
   pane.querySelector('.line-search').hidden=!owner;
   return {kind,pane,update(data,nextRates){
     const total=Number.isFinite(data[kind])?num(data[kind]):'—';
     set(kind,total);
     panel.querySelector('[data-count="'+kind+'"]').textContent=total;
     const incoming=data[kind+'s'];
     if(owner&&Array.isArray(incoming)){
       const next=new Map(incoming.map(r=>[r.number,r]));
       const kept=[];
       for(const r of rows||[])if(next.has(r.number)){kept.push(next.get(r.number));next.delete(r.number)}
       rows=issue&&!list.scrollTop&&!list.querySelector('details[open]')?incoming:kept.concat([...next.values()]);
     }else rows=null;
     rates=nextRates;render();
   }};
 });
 for(const btn of tabs)btn.onclick=()=>{
   for(const tab of tabs)tab.setAttribute('aria-pressed',String(tab===btn));
   for(const {kind,pane} of panels)pane.hidden=btn.dataset.policy==='all'?!!issueLabels[kind]:kind!==btn.dataset.policy;
 };
 let last=0,previous=new Map(),timer,busy=false,disposed=false;
 async function tick(){
   if(disposed||busy||document.hidden)return;
   busy=true;clearTimeout(timer);refresh.disabled=true;
   try{
     const data=await request(owner?'overview/live?details=1':'overview/live');
     if(disposed||!panel.isConnected)return;
     const now=Date.now(),elapsed=(now-last)/1000,rates=new Map();
     const current=new Map((data.relays||[]).map(r=>[r.number,lineBytes(r)]));
     if(elapsed>0&&elapsed<=15)for(const [id,value] of current){
       const before=previous.get(id);
       if(value>=before)rates.set(id,(value-before)/elapsed);
     }
     previous=current;
     panels.forEach(p=>p.update(data,rates));
     set("private",num(data.private||0));
     const d=data.today,valid=d&&Number.isFinite(d.ws)&&Number.isFinite(d.rpc);
     const split=valid&&Number.isFinite(d.freeBytes)&&Number.isFinite(d.proBytes);
     set('traffic',valid?volume(traffic(d)):'—');
     set('parts',valid?'视频 '+volume(d.ws)+' · 请求 '+volume(d.rpc):'');
     set('freeUsage',split?volume(d.freeBytes):'—');set('proUsage',split?volume(d.proBytes):'—');
     const rest=split?traffic(d)-d.freeBytes-d.proBytes:0;
     panel.querySelector('[data-live=older]').hidden=rest<=0;
     if(rest>0)set('older','另有 '+volume(rest)+' 未区分会员类型');
     set('speed',Number.isFinite(data.egress)?data.egress.toFixed(2)+' Mbps':'采样中');
     panel.dataset.state='live';last=now;status.textContent=beijing(now).slice(-8)+' 更新';
   }catch{
     panel.dataset.state='stale';
     status.textContent=last?'更新失败，显示 '+beijing(last).slice(-8)+' 的记录':'连接失败，正在重试';
     if(!last)panels.forEach(p=>p.update({},new Map()));
   }finally{
     busy=false;refresh.disabled=false;
     if(!disposed&&panel.isConnected)timer=setTimeout(tick,5000);
   }
 }
 refresh.onclick=tick;document.addEventListener('visibilitychange',tick);tick();
 return ()=>{disposed=true;clearTimeout(timer);document.removeEventListener('visibilitychange',tick)};
}
function kpi(title,value,desc,note){return '<section class="ledger-stat"><h2>'+statIcon(title)+title+' '+expl(note)+'</h2><b>'+esc(value)+'</b><footer>'+desc+'</footer></section>'}
const metricNames={accounts:'注册用户',members:'Pro 会员',boundDevices:'绑定设备',boundAccounts:'已绑定用户',sendingAccounts:'发送过消息的用户',active:'期间发送用户',direct:'首屏直连率',traffic:'中继流量'};
let selectedMetric='accounts',trendView;
function watchOverviewCounts(){
 const link=document.createElement('a');
 link.href='#routes';link.className='overview-counts';
 link.title='近 16 秒内的账号数，每 5 秒刷新。点击查看路由指标。';
 link.innerHTML='<span>直连账号 <b data-live="direct">—</b></span><span>私有中转 <b data-live="private">—</b></span><span>官方中转 <b data-live="relay">—</b></span>';
 $('#global-search').before(link);
 async function tick(){
   if(!link.isConnected)return;
   if(!document.hidden){
     let counts;
     try{counts=await request('overview/live')}catch{}
     for(const key of ['direct','private','relay']){
       link.querySelector('[data-live="'+key+'"]').textContent=Number.isFinite(counts?.[key])?num(counts[key]):'—';
     }
   }
   if(link.isConnected)setTimeout(tick,5000);
 }
 tick();
}
const chartsModule=()=>import('/console-kit/ledger/trends.js?v=6');
let salesView;
function incomeCalendar(host,select){
 const today=()=>lastDays(1).end;
 let month=today().slice(0,7),range=null,anchor='',multi=false,days=null;
 function move(n){
   const date=new Date(month+'-01');
   date.setUTCMonth(date.getUTCMonth()+n);
   month=dayString(+date).slice(0,7);
   draw();
 }
 function draw(){
   const [y,m]=month.split('-').map(Number);
   const offset=(new Date(month+'-01').getUTCDay()+6)%7;
   const count=new Date(Date.UTC(y,m,0)).getUTCDate();
   const now=today();
   const caption=anchor?anchor+' 起 · 请选择结束日期':!range?'全部日期':range.start===range.end?range.start:range.start+' 至 '+range.end;
   const cells=[];
   for(let i=1;i<=count;i++){
     const date=month+'-'+String(i).padStart(2,'0'),d=days?.get(date);
     const future=date>now,selected=anchor?date===anchor:!!range&&date>=range.start&&date<=range.end;
     const edge=selected&&(anchor||date===range.start||date===range.end);
     const cents=d?d.CNYCents:0;
     const money=future?'':!days?'—':cents==null?'待折算':cents?'¥'+(cents/100).toLocaleString('zh-CN',{maximumFractionDigits:2}):'¥0';
     const label=date+(future?'':' · '+money+' · '+(d?.PaidOrders||0)+' 笔');
     cells.push(`<button type="button" data-day="${date}" aria-label="${label}" title="${label}" aria-pressed="${selected}" ${future?'disabled':''} ${date===now?'aria-current="date"':''} class="${edge?'edge':''} ${cents?'paid':''}" ${i===1?'style="grid-column-start:'+(offset+1)+'"':''}><b>${i}</b><span>${money}</span></button>`);
   }
   host.innerHTML=`<div class="income-head"><button data-move="-1" aria-label="上个月">‹</button><strong>${y} 年 ${m} 月</strong><button data-move="1" aria-label="下个月" ${month>=now.slice(0,7)?'disabled':''}>›</button>
     <div class="trend-switch"><button data-mode="day" aria-pressed="${!multi}">单日</button><button data-mode="range" aria-pressed="${multi}">区间</button></div></div>
     <div class="income-grid">${[...'一二三四五六日'].map(w=>'<small>'+w+'</small>').join('')}${cells.join('')}</div>
     <div class="income-foot"><span aria-live="polite">${caption}</span><span>每日交易额 · 人民币</span></div>`;
 }
 host.onclick=e=>{
   const b=e.target.closest('button');
   if(!b||b.disabled)return;
   const {day,move:step,mode}=b.dataset;
   if(step)return move(Number(step));
   if(mode){multi=mode==='range';anchor='';draw();return}
   if(!day)return;
   if(multi&&!anchor){anchor=day;draw();return}
   const [start,end]=[anchor||day,day].sort();
   if(Date.parse(end)-Date.parse(start)>=90*86400000){msg('请选择连续 1 至 90 天。');anchor='';draw();return}
   select({start,end});
 };
 draw();
 return {
   period(value,fromGrid){
     range=value;anchor='';
     if(!fromGrid){month=(value?.end||today()).slice(0,7);multi=false}
     draw();
   },
   update(summary){
     days=summary?new Map((summary.Trend||[]).map(d=>[d.Date,d])):null;
     draw();
   }
 };
}
function sumOpenings(rows){
 const total={};
 for(const k of ['start','directFirst','relayFirst','promoted','first','outCancel','outTimeout','outDecode','outCapture','outDenied','outUnknown']){
   total[k]=rows.reduce((n,r)=>n+(r?.[k]||0),0);
 }
 return total;
}
function overviewDays(days){
 return days.map(day=>({...day,opened:sumOpenings(Object.entries(day.experience||{}).filter(([group])=>group.endsWith('.open')).map(([,row])=>row))}));
}
function overviewCards(s,data){
 const days=data.length,bytes=traffic(s.routes);
 const {directFirst,relayFirst}=sumOpenings(data.map(d=>d.opened)),shown=directFirst+relayFirst;
 return kpi('注册用户',num(s.accounts),'当前账号总数','当前仍保留的注册账号，含停用账号，不含已注销账号')+
 kpi('Pro 会员',num(s.members),'当前有效会员　<span>实时</span>','当前未停用、权益未暂停且会员尚未到期的账号')+
 kpi('绑定设备',num(s.boundDevices),'当前有效绑定','按账号统计绑定设备，已解绑的不计入；同一设备绑定不同账号分别计数')+
 kpi('已绑定用户',num(s.boundAccounts),'至少绑定一台设备','当前有有效设备绑定的账号数，每个账号只计一次')+
 kpi('发送过消息的用户',num(s.sendingAccounts),'累计 · 按账号去重','现存账号中至少有一次已确认发送的用户，不随日期筛选变化')+
 kpi('期间发送用户',num(s.active),comparison(s.active,s.priorActive,days),'所选期间至少有一次已确认发送的独立账号')+
 kpi('首屏直连率',percent(shown?100*directFirst/shown:null),'直连先出画 '+num(directFirst)+' / '+num(shown)+' 次','首次出画走直连的次数占已出画打开次数的比例。每次打开只计一次，排除切窗和恢复。')+
 kpi('中继流量',volume(bytes),comparison(bytes,traffic(s.priorRoutes),days),'实时中继与请求转发的应用数据字节数，不含网络协议开销');
}
function refreshIcon(title){
 return '<button type="button" aria-label="刷新'+esc(title)+'" title="刷新"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 11a8 8 0 1 0-2 6M20 5v6h-6"/></svg></button><small role="status"></small>';
}
async function loadOverview(){
 const view=$('#view');
 const grid=document.createElement('div');
 grid.className='ledger-stats';
 grid.innerHTML=Object.values(metricNames).map(name=>kpi(name,'—','<span class="sk-note" aria-label="加载中"></span>','')).join('');
 grid.querySelectorAll('.hint').forEach(el=>el.remove());
 const status=document.createElement('section');
 status.className='ledger-box';
 status.setAttribute('role','status');
 status.innerHTML=loadingPanel('正在加载其余指标和趋势');
 view.replaceChildren(grid,status);
 const counts=request('overview/counts');
 watchOverviewCounts();
 counts.then(data=>{
   if(!grid.isConnected)return;
   for(const [index,key] of Object.keys(metricNames).entries()){
     if(!['accounts','members'].includes(key))continue;
     const card=grid.children[index];
     card.querySelector('b').textContent=num(data[key]);
     card.querySelector('footer').textContent=key==='accounts'?'当前账号总数':'当前有效会员';
   }
 }).catch(()=>{}); // The complete report also includes both figures.
 try{
   const report=await request(ledgerQuery());
   if(grid.isConnected)ledgerOverview(report);
 }catch(error){
   if(!grid.isConnected)throw error;
   for(const card of grid.children){
     if(card.querySelector('b').textContent==='—')card.querySelector('footer').textContent='暂不可用';
   }
   status.innerHTML='完整报表加载失败 <button type="button">重试</button>';
   status.querySelector('button').onclick=route;
 }
}
function ledgerOverview(s){
 const data=overviewDays(s.days),days=data.length;
 $("#view").innerHTML='<div class="ledger-stats">'+overviewCards(s,data)+'</div>'+
 '<section class="ledger-box overview-chart" aria-label="指标趋势">'+loadingPanel('正在加载趋势图…')+'</section>'+
 '<section class="ledger-box sales-chart" hidden></section>'+
 '<section id="growth-report" class="ledger-box growth-box">'+loadingPanel('正在汇总经营数据…')+'</section>'+
 '<div class="ledger-bottom"><section class="ledger-box audit-card"><header><h2>近期账户操作 <small>（近 '+days+' 天）</small></h2><a href="#audit">查看审计日志 '+glyph('chevron-right')+'</a></header><div class="ledger-table-scroll"><table><thead><tr><th>审计时间</th><th>操作人</th><th>对象</th><th colspan="2">动作</th></tr></thead><tbody>'+
 (s.log.slice(0,3).map(l=>'<tr><td>'+esc(beijing(l.At))+'</td><td>'+esc(l.Actor||'系统')+'</td><td>'+esc(l.User||'全局')+'</td><td>'+esc(l.Action)+'</td><td><span class="logged">● 已记录</span></td></tr>').join('')||'<tr><td colspan="5" class="no-audit">所选日期内暂无操作记录</td></tr>')+
 '</tbody></table></div></section><section class="ledger-box ticket-card"><h2>待处理支持</h2><div class="ticket-detail">'+glyph('headset')+'<div><strong><b>'+num(s.pending)+'</b> 条待处理工单</strong><p>其中 '+num(s.overdue)+' 条已超时（&gt; 4 小时）</p></div></div><a class="ledger-primary" href="#support">查看收件箱 '+glyph('chevron-right')+'</a></section></div>';
 const host=$('.overview-chart');
 const pendingMetrics=new Map();
 let growth=loadGrowth(s);
 chartsModule().then(({mountTrends})=>{
   if(!host.isConnected)return;
   trendView=mountTrends(host,data,metricNames,selectedMetric,sumOpenings);
   for(const [key,days] of pendingMetrics)trendView.update(key,days);
   pendingMetrics.clear();
   const pending=growth;pending.then(rows=>{if(host.isConnected&&growth===pending)trendView.setGrowth(rows)});
 }).catch(()=>{if(host.isConnected)host.textContent='趋势图暂时无法加载，请刷新页面。'});
 const cards=[...document.querySelectorAll('#view .ledger-stat')];
 for(const [index,metric] of Object.keys(metricNames).entries()){
   const card=cards[index];card.tabIndex=0;card.setAttribute('role','button');
   const tile=document.createElement('div'),actions=document.createElement('div');
   tile.className='metric-tile';actions.className='metric-controls';
   card.replaceWith(tile);tile.append(card,actions);
   actions.innerHTML=refreshIcon(metricNames[metric]);
   actions.prepend(card.querySelector('.hint'));
   const refresh=actions.querySelector('button'),status=actions.querySelector('small');
   refresh.onclick=async()=>{
     refresh.disabled=true;delete refresh.dataset.success;refresh.setAttribute('aria-busy','true');status.textContent='';
     try{
       const next=await request(ledgerQuery());
       if(!card.isConnected)return;
       const fresh=overviewDays(next.days),temp=document.createElement('template');
       temp.innerHTML=overviewCards(next,fresh);
       const updated=temp.content.querySelectorAll('.ledger-stat')[index];
       for(const tag of ['b','footer'])card.querySelector(tag).replaceWith(updated.querySelector(tag));
       if(trendView)trendView.update(metric,fresh);
       else pendingMetrics.set(metric,fresh);
       if(metric==='accounts'){
         growth=loadGrowth(next);
         const pending=growth,rows=await pending;
         if(card.isConnected&&pending===growth)trendView?.setGrowth(rows);
       }
       refresh.title='已刷新 '+beijing(Date.now()).slice(-8);
       refresh.dataset.success='';status.textContent='已刷新';
       setTimeout(()=>{if(status.textContent==='已刷新')status.textContent=''},1800);
     }catch{status.textContent='刷新失败'}
     finally{refresh.disabled=false;refresh.removeAttribute('aria-busy')}
   };
   card.setAttribute('aria-label','查看'+metricNames[metric]+'趋势');
   card.setAttribute('aria-pressed',String(metric===selectedMetric));
   card.onclick=()=>{selectedMetric=metric;cards.forEach(it=>it.setAttribute('aria-pressed',String(it===card)));
     trendView?.select(metric)};
   card.onkeydown=e=>{if(e.target===card && (e.key==='Enter'||e.key===' ')){e.preventDefault();card.click()}};
 }
 setTicketCount(s.pending);
}
function routeDiagnostics(s){
 const r=s.routes, avg=(us,n)=>n?(us/n/1000).toFixed(1)+' ms':'—';
 const stages='<div class="ledger-stats">'+
 kpi('等待电脑接单',avg(r.pickupUs,r.picked),num(r.picked||0)+' 次已接单','手机交互请求进入队列至电脑取走的平均耗时，排除附件')+
 kpi('等待电脑回复',avg(r.replyUs,r.replied),num(r.replied||0)+' 次已回复','电脑取走请求至网关收到回复的平均耗时，包括网络传输')+
 kpi('接单前超时',num(r.pickupTimeout||0),'次请求','网关等待超时前，电脑尚未取走请求，不计客户端主动取消')+
 kpi('接单后超时',num(r.replyTimeout||0),'次请求','电脑已取走请求，但未在原请求期限内回复')+'</div>';
 return directSummary(s)+openingSummary(s.days)+stages;
}
let stopRoutes;
function routeHistory(){
 return `<section class="line-history ledger-box">
   <header class="line-heading"><div><h2>连接趋势</h2><div class="metric-controls">${refreshIcon('连接趋势')}</div></div>
   <div class="trend-switch history-dates" aria-label="统计日期" role="group">
    ${[['today','今天'],['yesterday','昨日'],['week','近 7 天'],['month','近 30 天'],['custom','自定义']].map(([k,title])=>'<button data-period="'+k+'" aria-pressed="'+(k==='week')+'">'+title+'</button>').join('')}
   </div></header>
   <form class="history-custom" hidden><input type="date" aria-label="开始日期" required>至<input type="date" aria-label="结束日期" required><button class="ledger-primary">应用</button></form>
   <div class="history-message" role="status"></div>
   <div class="history-body" hidden>
    <div class="line-summary"></div>
    <div class="line-heading chart-options"><div class="trend-switch" role="group" aria-label="趋势指标">
      <button data-measure="count">首屏来源</button><button data-measure="rate">首屏直连率</button><button data-measure="watch">直连时长占比</button><button data-measure="usage">中转流量</button>
    </div>
    <div class="trend-switch" role="group" aria-label="统计粒度" hidden><button data-step="60">每小时</button><button data-step="15">每 15 分钟</button></div>
    </div>
    <div class="line-plot" role="img"></div>
    <p class="line-note"></p>
    <div class="line-details"></div>
   </div>
 </section>`;
}
function ledgerRoutes(){
 $('#view').innerHTML=monitorPanel()+routeHistory();
 const stop=watchNetwork(),box=$('.line-history'),find=s=>box.querySelector(s);
 const dates=find('.history-dates'),form=find('form'),[start,end]=form.querySelectorAll('input');
 const refresh=find('.metric-controls button'),message=find('.history-message');
 let historyView,revision=0,current='week',range,days=[],measure='count',step=60;
 stopRoutes=()=>{stop();revision++;historyView?.dispose()};
 function draw(){
   if(!historyView)return;
   const fine=days.length===1&&measure!=='usage'&&measure!=='watch';
   find('[data-step]').parentElement.hidden=!fine;
   for(const b of box.querySelectorAll('[data-step]'))b.setAttribute('aria-pressed',String(+b.dataset.step===step));
   for(const b of box.querySelectorAll('[data-measure]'))b.setAttribute('aria-pressed',String(b.dataset.measure===measure));
   historyView.update(days,measure,fine?step:0);
 }
 function selectPeriod(name){
   for(const b of dates.querySelectorAll('button'))b.setAttribute('aria-pressed',String(b.dataset.period===name));
 }
 async function query(name,custom){
   const token=++revision,yesterday=lastDays(2).start;
   const period=name==='custom'?custom:name==='yesterday'?{start:yesterday,end:yesterday}:lastDays({today:1,week:7,month:30}[name]);
   refresh.disabled=true;message.textContent='正在更新…';selectPeriod(name);
   try{
     const report=await request('overview?'+new URLSearchParams(period));
     if(token!==revision||!box.isConnected)return;
     days=overviewDays(report.days);range=period;current=name;
     setTicketCount(report.pending);
     const totals=sumOpenings(days.map(d=>d.opened));
     const {directFirst,relayFirst,start:opened}=totals,shown=directFirst+relayFirst;
     const cells=[['首屏直连率',percent(shown?100*directFirst/shown:null)],['首屏走直连',opened?num(directFirst)+' 次':'—'],['首屏走中转',opened?num(relayFirst)+' 次':'—'],['未确认显示',opened?num(Math.max(0,opened-shown))+' 次':'—']];
     const total=k=>days.reduce((a,d)=>a+(d[k]||0),0);
     const du=total('watchDirectUs'),ru=total('watchRelayUs');
     const duration=v=>du+ru?lineDuration(Math.floor(v/1e6)):'—';
     cells.push(['直连时长占比',watchShare(du,ru)],['直连时长',duration(du)],['中转时长',duration(ru)],['中转转直连',du+ru?num(total('watchSwitches'))+' 次':'—']);
     find('.line-summary').innerHTML='<dl>'+growthCells(cells)+'</dl>';
     message.textContent=(period.start===period.end?period.start:period.start+' 至 '+period.end)+' · 北京时间';
     const details=find('.line-details');
     details.innerHTML='<details><summary>每日明细</summary><div class="ledger-table-scroll"><table><thead><tr>'+
       ['日期','直连时长占比','直连时长','中转时长','首屏走直连','首屏走中转','首屏直连率','中转后转直连','未确认显示','中转流量','尝试直连','直连尝试成功率','账号直连率'].map(label=>'<th>'+label+'</th>').join('')+
       '</tr></thead><tbody>'+days.slice().reverse().map(d=>{
         const o=d.opened,n=o.directFirst+o.relayFirst;
         const count=v=>o.start?num(v):'—';
         return '<tr>'+[d.date,watchShare(d.watchDirectUs,d.watchRelayUs),...[d.watchDirectUs,d.watchRelayUs].map(v=>d.watchDirectUs||d.watchRelayUs?lineDuration(Math.floor((v||0)/1e6)):'—'),count(o.directFirst),count(o.relayFirst),percent(n?100*o.directFirst/n:null),count(o.promoted),count(Math.max(0,o.start-n)),volume(traffic(d)),num(d.attempt||0),percent(attemptRate(d)),percent(pct(d))].map(v=>'<td>'+esc(v)+'</td>').join('')+'</tr>';
       }).join('')+'</tbody></table></div></details><details><summary>技术诊断与耗时</summary><div class="line-advanced"></div></details>';
     details.lastElementChild.ontoggle=e=>{
       if(e.target.open&&!e.target.querySelector('div').childElementCount)e.target.querySelector('div').innerHTML=routeDiagnostics(report);
     };
     find('.history-body').hidden=false;
     if(!historyView){
       try{
         const {mountRouteTrend}=await chartsModule();
         if(token!==revision||!box.isConnected)return;
         historyView=mountRouteTrend(find('.line-plot'),sumOpenings,volume);
       }catch{find('.line-plot').textContent='暂时无法加载图表，可查看下方每日明细。'}
     }
     draw();
   }catch{
     if(token!==revision)return;
     selectPeriod(current);
     message.textContent='查询失败，请重试。'+(range?'下方仍为 '+range.start+' 至 '+range.end+' 的数据。':'');
   }finally{if(token===revision)refresh.disabled=false}
 }
 refresh.onclick=()=>query(current,range);
 dates.onclick=e=>{
   const name=e.target.dataset.period;
   if(!name)return;
   form.hidden=name!=='custom';
   if(!form.hidden){
     const initial=range||lastDays(7);
     start.max=end.max=lastDays(1).end;
     start.value=initial.start;end.value=initial.end;end.setCustomValidity('');
     start.focus();
   }else query(name);
 };
 form.oninput=()=>end.setCustomValidity('');
 form.onsubmit=e=>{
   e.preventDefault();
   const span=(Date.parse(end.value)-Date.parse(start.value))/86400000;
   if(span<0||span>=90){end.setCustomValidity('请选择连续 1 至 90 天');end.reportValidity();return}
   query('custom',{start:start.value,end:end.value});
 };
 find('.chart-options').onclick=e=>{
   if(e.target.dataset.measure)measure=e.target.dataset.measure;
   else if(e.target.dataset.step)step=+e.target.dataset.step;
   else return;
   draw();
 };
 query('week');
}
function setTicketCount(n){$("#ticket-count").textContent=num(n);$("#ticket-count").hidden=!n;$("#notification").classList.toggle('has-tickets',n>0)}
function ledgerSettings(){$("#view").innerHTML='<section class="panel"><h2>当前账户</h2><p>'+esc(identity.Name)+' · '+esc(roleNames[identity.Role])+'</p><p>外观设置保存在当前浏览器。使用顶栏的主题菜单可切换浅色、深色或跟随系统。</p><button id="settings-exit">退出登录</button></section>';$("#settings-exit").onclick=()=>$("#logout").click()}
function ledgerRoute(k){
 trendView?.dispose();trendView=null;
 salesView?.dispose();salesView=null;

 document.querySelector('.overview-counts')?.remove();
 stopRoutes?.();stopRoutes=null;
 $("#crumb").textContent=nav[k];$("#ledger-tools").hidden=!["routes","overview","sponsors"].includes(k);
 $("#monogram").textContent=(identity.Name||'S').slice(0,1).toUpperCase();$("#notification").hidden=!visibleSections().includes('support');
 $("#operator-menu").hidden=true;$("#profile-trigger").setAttribute("aria-expanded","false");document.body.classList.remove("nav-open");$("#nav-toggle").setAttribute("aria-expanded","false");
 chooseRange(ledgerPeriod||lastDays(span));$("#ledger-span").value=ledgerPeriod?'custom':String(span);
}
function chooseRange(r){ledgerDraft=r;$("#ledger-range span").textContent=r.start+'　至　'+r.end}
function ledgerDialog(title,html){$("#ledger-dialog-title").textContent=title;$("#ledger-dialog-body").innerHTML=html;$("#ledger-dialog").showModal()}
function dateDialog(){
 const r=ledgerDraft||lastDays(7);ledgerDialog("统计日期",'<form id="choose-dates"><label>开始日期<input type="date" name="start" required value="'+r.start+'"></label><label>结束日期<input type="date" name="end" required max="'+lastDays(1).end+'" value="'+r.end+'"></label><p>按北京时间统计，最多可选 90 天。</p><button class="ledger-primary">应用日期</button></form>');
 $("#choose-dates").onsubmit=e=>{e.preventDefault();const f=e.target,a=f.elements.start.value,b=f.elements.end.value,d=(Date.parse(b)-Date.parse(a))/86400000;if(d<0||d>=90){f.querySelector('p').textContent="请选择连续 1 至 90 天，结束日期须晚于或等于开始日期。";return}ledgerPeriod={start:a,end:b};$("#ledger-dialog").close();route()};
}
function openFinder(){
 ledgerDialog("搜索工作台",'<input type="search" id="finder-input" maxlength="60" autocomplete="off" aria-label="搜索工作台" placeholder="输入账号、订单号、设备、工单或页面名称"><div id="finder-results" aria-live="polite"></div>');
 const input=$("#finder-input"),box=$("#finder-results");let version=0,delay;
 const draw=rows=>{box.replaceChildren();for(const [k,title,detail,query] of rows){const b=document.createElement('button');b.innerHTML='<span>'+esc(title)+'</span><small>'+esc(detail)+'</small>';b.onclick=()=>{$("#ledger-dialog").close();if(k==='accounts'){accountQuery=query||'';page=1;filter=''}if(k==='devices'||k==='transactions')ledgerRecordQuery=query||'';if(location.hash==='#'+k)route();else location.hash=k};box.append(b)}if(!rows.length)box.textContent="没有匹配结果"};
 const find=async(term,v)=>{const rows=visibleSections().filter(k=>nav[k].toLowerCase().includes(term.toLowerCase())).map(k=>[k,nav[k],'页面']);
 if(!term){draw(rows);return}
 try{const q=encodeURIComponent(term);const [users,devices,orders,tickets]=await Promise.all([request('accounts?q='+q),request('records/devices?q='+q),request('records/transactions?q='+q),request('support')]);if(v!==version||!input.isConnected)return;
 for(const r of users.Rows.slice(0,4))rows.push(['accounts',r.User,'账户',r.User]);
 for(const [k,res] of [['devices',devices],['transactions',orders]])for(const r of res.rows.slice(0,4))rows.push([k,r.Description||r.ID,nav[k],term]);
 for(const t of tickets.filter(t=>[t.Email,t.ID,t.Message].some(v=>String(v).toLowerCase().includes(term.toLowerCase()))).slice(0,4))rows.push(['support',t.Email||t.ID,'支持工单']);draw(rows)
 }catch(e){if(v===version&&input.isConnected)box.textContent=e.message}};
 input.oninput=()=>{const v=++version;clearTimeout(delay);delay=setTimeout(()=>find(input.value.trim(),v),220)};find('',0);input.focus();
}
document.addEventListener('DOMContentLoaded',()=>{
 const navLink=key=>document.querySelector('#ledger-nav a[href="#'+key+'"]');
 navLink('overview').after(navLink('routes'));
 navLink('phone-announcement').before(navLink('transactions'));
 $("#nav-toggle").onclick=()=>$("#nav-toggle").setAttribute('aria-expanded',String(document.body.classList.toggle('nav-open')));
 $("#ledger-range").onclick=dateDialog;$("#global-search").onclick=openFinder;
 $("#ledger-span").onchange=e=>{if(e.target.value==='custom'){dateDialog();e.target.value=ledgerPeriod?'custom':String(span)}else chooseRange(lastDays(Number(e.target.value)))};
 $("#run-query").onclick=()=>{const v=$("#ledger-span").value;if(v!=='custom'){span=Number(v);ledgerPeriod=null}route()};
 $("#ledger-help").onclick=()=>ledgerDialog('后台使用说明','<p>路由指标顶部显示当前连接，点击账号查看详情。下方日期只影响连接趋势，按北京时间统计。订单默认显示全部，点击「生效时间」切换先后顺序。</p><p>点击总览卡片切换趋势，点击右上角的刷新图标更新该项。首屏直连率按每次打开后第一帧的线路统计，可按小时或每 15 分钟查看。账号直连率按天去重。</p><p>在账户管理中搜索账号后可查看权益和设备。变更操作按团队角色授权，成功提交的变更可在审计日志追溯。</p>');
 $("#notification").onclick=()=>{location.hash='support'};document.querySelectorAll('[data-go]').forEach(b=>b.onclick=()=>location.hash=b.dataset.go);
 const menu=$("#operator-menu"),btn=$("#profile-trigger");btn.onclick=()=>{menu.hidden=!menu.hidden;btn.setAttribute('aria-expanded',String(!menu.hidden))};
 document.addEventListener('click',e=>{if(!menu.contains(e.target)&&!btn.contains(e.target)){menu.hidden=true;btn.setAttribute('aria-expanded','false')}});
 document.addEventListener('keydown',e=>{if(e.key==='Escape'&&!menu.hidden){menu.hidden=true;btn.setAttribute('aria-expanded','false');btn.focus()}});
});

// Aggregated only. Never export the overview's audit log or account details.
function funnelRate(a,b){return b?percent(100*a/b)+' · '+num(a)+' / '+num(b):'—'}
function openingSummary(days){
 const total={}, groups=new Map();
 function merge(obj,row){for(const [key,n] of Object.entries(row))if(Number.isSafeInteger(n)&&n>0)obj[key]=(obj[key]||0)+n}
 let peakUsers=0;
 for(const day of days||[]){
   let today=0;
   for(const [key,row] of Object.entries(day.experience||{})){
     if(!groups.has(key))groups.set(key,{peakUsers:0});
     const group=groups.get(key);
     merge(group,row);merge(total,row);
     // Each account belongs to just its first reported opening of the day.
     if(Number.isSafeInteger(row.users)&&row.users>0){
       group.peakUsers=Math.max(group.peakUsers,row.users);
       today+=row.users;
     }
   }
   peakUsers=Math.max(peakUsers,today);
 }
 const sum=field=>(days||[]).reduce((n,d)=>n+(Number.isSafeInteger(d[field])&&d[field]>0?d[field]:0),0);
 const down=sum('relayDownBytes'), minutes=sum('relayDeliveryUs')/6e7;
 const confirmed=sum('relayShownStarts'), streams=sum('relayStarts'), shownMinutes=sum('relayShownUs')/6e7;
 const shownMB=sum('relayShownBytes')/1e6, newMB=sum('relayNewBytes')/1e6, retained=sum('relayNew30');
 const volume=down>0?`<h3>中转画面与流量</h3>
 <p>中转视频下行 ${(down/1e6).toFixed(2)} MB　持续传输 ${minutes.toFixed(1)} 分钟　${minutes>=1?(down/1e6/minutes).toFixed(2)+' MB/分钟':'样本不足 1 分钟'}</p>
 ${confirmed?`<dl>
 <div><dt>确认出画后仍有传输</dt><dd>${num(confirmed)} / ${num(streams)} 条</dd></div>
 <div><dt>出画后每分钟下行</dt><dd>${shownMinutes>=1?(shownMB/shownMinutes).toFixed(2)+' MB':'不足 1 分钟'}</dd></div>
 <div><dt>新账号人均下行</dt><dd>${retained?(newMB/retained).toFixed(2)+' MB':'—'}</dd></div>
 </dl><p>确认出画后传输 ${shownMB.toFixed(2)} MB，累计 ${shownMinutes.toFixed(1)} 分钟。注册当天尝试直连、先由中转出画的样本共 ${newMB.toFixed(2)} MB，其中 ${num(retained)} 个账号连续传输满 30 秒。</p>`:'<p>尚无可匹配的出画后传输记录。</p>'}
 <details><summary>流量统计口径</summary>
 <p>总下行按实时画面通道成功写出的加密字节统计。新版 iPhone、iPad 确认显示后，只计同一连接后续的下行。跨日分开统计，同一连接相邻写入间隔超过 16 秒不计时。缺少回执、快速转直连都可能无法匹配。传输时长不能代表实际观看时长。</p>
 <p>新账号只计有明确注册日期、注册当天从首页打开画面时尝试直连并先由中转出画的样本，排除切窗和恢复。按这些样本出画后的下行总量，除以连续传输满 30 秒的去重账号数。未计协议开销，不能据此推算新增用户数或运营商账单。</p></details>`:'';
 if(!total.start)return '<section class="ledger-box growth-box"><h2>单次打开体验</h2><p>本时段尚无新版手机的显示回执。</p>'+volume+'</section>';
 function quantile(row,q,prefix="ms",count=row.shown){
   let cumulative=0;
   for(const k of Object.keys(row).filter(k=>k.startsWith(prefix)&&/^\d+$/.test(k.slice(prefix.length))).sort((a,b)=>+a.slice(prefix.length)-b.slice(prefix.length))){
     cumulative+=row[k];if(cumulative>=Math.ceil(count*q))return '≤ '+num(+k.slice(prefix.length))+' ms';
   }
   return '—';
 }
 // Bucket counts can be missing on older builds. Never compute a
 // percentile from only the faster, timed fraction of a phase.
 function phaseTime(row,key,q){
   const count=row[key], prefix=key+'Ms';
   if(!count)return '—';
   const timed=Object.keys(row).filter(k=>k.startsWith(prefix)&&/^\d+$/.test(k.slice(prefix.length)))
     .reduce((sum,k)=>sum+row[k],0);
   return timed===count?quantile(row,q,prefix,count):'—';
 }
 const phases=[['signal','信令返回'],['pair','候选对可用'],['channel','通道就绪'],['packet','直连首包'],['frame','收到完整帧'],['decode','确认解码'],['visible','直连显示']];
 const timings=phases.map(([key,label])=>'<tr>'+[label,num(total[key]||0),phaseTime(total,key,.5),phaseTime(total,key,.95)]
   .map(v=>'<td>'+esc(v)+'</td>').join('')+'</tr>').join('');
 const rate=row=>funnelRate(row.first||0,row.start||0);
 const reconnectRate=row=>row.observed30?funnelRate(row.interrupted30||0,row.observed30):'—';
 const coverage=row=>row.directObservation?funnelRate(row.observed30||0,row.directObservation):'—';
 const resolved=r=>(r.outShown||0)+(r.outTimeout||0)+(r.outDecode||0)+(r.outCapture||0)+(r.outDenied||0);
 const finalRate=r=>resolved(r)?funnelRate(r.outShown||0,resolved(r)):'—';
 const recovery=row=>row.relayFirst?funnelRate(row.promoted||0,row.relayFirst):'—';
 const translated={ios:'iPhone',ipad:'iPad',android:'安卓',windows:'Windows',macos:'Mac',unknown:'未知',cold:'冷启动',warm:'预热',open:'打开',resume:'恢复',switch:'切窗',cell:'蜂窝',wifi:'Wi-Fi',other:'其他',wired:'有线',hd:'高清',auto:'自动',smooth:'流畅',responsive:'响应优先',original:'原画'};
 const body=Array.from(groups).sort((a,b)=>b[1].start-a[1].start).map(([key,r])=>{
   const name=key.split('.').map(k=>translated[k]||k).join(' ');
   return '<tr>'+[name,num(r.peakUsers),funnelRate(r.firstUsers||0,r.users||0),num(r.start),num(r.attempt||0),rate(r),finalRate(r),num(r.outRecovered||0),num(r.shown||0),quantile(r,.5),quantile(r,.95),phaseTime(r,'channel',.95),phaseTime(r,'visible',.95),recovery(r),reconnectRate(r),coverage(r),num(r.freeze||0),r.gapEvents?num(r.gapEvents):r.freeze?"—":"0"].map(v=>'<td>'+esc(v)+'</td>').join('')+'</tr>';
 }).join('');
 const n=k=>num(total[k]||0);
 return `<section class="ledger-box growth-box"><header><h2>单次打开体验</h2><small>按手机每次选择画面统计，重试归入同一次打开</small></header>
 <dl>${growthCells([['最终出画率',finalRate(total)],['首轮直连先出画',rate(total)],['中转转直连',recovery(total)]])}</dl>
 ${total.outcome?`<p>新版结果回执 ${n('outcome')} 次　确认出画 ${n('outShown')} 次，其中超时后出画 ${n('outRecovered')} 次。</p>
 <p>未出画　超时 ${n('outTimeout')} 次　采集失败 ${n('outCapture')} 次　解码错误 ${n('outDecode')} 次　访问受限 ${n('outDenied')} 次</p>
 <p>最终出画率按每次打开计算，直连或中转确认显示均算成功。未显示时最多观察约 90 秒。排除提前取消 ${n('outCancel')} 次、显示无法确认 ${n('outUnknown')} 次及未收到结果回执的打开（含旧版）。</p>`:'<p>尚无新版结果回执，最终出画率暂不可用。</p>'}
 <dl>${growthCells([['打开次数',n('start')],['首帧 P50',quantile(total,.5)],['首帧 P95',quantile(total,.95)]])}</dl>
 <p>中转切回直连 P50　${esc(quantile(total,.5,"promotedMs",total.promoted))}　P95　${esc(quantile(total,.95,"promotedMs",total.promoted))}</p>
 ${volume}<p>每天首次上报的打开中，首轮直连先出画 ${n('firstUsers')} / ${n('users')} 人天。跨日可重复。单日最多 ${num(peakUsers)} 个不同账号，${peakUsers>=200?'已达到 200 个账号的整体参考量，仍需按版本和网络分组比较':'未达到单日 200 个账号的参考量'}。</p>
 <p>直连先出画后，30 秒内重新建连　${esc(reconnectRate(total))}　可判定比例　${esc(coverage(total))}</p>
 <p>打开 ${n('start')} 次　已显示 ${n('shown')} 次　直连显示 ${n('visible')} 次　中转显示 ${n('relayVisible')} 次　取消 ${n('cancel')} 次　权限拒绝 ${n('denied')} 次　超时 ${n('timeout')} 次</p>
 <details><summary>查看直连各阶段耗时</summary>
 <div class="ledger-table-scroll"><table><thead><tr><th>从选择画面到</th><th>已上报次数</th><th>P50</th><th>P95</th></tr></thead><tbody>${timings}</tbody></table></div>
 <p>每项都是从选择画面起算的累计时间，包含稍后转为直连的样本。各阶段上报量可能不同，分位数不能相减。时间记录不全时显示 —。</p>
 <p>显示未确认 ${n('renderUnknown')}　采集报错 ${n('captureError')}　未收包 ${n('noPacket')}　组帧未完成 ${n('frameIncomplete')}　解码报错 ${n('decodeError')}</p>
 </details>
 <details><summary>查看手机与电脑版本、网络及画质分组</summary>
 <div class="ledger-table-scroll"><table><thead><tr>${['组合','单日最多账号','每日首次直连先出画','打开','协商','首轮先出画','最终出画率','超时后出画','已显示','首帧 P50','首帧 P95','通道就绪 P95','直连显示 P95','中转转直连','直连 30 秒内重连','可判定比例','有停顿的打开','停顿次数'].map(k=>'<th>'+k+'</th>').join('')}</tr></thead><tbody>${body}</tbody></table></div>
 <p>重连率仅统计直连先出画、且已报告重新建连或观察满 30 秒的打开。提前结束且未报告重连的 ${num((total.directObservation||0)-(total.observed30||0))} 次暂无法判定。换网交接也可能重新建连。旧数据缺少观察标记，单独保留全部线路重连计数 ${n('reconnect')} 次。</p>
 <p>分位数为已显示样本的分桶上界。首次出画后观察满 30 秒 ${n('complete30')} 次，较高热状态 ${n('thermal')} 次。中转转直连按先看到中转画面、后看到直连画面的比例统计，时间从中转首次显示算起。新版从操作开始计时，等待下一帧超过 500 ms 记一次停顿，结束观察时仍在等待也计入，连续操作合并，每次打开最多 8 次。苹果端按可见帧提交、安卓端按渲染回执统计。旧版按帧间隔统计，请按版本比较。两条线路可同时计入，缺报不补算。</p></details></section>`;
}
function directSummary(s){
 const r=s.routes;
 if(!('viewers' in r))return '';
 const ice=Object.keys(r).filter(k=>k==='ice'||k.startsWith('ice_')).reduce((n,k)=>n+r[k],0);
 const samples=r.under1s+r.under3s+r.under8s+r.slow;
 const unknown=Math.max(0,r.attempt-r.direct-ice-r.gather-r.signal-r.media);
 return `<section class="ledger-box growth-box">
 <header><h2>直连体验</h2><small>按北京时间逐日去重，多日合计为账号人天</small></header>
 <dl>${growthCells([['当天首次尝试成功',funnelRate(r.firstDirect,r.viewers)],['当天至少成功一次',funnelRate(r.everDirect,r.viewers)],['首帧回报用时小于 3 秒',funnelRate(r.under1s+r.under3s,samples)]])}</dl>
 <dl>${growthCells([['直连时长占比',watchShare(r.watchDirectUs,r.watchRelayUs)],['直连 / 中转时长',lineDuration(Math.floor((r.watchDirectUs||0)/1e6))+' / '+lineDuration(Math.floor((r.watchRelayUs||0)/1e6))],['中转转直连',num(r.watchSwitches||0)+' 次']])}</dl>
 <p>按设备连续信号估算，间隔超过 16 秒不计。中转后收到直连首帧上报计一次切换。仅统计功能上线后的时段。</p>
 <p>观测到远控 ${r.remoteActive?num(r.remoteActive)+" 人天":"—"}　·　当天首次失败、后来成功 ${r.viewers?num(r.everDirect-r.firstDirect)+" 人天":"—"}</p>
 <details><summary>查看失败阶段与统计范围</summary>
 <p>候选收集 ${num(r.gather)}　协商 ${num(r.signal)}　ICE 建连 ${num(ice)}　画面启动 ${num(r.media)}　无结果 ${num(unknown)}</p>
 <p>两端有公网映射仍失败 ${num(r.ice_bothMap)}　手机缺映射 ${num(r.ice_phoneMap)}　电脑缺映射 ${num(r.ice_hostMap)}　双方缺映射 ${num(r.ice_noMap)}　地址族不匹配 ${num(r.ice_family)}　数据通道 ${num(r.ice_channel)}</p>
 <p>按服务端收到的尝试和首帧回报计时，包含上报延迟。按次失败仅计有上报的阶段。无结果包含旧版、主动取消、进行中或丢失上报。新增指标从部署起采集，首日为部分数据，历史未采集时段不补算。</p></details></section>`;
}
function growthCells(items){
 return items.map(([k,v])=>'<div><dt>'+esc(k)+'</dt><dd>'+esc(v)+'</dd></div>').join('')
}
let growthSequence=0;
async function loadGrowth(s){
 const token=++growthSequence;
 const box=document.getElementById('growth-report');
 if(!box)return;
 const period={start:s.days[0].date,end:s.days.at(-1).date};
 try{
  const g=await request('overview?growth=1&'+new URLSearchParams(period));
  if(!box.isConnected||token!==growthSequence)return;
  const add=f=>g.Days.reduce((n,d)=>n+f(d),0);
  const rate=f=>funnelRate(add(d=>f(d).Hits),add(d=>f(d).Eligible));
  const money=m=>Object.entries(m).sort().map(([k,n])=>k+' '+(n/1000).toFixed(2)).join('  ·  ')||'—';
  const orders=add(d=>d.PaidOrders),invited=add(d=>d.Invited);
  const amounts=Object.create(null);
  for(const day of g.Days)for(const [k,v] of Object.entries(day.Gross))amounts[k]=(amounts[k]||0)+v;
  box.innerHTML=`<header><h2>经营与留存</h2><button type="button">导出每日数据 ↓</button></header>
  <dl>${growthCells([['期间付费账号',num(g.PeriodPayers)],['实付订单 · 其中买断',num(orders)+' · '+num(add(d=>d.Lifetime))],['注册首 7 天付费',rate(d=>d.Pay7)],['次日远控',rate(d=>d.Remote.D1)],['第 7 天远控',rate(d=>d.Remote.D7)],['第 30 天远控',rate(d=>d.Remote.D30)],['到期续费估算',rate(d=>d.Renew7)],['填码后激活',funnelRate(add(d=>d.Activated),invited)],['填码后付费',funnelRate(add(d=>d.InvitedPaid),invited)]])}</dl>
  <p>期间交易额　${esc(money(amounts))}</p><p>当前 Apple 订阅月化估算　${esc(money(g.MRR))}</p>
  <details><summary>查看发送留存和统计口径</summary>
  <dl>${growthCells([['次日发送',rate(d=>d.D1)],['第 7 天发送',rate(d=>d.D7)],['第 30 天发送',rate(d=>d.D30)]])}</dl>
  <p>发送按注册日分组，远控按回访日分组，统计当天有直连首帧回报或实时中转下行的账号。只统计已完整观察的日期。— 表示缺少样本。当前有 ${num(g.UncertainRegistration)} 个账号缺少精确注册时间，未纳入分组。</p>
  <p>仅计确认正金额订单，排除礼品码、已撤销、仅核验权益和缺交易日期的记录。续费按原订阅到期前 24 小时至到期后 7 天内下一笔 Apple 续费估算。月化按当前有效 Apple 订阅分币种折月，不含永久买断，未扣平台费和税费。</p></details>`;
  box.querySelector('button').onclick=()=>{
   const file=new Blob([JSON.stringify({growth:g,routes:s.days},null,2)],{type:'application/json'});
   const a=document.createElement('a');a.href=URL.createObjectURL(file);a.download='Sharkode-'+period.start+'-'+period.end+'.json';a.click();
   setTimeout(()=>URL.revokeObjectURL(a.href),10000)
  };
  const sales=$('.sales-chart');
  chartsModule().then(({mountSales})=>{
    if(!box.isConnected||token!==growthSequence)return;
    salesView?.dispose();sales.hidden=false;
    salesView=mountSales(sales,g.Days);
    const action=document.createElement('div');
    action.className='metric-controls';
    action.innerHTML=refreshIcon('付费趋势');
    sales.querySelector('h2').append(action);
    const button=action.querySelector('button');
    button.onclick=async()=>{
      button.disabled=true;
      const result=await loadGrowth(s);
      if(button.isConnected){
        button.disabled=false;
        if(!result)action.querySelector('small').textContent='刷新失败';
      }
    };
  }).catch(()=>{if(box.isConnected){sales.hidden=false;sales.textContent='金额趋势暂不可用'}});
  return g.Days;
 }catch(e){
   if(token!==growthSequence||!box.isConnected)return;
   box.textContent='经营数据暂不可用，请重新查询。';
   const note=$('.sales-chart .sales-note');
   if(note)note.textContent='刷新失败，当前为上次成功查询的数据。';
 }
}
