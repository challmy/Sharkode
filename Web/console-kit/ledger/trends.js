import {init,graphic} from '../vendor/echarts-6.1.0/charts.js';

const fmt=(n,digits=2)=>n==null?'—':n.toLocaleString('zh-CN',{maximumFractionDigits:digits});
const signed=(n,f=fmt)=>n==null?'—':(n>0?'+':'')+f(n);
const dateLabel=d=>d.length>10?d.slice(11):d.slice(5).replace('-','/');
const average=a=>a.length?a.reduce((sum,n)=>sum+n,0)/a.length:null;
const valueAt=(row,key)=>{
  if(key==='traffic')return (row.ws||0)+(row.rpc||0);
  if(key==='direct'&&row.opened){
    const {directFirst,relayFirst,first,start}=row.opened;
    if(row.firstAttempt)return start?100*first/start:null;
    return directFirst+relayFirst?100*directFirst/(directFirst+relayFirst):null;
  }
  if(key==='direct')return row.viewers&&Number.isFinite(row.everDirect)?100*row.everDirect/row.viewers:null;
  return row[key]??null;
};

// Never impute a missing snapshot, or infer registrations from account balances.
export function seriesRows(days,key,registrations){
  return days.map((day,i)=>{
    const value=valueAt(day,key),previous=i?valueAt(days[i-1],key):null;
    const delta=value==null||previous==null?null:value-previous;
    const rate=delta==null||!previous?null:100*delta/previous;
    return {date:day.date,value,delta,rate,added:registrations.get(day.date)??null};
  });
}

// At a glance the cards show direction only. Do not join gaps in daily snapshots.
function showMiniTrends(host,days,keys,only){
  const cards=host.parentElement.querySelectorAll('.ledger-stat');
  keys.forEach((metric,i)=>{
    if(only&&metric!==only)return;
    cards[i].querySelector(".trend-mini")?.remove();
    const values=days.map(day=>valueAt(day,metric));
    if(values.length<4||values.some(v=>v==null))return;
    const low=Math.min(...values),range=Math.max(...values)-low;
    if(!range)return;
    const points=values.map((n,j)=>[2+76*j/(values.length-1),25-22*(n-low)/range].map(v=>v.toFixed(1)).join(',')).join(' ');
    cards[i].insertAdjacentHTML('beforeend',`<svg class="trend-mini" viewBox="0 0 80 28" aria-hidden="true">
      <polyline points="${points}" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round" fill="none"/>
    </svg>`);
  });
}

export function openingSlots(day,step,sum){
  const pad=n=>String(n).padStart(2,'0');
  const at=t=>pad(Math.floor(t/60))+':'+pad(t%60);
  return Array.from({length:1440/step},(_,i)=>{
    const samples=[];
    for(let t=i*step;t<(i+1)*step;t+=15)samples.push(day.openSlots?.[at(t)]);
    return {date:day.date+' '+at(i*step),opened:sum(samples)};
  });
}

