// Part of the owner console. Reuse the console's period picker, request and form handling.
const sponsorPanel = (() => {
  const languages = {"zh-CN":"简体中文",en:"英语","zh-TW":"繁体中文",ja:"日语",ko:"韩语",es:"西班牙语"};
  const rate = (numerator,denominator) => percent(denominator ? numerator/denominator*100 : null);
  const values = s => [num(s.Views),num(s.Viewers),num(s.Clicks),num(s.Clickers),rate(s.Clicks,s.Views),rate(s.Clickers,s.Viewers)];
  const labels = ["曝光次数","曝光访客","点击次数","点击访客","点击率","访客点击率"];
  const empty = {Views:0,Viewers:0,Clicks:0,Clickers:0};
  const clock = n => n ? beijing(n*1000).slice(0,16).replace(" ","T") : "";
  const unix = s => s ? Date.parse(s+":00+08:00")/1000 : 0;
  const status = (ad,now) => ad.Archived?"已归档":!ad.Enabled?"已暂停":
    ad.End && ad.End<=now?"已结束":ad.Start>now?"待投放":"投放中";
  const metricHeaders = () => labels.map(l=>'<th>'+l+'</th>').join("");
  const metricCells = s => values(s).map(v=>'<td>'+v+'</td>').join("");
  let filter="未归档", query="";

  function exportDays(report,rows) {
    const csv=[["日期","广告 ID","广告名称",...labels]];
    for (const row of rows) for (const date of report.days) {
      const s=row.Days[date]||empty;
      csv.push([date,row.Ad.ID,row.Ad.Name,s.Views,s.Viewers,s.Clicks,s.Clickers,...values(s).slice(4)]);
    }
    const safe=value=>'"'+String(value).replace(/^[\s]*[=+@-]/,"'$&").replaceAll('"','""')+'"';
    const blob=new Blob(["\uFEFF"+csv.map(row=>row.map(safe).join(",")).join("\r\n")],{type:"text/csv;charset=utf-8"});
    const link=document.createElement("a");
    link.href=URL.createObjectURL(blob);
    link.download="Sharkode-广告日报-"+report.days[0]+"-"+report.days.at(-1)+".csv";
    link.click();
    setTimeout(()=>URL.revokeObjectURL(link.href),5000);
  }

  function audience(report,stats,overview=false){
    if(!stats)return "";
    const reach=stats.Reached;
    const known=stats.Mobile+stats.Desktop;
    const facts=overview?[["官网访客",num(report.site)],["首页访客",num(report.home)],["全站独立 IP",num(report.siteIPs)]]:[];
    facts.push(["广告触达率",rate(reach,report.site)],["广告独立 IP",num(stats.IPs)],
      ["平均可见时长",stats.Timed?(stats.VisibleMS/stats.Timed/1000).toFixed(1)+" 秒":"—"]);
    const split=known?'<div class="audience-split"><span>移动端 '+rate(stats.Mobile,known)+'</span><meter min="0" max="'+known+'" value="'+stats.Mobile+'"></meter><span>电脑端 '+rate(stats.Desktop,known)+'</span></div>':"";
    return `<section class="ad-audience"><h3>访客与触达</h3>
      ${report.since&&report.days.at(-1)>=clock(report.since).slice(0,10)?
      '<dl>'+growthCells(facts)+'</dl>'+split+'<p class="ad-note">按曝光次数统计设备 · '+num(stats.Unknown)+' 次设备未知 · '+num(stats.Timed)+' 次曝光有时长采样。新指标从 '+clock(report.since).replace("T"," ")+' 起采集。</p>':
      '<p>该区间还没有新指标采样。</p>'}</section>`;
  }

  function access(row){
    const enabled=row.SharedUntil>Date.now();
    ledgerDialog("广告主看板",`<section class="ad-access"><h3>${esc(row.Ad.Name)}</h3>
      <p>持链接者可以查看这一条广告最近 90 天内的汇总和日报。请只发给对应广告主。</p>
      <p>${enabled?"当前链接有效至 "+clock(row.SharedUntil/1000).replace("T"," "):"当前没有有效链接"}</p>
      <button class="primary" data-access="issue">${enabled?"重置链接":"生成 30 天只读链接"}</button>
      ${enabled?'<button data-access="revoke">撤销链接</button>':""}
      <div role="status"></div></section>`);
    const box=$(".ad-access"),note=box.querySelector('[role=status]');
    const buttons=box.querySelectorAll("[data-access]");
    for(const b of buttons)b.onclick=async()=>{
      const action=b.dataset.access;
      if(enabled&&!confirm("原链接将立即失效，确定"+b.textContent+"？"))return;
      buttons.forEach(t=>t.disabled=true);
      try{
        const result=await request("sponsors/access",{ID:row.Ad.ID,Previous:row.SharedUntil||0,Action:action});
        row.SharedUntil=result.until;
        if(!box.isConnected)return;
        if(!result.token){access(row);return}
        box.innerHTML='<p>链接仅在此显示一次，有效至 '+clock(result.until/1000).replace("T"," ")+'</p><input type="text" readonly aria-label="只读链接"><button class="primary">复制链接</button>';
        const field=box.querySelector("input"),copy=box.querySelector("button");
        field.value=location.origin+"/ad-report/#"+result.token;
        copy.onclick=async()=>{
          try{await navigator.clipboard.writeText(field.value);copy.textContent="已复制"}
          catch{field.select();copy.textContent="请手动复制"}
        };
      }catch(e){note.textContent=e.message;buttons.forEach(t=>t.disabled=false)}
    };
  }

  function detail(report,row) {
    const {Ad:a,Days:days}=row;
    const max=Math.max(1,...Object.values(days).map(s=>Math.max(s.Views,s.Clicks)));
    const bars=report.days.map(date=>{
      const s=days[date]||empty;
      return '<div title="'+date+' · 曝光 '+s.Views+' · 点击 '+s.Clicks+'"><i style="height:'+s.Views*100/max+'%"></i><i style="height:'+s.Clicks*100/max+'%"></i></div>';
    }).join("");
    ledgerDialog("广告效果",`<section class="ad-report">
      <div class="panel-heading"><b>${esc(a.Name)}</b><button id="export-one">导出日报</button></div>
      <p>${esc(a.Copy['zh-CN'].Intro)} ${esc(a.Copy['zh-CN'].Offer)}</p>
      <a href="${esc(a.URL)}" rel="noopener noreferrer" target="_blank">${esc(a.URL)} ↗</a>
      ${audience(report,row.Audience)}
      <div class="ad-legend"><span>曝光次数</span><span>点击次数</span></div><div class="ad-bars">${bars}</div>
      <div class="panel-heading"><small>${report.days[0]}</small><small>${report.days.at(-1)}</small></div>
      <div class="table-wrap"><table><thead><tr><th>北京时间</th>${metricHeaders()}</tr></thead>
      <tbody><tr><th>区间汇总</th>${metricCells(row.Total)}</tr>
      ${report.days.slice().reverse().map(d=>'<tr><td>'+d+'</td>'+metricCells(days[d]||empty)+'</tr>').join("")}</tbody></table></div>
      </section>`);
    $("#export-one").onclick=()=>exportDays(report,[row]);
  }

  async function raster(file) {
    if(file.size>12*1024*1024||!["image/jpeg","image/webp","image/png"].includes(file.type)) throw Error("请选择 12 MB 以内的 PNG、JPEG 或 WebP 图片");
    const bitmap=await createImageBitmap(file);
    try {
      const c=document.createElement("canvas");
      const scale=Math.min(1,800/bitmap.width,320/bitmap.height);
      c.width=Math.max(1,Math.round(bitmap.width*scale));
      c.height=Math.max(1,Math.round(bitmap.height*scale));
      const ctx=c.getContext("2d");
      ctx.imageSmoothingQuality="high";ctx.drawImage(bitmap,0,0,c.width,c.height);
      return c.toDataURL("image/png");
    } finally { bitmap.close(); }
  }

  function edit(ad) {
    const a=ad||{ID:"",Rank:10,Version:0,Copy:{}};
    const fields=Object.entries(languages).map(([lang,label])=>{
      const copy=a.Copy[lang]||{};
      return `<fieldset data-copy="${lang}" ${lang==="zh-CN"?"":"hidden"}>
        <label>${label}介绍<textarea maxlength="250" rows="2" name="intro-${lang}" ${lang==="zh-CN"?"required":""}>${esc(copy.Intro)}</textarea></label>
        <label>活动文案（选填）<input name="offer-${lang}" maxlength="180" value="${esc(copy.Offer)}"></label></fieldset>`;
    }).join("");
    let image="",clear=false,pending=false,uploadError="";
    workspaceForm(ad?"编辑广告":"新增广告",`
      <div class="ad-form">
      <div class="ad-pair"><label>广告名称<input required name="Name" maxlength="60" value="${esc(a.Name)}"></label>
      <label>排序 · 数字小的靠前<input type="number" min="0" max="9999" name="Rank" required value="${a.Rank}"></label></div>
      <label>落地页链接<input name="URL" required maxlength="1800" type="url" placeholder="https://" value="${esc(a.URL)}"></label>
      <div class="ad-pair"><label>开始时间 · 北京时间<input type="datetime-local" name="Start" value="${clock(a.Start)}"></label>
      <label>结束时间 · 北京时间<input type="datetime-local" name="End" value="${clock(a.End)}"></label></div>
      <small>时间留空表示立即开始或长期有效。换广告主或单独比较新一期效果，请新增广告。</small>
      <div class="ad-upload"><label>品牌标识（选填）<input id="ad-file" type="file" accept="image/png,image/jpeg,image/webp"></label>
      <button type="button" id="ad-clear">仅显示名称</button></div>
      <label>文案语言<select id="ad-lang">${Object.entries(languages).map(([k,v])=>'<option value="'+k+'">'+v+'</option>').join("")}</select></label>
      <small>简体中文必填。其他语言的介绍留空时沿用简体中文。</small>
      ${fields}
      <div class="ad-preview"><strong></strong><span></span><b>→</b></div>
      <div class="panel-heading"><label class="toggle"><input type="checkbox" name="Enabled" ${a.Enabled?"checked":""}> 启用投放</label>
      <button class="ledger-primary" type="submit">保存广告</button></div></div>`,
      async data=>{
        if(pending)throw Error("标识处理中，请稍候");
        if(uploadError)throw Error(uploadError);
        const Copy={};
        for(const lang in languages){
          const Intro=data['intro-'+lang].trim(),Offer=data['offer-'+lang].trim();
          if(!Intro&&(Offer||lang==="zh-CN"))throw Error("请填写"+languages[lang]+"介绍");
          if(Intro)Copy[lang]={Intro,Offer};
        }
        await request("sponsors",{Action:"save",Image:image.split(",")[1]||"",ClearLogo:clear,
          Ad:{ID:a.ID,Version:a.Version,Name:data.Name,URL:data.URL,Rank:Number(data.Rank),Start:unix(data.Start),End:unix(data.End),Enabled:!!data.Enabled,Copy}});
        filter="未归档";query="";
      });
    const form=$("#workspace-form form"), lang=$("#ad-lang"),file=$("#ad-file");
    const preview=()=>{
      for(const f of form.querySelectorAll("fieldset"))f.hidden=f.dataset.copy!==lang.value;
      const logo=clear?"":image||a.Logo;
      const v=lang.value;
      const text=k=>form.elements[k].value.trim();
      const active=text("intro-"+v)?v:"zh-CN";
      const name=$(".ad-preview strong");
      name.textContent=text("Name")||"品牌";
      if(logo){
        const img=new Image(); img.src=logo;img.alt=name.textContent;
        if(logo==="/media/ciyuan1688.webp")img.className="ad-seed";
        name.replaceChildren(img);
      }
      const offer=document.createElement("em");offer.textContent=text("offer-"+active);
      $(".ad-preview span").replaceChildren(text("intro-"+active)||"广告预览"," ",offer);
    };
    lang.onchange=preview;
    form.oninput=preview;
    form.querySelector('[name="intro-zh-CN"]').oninvalid=()=>{lang.value="zh-CN";preview()};
    file.onchange=async()=>{
      if(!file.files[0])return;
      pending=true;file.disabled=true;$("#ad-clear").disabled=true;uploadError="";
      try{image=await raster(file.files[0]);clear=false;}
      catch(e){uploadError=e.message;}
      finally{pending=false;file.disabled=false;$("#ad-clear").disabled=false;$("#workspace-status").textContent=uploadError;preview();}
    };
    $("#ad-clear").onclick=()=>{clear=true;file.value="";image=uploadError="";$("#workspace-status").textContent="";preview()};
    preview();
  }

  async function showHistory(node,days){
    try{
      const res=await fetch("/manage/api/home-history",{cache:"no-store"});
      if(!res.ok)throw Error();
      const history=await res.json();
      const rows=days.filter(day=>Number.isSafeInteger(history[day])).sort();
      if(!rows.length)return;
      const cells=rows.map(day=>[day.slice(5)+(day==="2026-12-18"?" 截至 15:21:25":""),num(history[day])]);
      cells.unshift(["已恢复请求合计",num(rows.reduce((sum,day)=>sum+history[day],0))]);
      node.innerHTML='<h3>历史首页请求 · 2026 年 12 月</h3><dl>'+growthCells(cells)+'</dl><p class="ad-note">仅汇总所选区间内已恢复的日志。按北京时间统计首页 GET 请求，包含重复访问和可能的自动流量，不计入广告曝光或点击率。</p>';
    }catch{node.textContent="历史首页请求暂时无法加载，广告统计不受影响。"}
    node.hidden=false;
  }

  return report=>{
    const {rows,total,now}=report;
    const states=["未归档","全部","投放中","待投放","已暂停","已结束","已归档"];
    $("#view").innerHTML=`<section class="ledger-box growth-box ad-summary">
      <header><h2>官网首页 · 赞助商</h2><small>全部广告 · 含历史投放</small></header>
      <dl>${growthCells(labels.map((label,i)=>[label,values(total)[i]]))}</dl>
      ${audience(report,report.audience,true)}
      <section id="home-history" class="ledger-box" hidden></section>
      <details><summary>统计口径与数据范围</summary>
      <p>按北京时间统计最近 90 天。2026 年 12 月 18 日调整后，页面在前台且广告可见面积达到 20% 即计曝光，提前点击也计曝光。此前要求至少 50% 可见满 1 秒，历史数据不重算。每个页面每条广告每天最多计一次曝光、64 次点击。</p>
      <p>点击率 = 点击次数 ÷ 曝光次数，可能超过 100%。访客点击率 = 点击访客 ÷ 曝光访客。访客按浏览器标识在所选区间去重，总览跨广告去重。清除存储或跨设备会分开计算。未统计开启拒绝追踪的浏览器。</p>
      <p>触达率为有新采样的曝光访客占同期官网访客的比例。独立 IP 按区间去重，同一网络可有多名访客。移动端含平板，设备占比按可识别的曝光次数统计。</p>
      <p>可见时长累计广告在前台达到曝光可见比例的时间，每次最多 30 分钟。提前离开或断网可能少计。排除已知爬虫标识、预取请求及网页端 700 毫秒内的重复点击。</p>
      <p>点击代表尝试访问落地页。这里没有广告主站内注册或付款数据。编辑文案保留同一广告的历史。</p></details>
      </section>
      <div class="panel-heading ad-controls"><div class="editor-filters"><input id="ad-query" type="search" value="${esc(query)}" aria-label="搜索广告" placeholder="搜索名称或链接">
      <select id="ad-filter" aria-label="投放状态">${states.map(s=>'<option '+(filter===s?'selected':'')+'>'+s+'</option>').join("")}</select></div>
      <div class="editor-filters"><button id="ad-export">导出日报</button><button id="ad-new" class="ledger-primary">＋ 新增广告</button></div></div>
      <div class="table-wrap"><table class="ad-table"><thead><tr><th>排序</th><th>广告</th><th>状态</th>${metricHeaders()}<th>操作</th></tr></thead><tbody id="ad-rows"></tbody></table></div>
      <p class="ad-note">时间为北京时间。投放中的广告按排序展示在首页，已打开的页面约 1 分钟内同步。点击「查询」刷新统计。</p>`;
    if(report.days.some(day=>day>="2026-12-16" && day<="2026-12-18"))showHistory($("#home-history"),report.days);
    let visible;
    function draw(){
      visible=rows.filter(({Ad:a})=>(filter==="未归档"?!a.Archived:filter==="全部"||status(a,now)===filter)&&
        (a.Name+" "+a.URL).toLowerCase().includes(query.trim().toLowerCase()));
      $("#ad-export").disabled=!visible.length;
      $("#ad-rows").innerHTML=visible.map(({Ad:a,Total:s},i)=>{
        const state=status(a,now);
        const schedule=[a.Start?clock(a.Start).replace('T',' '):'不限',a.End?clock(a.End).replace('T',' '):'长期'].join(' — ');
        const action=(key,label)=>'<button data-action="'+key+'">'+label+'</button>';
        return `<tr data-row="${i}"><td>${a.Rank}</td>
          <td><strong>${esc(a.Name)}</strong><small>${esc(new URL(a.URL).hostname)}</small></td>
          <td><span class="badge ${state==='投放中'?'live':state==='待投放'?'hold':'stop'}" title="${esc(schedule)}">${state}</span>
          ${a.Start||a.End?'<small>'+esc(schedule)+'</small>':''}</td>${metricCells(s)}
          <td>${action("detail","效果")}${action("access","广告主看板")}${a.Archived?action("restore","恢复"):
          action("edit","编辑")+(state==="已结束"?"":a.Enabled?action("pause","暂停"):action("enable","启用"))+action("archive","归档")}</td></tr>`;
      }).join("")||'<tr><td colspan="10" class="empty">没有匹配的广告</td></tr>';
    }
    $("#ad-query").oninput=e=>{query=e.target.value;draw()};
    $("#ad-filter").onchange=e=>{filter=e.target.value;draw()};
    $("#ad-export").onclick=()=>exportDays(report,visible);
    $("#ad-new").onclick=()=>edit();
    $("#ad-rows").onclick=async event=>{
      const button=event.target.closest("button");if(!button)return;
      const row=visible[button.closest("tr").dataset.row],action=button.dataset.action;
      if(action==="access")return access(row);
      if(action==="detail")return detail(report,row);
      if(action==="edit")return edit(row.Ad);
      if(action==="archive"&&!confirm("归档「"+row.Ad.Name+"」并停止展示？历史统计会保留。"))return;
      button.disabled=true;
      try{
        await request("sponsors",{Action:action,Ad:{ID:row.Ad.ID,Version:row.Ad.Version}});
        if(button.isConnected){filter="未归档";await route()}
      }catch(e){button.disabled=false;msg(e.message)}
    };
    draw();
  };
})();