export function mountTrends(host,days,names,initial,sum){
  const base=days,cache=new Map();
  showMiniTrends(host,days,Object.keys(names));
  let key=initial,mode='value',rows=[],registrations=new Map(),loading=true;
  let left=0,right=days.length-1;
  host.innerHTML=`
    <header><div><h2></h2><small class="trend-range"></small></div>
      <div class="trend-switch" role="group" aria-label="趋势视图">
        <button data-view="value">趋势</button><button data-view="rate">日变化率</button><button data-view="table">每日明细</button>
      </div>
    </header>
    <div class="direct-tools" hidden>
      <select aria-label="直连口径"><option value="screen">首屏直连率</option><option value="first">首次尝试成功率</option><option value="account">账号直连率</option></select>
      <div><select aria-label="统计粒度"><option value="0">按日</option><option value="60">每小时</option><option value="15">每 15 分钟</option></select></div>
      <div hidden><select aria-label="查看日期"></select></div>
    </div>
    <dl class="trend-totals" aria-live="polite"></dl>
    <div class="trend-canvas" role="img"></div>
    <div class="trend-table" hidden></div>
    <div class="trend-foot"><span></span><button type="button">重置区间</button></div>`;
  const find=sel=>host.querySelector(sel),plot=find('.trend-canvas'),table=find('.trend-table');
  const reset=find('.trend-foot button');
  const tools=find('.direct-tools'),[basis,granularity,picker]=tools.querySelectorAll('select');
  const fine=()=>key==='direct'&&basis.value!=='account'&&+granularity.value>0;
  const openings=()=>key==='direct'&&basis.value!=='account';
  function setDates(data){
    const selected=picker.value;
    picker.replaceChildren(...data.slice().reverse().map(d=>new Option(d.date,d.date)));
    picker.tomselect?.sync();
    picker.value=data.some(d=>d.date===selected)?selected:data.at(-1).date;
  }
  setDates(days);
  tools.onchange=()=>select(key,true);
  const chart=init(plot,null,{renderer:'canvas'});
  const scales=[[1e12,'TB'],[1e9,'GB'],[1e6,'MB'],[1e3,'KB'],[1,'B']];
  const size=n=>{
    const [scale,u]=scales.find(([s])=>Math.abs(n)>=s)||scales.at(-1);
    return fmt(n/scale)+' '+u;
  };
  const format=n=>n==null?'—':key==='direct'?fmt(n)+'%':key==='traffic'?size(n):fmt(n);
  const diff=n=>signed(n,key==='direct'?v=>fmt(v)+' 个百分点':format);
  const rate=n=>signed(n,v=>fmt(v)+'%');
  const title=()=>key==='direct'?basis.selectedOptions[0].text:key==='active'?'每日发送用户':names[key];
  function summary(){
    const slice=rows.slice(left,right+1);
    const values=slice.map(r=>r.value).filter(Number.isFinite);
    const changes=slice.slice(1).filter(r=>r.delta!=null);
    const first=slice[0].value,last=slice.at(-1).value;
    const net=first==null||last==null||slice.length===1?null:last-first;
    const registered=key==='accounts'&&slice.every(r=>r.added!=null);
    const peak=registered?slice.reduce((best,r)=>r.added>best.added?r:best):null;
    const pace=changes.length?changes.filter(r=>r.delta>0).length+' / '+changes.length+' 天':'—';
    const total=openings()?sum(days.slice(left,right+1).map(d=>d.opened)):{};
    const shown=total.directFirst+total.relayFirst,firstTry=basis.value==='first';
    const hits=firstTry?total.first:total.directFirst,den=firstTry?total.start:shown;
    const cells=openings()?[
      [firstTry?'首试直连 / 打开':'直连先出画 / 已出画',den?fmt(hits)+' / '+fmt(den):'—',format(den?100*hits/den:null)],
      ['中转先出画',total.start?fmt(total.relayFirst):'—'],
      ['中转后转直连',total.start?fmt(total.promoted):'—'],
      ['未确认出画',total.start?fmt(Math.max(0,total.start-shown)):'—']
    ]:registered?[
      ['区间新增注册',fmt(slice.reduce((n,r)=>n+r.added,0))+' 人'],
      ['日均新增',fmt(average(slice.map(r=>r.added)),1)+' 人'],
      ['单日新增峰值',fmt(peak.added)+' 人',peak.added?dateLabel(peak.date):''],
      ['有新增的天数',slice.filter(r=>r.added>0).length+' / '+slice.length+' 天']
    ]:[
      ['区间末值',format(last)],['首末变化',diff(net)],['日均值',format(average(values))],['上涨天数 / 可比天数',pace]
    ];
    find('.trend-totals').innerHTML=cells.map(([label,value,when])=>
      '<div><dt>'+label+'</dt><dd>'+value+(when?'<small>'+when+'</small>':'')+'</dd></div>').join('');
    find('.trend-range').textContent=slice[0].date+' 至 '+(fine()?dateLabel(slice.at(-1).date)+' · 北京时间，按时段起点标记':slice.at(-1).date+'  ·  '+slice.length+' 天');
    reset.disabled=left===0&&right===rows.length-1;
    const note=key==='accounts'?(registered?'新增按明确注册日期计，存量优先使用当日快照。':loading?'正在读取新增注册…':'新增数据不可用，当前仅展示账号存量。'):
      key==='active'?'每日发送用户按天去重，期间人数按整个查询区间去重。':
      openings()?(fine()&&!days.some(d=>d.opened.start)?'该日暂无分时上报，历史日数据不拆分。':
        (firstTry?'首次尝试即直连出画的次数 ÷ 全部打开次数。':'首帧走直连的次数 ÷ 已出画次数。')+'仅统计上报的打开，不含切窗与恢复。未确认出画包含取消及仍在连接。'):
      key==='direct'?'当日至少一次直连出画的账号 ÷ 尝试直连的账号，每天去重。':
      key==='traffic'?'按天汇总实时中继和请求转发流量。':'使用每日快照，缺少记录的日期留空。';
    find('.trend-foot span').textContent=note+(mode==='rate'?' 前值为零或缺失时不计算变化率。':mode==='table'?(fine()?'':' 较前日按相邻自然日计算。'):' 拖动底部滑块缩放。');
  }
  function detail(r){
    const list=[[title(),format(r.value)]];
    if(key==='accounts')list.push(['新增注册',fmt(r.added)]);
    if(openings()){
      const t=days[rows.indexOf(r)].opened;
      const count=n=>t.start?fmt(n):'—';
      list.push(['打开',count(t.start)],['首试直连',count(t.first)],['直连先出画',count(t.directFirst)],['中转先出画',count(t.relayFirst)],
        ['转为直连',count(t.promoted)],['超时',count(t.outTimeout)],['取消',count(t.outCancel)],['采集失败',count(t.outCapture)],['解码失败',count(t.outDecode)],['拒绝',count(t.outDenied)],['结果未知',count(t.outUnknown)]);
    }
    list.push([fine()?'较前段':'较前日',diff(r.delta)],[fine()?'变化率':'日变化率',rate(r.rate)]);
    return list;
  }
  function draw(){
    if(!host.isConnected)return;
    const dark=document.documentElement.dataset.theme==='dark',compact=host.clientWidth<610;
    const blue=dark?'#86adff':'#275ee6',mint=dark?'#51c4ae':'#16a38c';
    const muted=dark?'#b5bcc9':'#687184',grid=dark?'#393c43':'#e7ebf1';
    const gradient=(c,a,b)=>new graphic.LinearGradient(0,0,0,1,[{offset:0,color:c+a},{offset:1,color:c+b}]);
    const reg=key==='accounts',rates=mode==='rate',both=reg&&!rates&&rows.some(r=>r.added!=null);
    const selected=rows.slice(left,right+1);
    const noData=!selected.some(r=>r[rates?'rate':'value']!=null || both&&r.added!=null);
    find('[data-view=rate]').textContent=fine()?'变化率':'日变化率';
    find('[data-view=table]').textContent=fine()?'时段明细':'每日明细';
    const main=rates?(fine()?'变化率':'日变化率'):both?'注册总数（左轴）':title();
    find('h2').textContent=title()+'趋势';
    plot.dataset.metric=key;
    plot.setAttribute('aria-label',main+'，可切换到明细查看数据');
    for(const btn of host.querySelectorAll('[data-view]'))btn.setAttribute('aria-pressed',String(btn.dataset.view===mode));
    summary();
    plot.hidden=mode==='table';
    table.hidden=!plot.hidden;
    if(plot.hidden){
      table.innerHTML='<table><thead><tr><th>日期</th>'+detail(rows[0]).map(([name])=>'<th>'+name+'</th>').join('')+'</tr></thead><tbody>'+
        selected.reverse().map(r=>'<tr><td>'+r.date+'</td>'+detail(r).map(([,value])=>'<td>'+value+'</td>').join('')+'</tr>').join('')+'</tbody></table>';
      return;
    }
    chart.resize();
    const line={type:'line',name:main,data:rows.map(r=>r.value),symbol:'circle',symbolSize:7,
      showAllSymbol:true,showSymbol:selected.length<=32||selected.some(r=>r.value==null),
      lineStyle:{width:2.8,color:blue},itemStyle:{color:blue,borderWidth:1.5,borderColor:dark?'#202328':'white'},
      areaStyle:{color:gradient(blue,'38','02')},emphasis:{scale:1.55},z:4};
    const bars={type:'bar',name:rates?main:'新增注册（右轴）',yAxisIndex:both?1:0,barMaxWidth:38,barWidth:'48%',
      data:rows.map(r=>rates?r.rate:r.added),itemStyle:{borderRadius:[4,4,0,0],
        color:p=>p.value<0?'#df795e':gradient(mint,'df','56')},emphasis:{itemStyle:{opacity:.8}}};
    const label=n=>rates?fmt(n)+'%':format(n);
    const axis={type:'value',splitNumber:4,axisLabel:{color:muted,fontSize:11,formatter:label},
      scale:!rates,minInterval:!rates&&key!=='direct'?1:0,splitLine:{lineStyle:{color:grid,type:'dashed'}}};
    if(key==='direct'&&!rates){axis.min=0;axis.max=100;axis.interval=25}
    chart.setOption({
      animationDuration:matchMedia('(prefers-reduced-motion: reduce)').matches?0:320,
      color:[blue,mint],textStyle:{fontFamily:'-apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif'},
      grid:{top:51,right:compact?6:18,left:compact?4:14,bottom:65,containLabel:true},
      legend:{top:2,left:'center',itemGap:20,itemWidth:18,itemHeight:9,textStyle:{color:muted},selectedMode:false,
        data:both?[main,{name:'新增注册（右轴）',itemStyle:{color:mint}}]:[main]},
      graphic:noData?[{type:'text',left:'center',top:'42%',style:{fill:muted,text:'所选日期暂无可用数据',fontSize:14}}]:[],
      tooltip:{trigger:'axis',confine:true,transitionDuration:0,axisPointer:{type:'line',lineStyle:{color:muted,type:'dashed'}},
        backgroundColor:dark?'#292c31':'#fff',borderColor:grid,padding:[12,16],textStyle:{color:dark?'#fff':'#171e2c'},
        formatter:params=>{
          const r=rows[params[0]?.dataIndex];
          if(!r)return '';
          return '<strong>'+r.date+'</strong>'+detail(r).map(([n,v])=>'<div style="display:flex;justify-content:space-between;gap:24px;font-size:13px;margin-top:5px"><span>'+n+'</span><b>'+v+'</b></div>').join('');
        }},
      xAxis:{type:'category',data:rows.map(r=>r.date),axisTick:{show:false},axisLine:{lineStyle:{color:grid}},
        axisLabel:{formatter:dateLabel,color:muted,margin:13,hideOverlap:true,fontSize:11}},
      yAxis:both?[axis,{type:'value',position:'right',min:0,minInterval:1,splitNumber:4,splitLine:{show:false},axisLabel:{color:mint,fontSize:11}}]:[axis],
      series:rates?[bars]:both?[line,bars]:[line],
      dataZoom:[{type:'slider',show:days.length>1,startValue:left,endValue:right,filterMode:'filter',realtime:true,
        left:compact?10:24,right:compact?10:24,bottom:5,height:26,brushSelect:true,
        labelFormatter:(_,date)=>dateLabel(String(date)),borderColor:grid,backgroundColor:dark?'#25272b':'#f7f9fc',
        fillerColor:blue+'19',handleIcon:'path://M3 0H10Q13 0 13 3V23Q13 26 10 26H3Q0 26 0 23V3Q0 0 3 0Z M5 8V18H4V8Z M9 8V18H8V8Z',handleSize:'108%',handleStyle:{color:blue,borderColor:blue},
        moveHandleSize:0,textStyle:{color:muted},dataBackground:{lineStyle:{color:blue},areaStyle:{color:blue,opacity:.12}}}]
    },{notMerge:true});
  }
  chart.on('datazoom',()=>{
    const zoom=chart.getOption().dataZoom[0];
    left=Math.round(zoom.start*(days.length-1)/100);
    right=Math.round(zoom.end*(days.length-1)/100);
    summary();
  });
  function select(metric,resetRange=false){
    const previous=days;
    key=metric;
    days=cache.get(metric)||base;
    tools.hidden=metric!=='direct';
    granularity.parentElement.hidden=basis.value==='account';
    picker.parentElement.hidden=!fine();
    if(openings()){
      if(fine()){
        const day=days.find(d=>d.date===picker.value)||days.at(-1);
        days=openingSlots(day,+granularity.value,sum);
      }
      if(basis.value==='first')days=days.map(d=>({...d,firstAttempt:true}));
    }else if(key==='direct')days=days.map(d=>({...d,opened:null}));
    if(resetRange||days.length!==previous.length||days[0].date!==previous[0].date){
      left=0;right=days.length-1;
    }
    rows=seriesRows(days,key,registrations);
    draw();
  }
  reset.onclick=()=>{left=0;right=days.length-1;draw()};
  host.querySelector('.trend-switch').onclick=e=>{
    if(!e.target.dataset.view)return;
    mode=e.target.dataset.view;
    draw();
  };
  const resize=new ResizeObserver(()=>{if(!plot.hidden)chart.resize()});
  resize.observe(host);
  const theme=new MutationObserver(draw);
  theme.observe(document.documentElement,{attributes:true,attributeFilter:['data-theme']});
  select(key);
  return {select,update(metric,next){
    cache.set(metric,next);
    if(metric==="direct"&&picker.options[0]?.value!==next.at(-1).date)setDates(next);
    showMiniTrends(host,next,Object.keys(names),metric);
    if(key===metric)select(metric);
  },setGrowth(data){
    loading=false;
    registrations=new Map((data||[]).map(d=>[d.Date,d.Registered]));
    if(key==='accounts')select(key);
  },dispose(){resize.disconnect();theme.disconnect();chart.dispose()}};
}

// The gateway converts a day's currency basket as a unit. A null result is a gap.
export function mountSales(host,days){
  const fields={CNYCents:'交易金额',DailyPayers:'付费人数',PaidOrders:'付费订单'};
  let key=host.querySelector('[aria-pressed=true]')?.dataset.sales||'CNYCents';
  host.innerHTML=(
    '<header><h2>付费趋势</h2><div class="trend-switch">'+Object.entries(fields).map(([id,label])=>
      '<button type="button" data-sales="'+id+'">'+label+'</button>').join('')+'</div></header>')+
    '<div class="sales-plot" role="img"></div><small class="sales-note"></small>';
  const plot=host.querySelector('.sales-plot'),chart=init(plot);
  const money=v=>v==null?'—':'¥'+(v/100).toLocaleString('zh-CN',{minimumFractionDigits:2,maximumFractionDigits:2});
  const rates=[...new Set(days.filter(d=>d.RateSource).map(d=>d.RateDate+' '+(d.RateSource==='ECB'?'欧洲央行':d.RateSource)))];
  const missing=days.some(d=>d.CNYCents==null);
  function draw(){
    if(!plot.isConnected)return;
    const dark=document.documentElement.dataset.theme==='dark';
    const color=dark?'#55d4b4':'#07856f',muted=dark?'#b5bcc9':'#687184',grid=dark?'#393c43':'#e7ebf1';
    const currency=key==='CNYCents',format=currency?money:n=>fmt(n);
    const points=days.map(d=>d[key]??null);
    const notes=[];

    if(currency){

        if(!missing)notes.push('期间合计 '+(rates.length?'≈ ':'')+money(points.reduce((a,b)=>a+b,0)));
        if(rates.length)notes.push('外币按 '+rates.join('、')+' 参考汇率估算');
        notes.push('仅计确认实付，未扣平台费及税费');
      if(missing)notes.push('无法折算的日期留空');
    }else notes.push(key==='DailyPayers'?'按日去重，同一账号跨日分别计入':'仅计已确认的实付订单');
    host.querySelector('.sales-note').textContent=notes.join(' · ');
    plot.setAttribute('aria-label','每日'+fields[key]+'趋势');
    host.querySelectorAll('[data-sales]').forEach(b=>b.setAttribute('aria-pressed',String(b.dataset.sales===key)));
    chart.setOption({
      animation:false,grid:{top:14,left:6,right:10,bottom:4,containLabel:true},
      xAxis:{type:'category',data:days.map(d=>d.Date),boundaryGap:days.length===1,axisTick:{show:false},
        axisLine:{lineStyle:{color:grid}},axisLabel:{formatter:dateLabel,color:muted,fontSize:11,hideOverlap:true}},
      yAxis:{type:'value',min:0,minInterval:1,splitNumber:4,axisLabel:{show:true,color:muted,formatter:n=>currency?'¥'+fmt(n/100):fmt(n)},
        splitLine:{lineStyle:{type:'dashed',color:grid}}},
      tooltip:{trigger:'axis',confine:true,renderMode:'richText',transitionDuration:0,formatter:params=>{
        const d=days[params[0]?.dataIndex];
        if(!d)return '';
        return d.Date+'\n'+fields[key]+'  '+format(d[key]);
      }},
      series:[{type:'line',data:points,symbol:'circle',symbolSize:7,showSymbol:days.length<=31||missing,showAllSymbol:true,
        lineStyle:{width:2.5,color},itemStyle:{color},areaStyle:{color:new graphic.LinearGradient(0,0,0,1,[{offset:0,color:color+'42'},{offset:1,color:color+'04'}])}}]
    },{notMerge:true});
  }
  host.querySelectorAll('[data-sales]').forEach(b=>b.onclick=()=>{key=b.dataset.sales;draw()});
  const resize=new ResizeObserver(()=>chart.resize()),theme=new MutationObserver(draw);
  resize.observe(plot);theme.observe(document.documentElement,{attributes:true,attributeFilter:['data-theme']});
  draw();
  return {dispose(){resize.disconnect();theme.disconnect();chart.dispose()}};
}

// Compare the first displayed path per opening. A later promotion never counts twice.
export function mountRouteTrend(plot,sum,volume){
  const chart=init(plot),note=plot.nextElementSibling;
  let days,measure,step;
  function draw(){
    if(!days||!plot.isConnected)return;
    const dark=document.documentElement.dataset.theme==='dark',compact=plot.clientWidth<500;
    const green=dark?'#48c8a6':'#07856f',blue=dark?'#86adff':'#366bd5';
    const muted=dark?'#b5bcc9':'#687184',grid=dark?'#393c43':'#e7ebf1';
    const timeline=step?openingSlots(days[0],step,sum):days;
    const rows=timeline.map(day=>{
      const o=day.opened,n=o.directFirst+o.relayFirst;
      return {date:day.date,direct:o.start?o.directFirst:null,relay:o.start?o.relayFirst:null,rate:n?100*o.directFirst/n:null,
        watch:day.watchDirectUs||day.watchRelayUs?100*(day.watchDirectUs||0)/((day.watchDirectUs||0)+(day.watchRelayUs||0)):null,
        ws:day.ws||0,rpc:day.rpc||0};
    });
    const watch=measure==='watch',usage=measure==='usage',rate=measure==='rate'||watch;
    const label=v=>v==null?'—':usage?volume(Math.round(v)):watch?v.toFixed(2)+'%':rate?fmt(v)+'%':fmt(v)+' 次';
    const series=(key,name,color)=>({
      type:rate?'line':'bar',name,data:rows.map(r=>r[key]),itemStyle:{color,borderRadius:rate?0:[3,3,0,0]},
      barMaxWidth:30,symbol:'circle',symbolSize:6,showAllSymbol:true,lineStyle:{color,width:2.5},areaStyle:rate?{color:color+'16'}:undefined
    });
    const lines=watch?[series('watch','直连时长占比',green)]:usage?[series('ws','视频中转',blue),series('rpc','请求转发',green)]:rate?[series('rate','首屏直连率',green)]:
      [series('direct','首屏走直连',green),series('relay','首屏走中转',blue)];
    const empty=!lines.some(l=>l.data.some(v=>v!=null));
    plot.setAttribute('aria-label',lines.map(s=>s.name).join('与')+'趋势');
    note.textContent=watch?'按设备连续信号估算，间隔超过 16 秒不计。直连时长 ÷（直连时长 + 中转时长）。上线前无数据的日期留空。':usage?'按天统计经服务器转发的流量，直连画面不计入。':
      (step?'按打开时间分组，横轴标记时段起点。':'')+'首屏直连率表示已看到画面的连接中，第一帧通过直连显示的比例。未确认显示包括已取消和仍在连接。';
    chart.setOption({
      animation:false,color:[green,blue],legend:{top:4,selectedMode:false,itemGap:18,itemWidth:12,itemHeight:9,textStyle:{color:muted}},
      grid:{left:4,right:compact?8:18,top:52,bottom:8,containLabel:true},
      graphic:empty?[{type:'text',left:'center',top:'45%',style:{text:step?'这一天暂无分时记录':'所选日期暂无画面记录',fill:muted,fontSize:14}}]:[],
      tooltip:{trigger:'axis',confine:true,renderMode:'richText',formatter:params=>{
        const i=params[0]?.dataIndex;if(!rows[i])return '';
        return [rows[i].date,...lines.map(l=>l.name+'   '+label(l.data[i]))].join('\n');
      }},
      xAxis:{type:'category',data:rows.map(r=>r.date),axisLabel:{formatter:dateLabel,color:muted,hideOverlap:true,fontSize:11},axisTick:{show:false},axisLine:{lineStyle:{color:grid}}},
      yAxis:{type:'value',min:0,minInterval:1,max:rate?100:undefined,interval:rate?25:undefined,splitNumber:4,splitLine:{lineStyle:{type:'dashed',color:grid}},
        axisLabel:{formatter:v=>usage||rate?label(v):fmt(v),color:muted,fontSize:11}},
      series:lines
    },{notMerge:true});
  }
  const resize=new ResizeObserver(()=>chart.resize()),theme=new MutationObserver(draw);
  resize.observe(plot);theme.observe(document.documentElement,{attributes:true,attributeFilter:['data-theme']});
  return {update(data,metric,minutes){days=data;measure=metric;step=minutes;draw()},dispose(){theme.disconnect();resize.disconnect();chart.dispose()}};
}
