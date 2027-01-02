package cn.sharkode.mobile;

import android.os.SystemClock;
import android.graphics.PointF;
import android.view.*;
import android.widget.*;
import java.io.IOException;
import java.util.concurrent.*;
import static cn.sharkode.mobile.SkyWire.*;

/** The UI owns mode/press lifetimes; a serial worker is the sole mic-channel reader. */
final class SkyTalk {
    private final Main app;
    // Never queue analytics on the signalling or microphone executor.
    private static final Executor usageLane=new ThreadPoolExecutor(0,1,12,TimeUnit.SECONDS,
        new ArrayBlockingQueue<>(32),new ThreadPoolExecutor.DiscardPolicy());
    private String actionID, pendingID;
    private long submittedAt;
    private static void usage(HostClient host,boolean pilot,String stage,String id,long ms){
        if(host==null||id==null)return;
        usageLane.execute(()->{
            try{host.post("voice-usage",Main.obj("mode",pilot?"pilot":"skydive","stage",stage,"id",id,"ms",Math.min(600000L,ms)));}
            catch(Exception ignored){}
        });
    }
    private final ExecutorService worker=Executors.newSingleThreadExecutor();
    private volatile int ticket,released=-1;
    boolean pilot,continuous;
    private int retries;
    private boolean ready,arming;
    String title(){return enabled?(pilot?"退出 Pilot":"退出实时传音"):"语音控制";}
    private peer.Link modeLink;
    private byte[] modeID;
    private View held;
    private SkyPad dock,orb;
    boolean enabled,mac,windows,active;
    String status="";
    float power;
    SkyTalk(Main app){this.app=app;}
    boolean available(){return (mac||windows)&&Main.isDisplay(app.target)&&app.watching();}
    private boolean valid(){return enabled&&available()&&!app.paused&&!app.frame.isEmpty()&&app.inputEnabled;}
    boolean windowsPilot;
    void observe(String platform,boolean mic,boolean support){
        if(!platform.isEmpty())windowsPilot="windows".equals(platform)&&mic&&support;
        boolean win="windows".equals(platform)&&mic;
        if(!platform.isEmpty()&&(mac!="macos".equals(platform)||windows!=win)){
            windows=win;
            mac="macos".equals(platform);
            app.stage.requestLayout();
        }
        if(mac && available() && !app.paused && app.host!=null && probeEpoch!=app.generation){
            primeChoice();
        }
        if(enabled&&!available()){reset();app.dock();}
        else if(continuous&&!valid())pause();
        else if(held!=null&&!valid())stop();
    }
    private int probeEpoch=-1;
    private HostClient probeHost;
    private CompletableFuture<Boolean> probe;
    private long validUntil;
    void primeChoice(){
        if(!enabled && mac && available() && app.host!=null && !app.paused)choice(app.host,app.generation);
    }
    // UI thread owns the hint and shares an outstanding lookup across press and release.
    private CompletableFuture<Boolean> choice(HostClient client,int epoch){
        if(probeHost==client && probeEpoch==epoch && probe!=null &&
            (!probe.isDone() || SystemClock.elapsedRealtime()<validUntil))return probe;
        probeHost=client;probeEpoch=epoch;validUntil=0;
        CompletableFuture<Boolean> next=new CompletableFuture<>();
        probe=next;
        CompletableFuture.runAsync(()->{
            boolean found=false,success=false;
            try{
                org.json.JSONArray list=client.handle("remote",Main.obj("windows",Main.obj())).getJSONArray("windows");
                for(int i=0;i<list.length();i++){
                    org.json.JSONObject item=list.getJSONObject(i);
                    if(!Main.isDisplay(item.optString("id"))&&"ChatGPT".equalsIgnoreCase(item.optString("app").trim())){found=true;break;}
                }
                success=true;
            }catch(Exception ignored){}
            boolean dual=found,ok=success;
            app.main.post(()->{
                if(probe==next && ok)validUntil=SystemClock.elapsedRealtime()+(dual?15000:3000);
                next.complete(dual);
            });
        });
        return next;
    }
    private boolean checking;
    private boolean current(View star,int epoch,HostClient client){
        return epoch==app.generation && client==app.host && star.isShown() && !app.paused && available()
            && !enabled && !app.voiceDock.recording() && !app.stage.editing();
    }
    void toggle(View star){
        if(enabled){
            app.wave.clear();exit();app.dock();app.stage.glyphs();app.fullscreen.updateControls();return;
        }
        int epoch=app.generation;
        HostClient client=app.host;
        if(checking||client==null||!current(star,epoch,client))return;
        checking=true;
        CompletableFuture<org.json.JSONObject> access=new CompletableFuture<>();
        app.network.execute(()->{
            try{access.complete(client.post("commerce/status",Main.obj()));}
            catch(Exception e){access.completeExceptionally(e);}
        });
        CompletableFuture<Boolean> dual=mac?choice(client,epoch):CompletableFuture.completedFuture(windows);
        dual.thenAccept(show->{
            if(!current(star,epoch,client)){checking=false;return;}
            if(show){
                StationSheet.voiceModes(app,star,(pilot,badge)->authorize(star,epoch,client,access,pilot,badge),
                    ()->checking=false);
            }else authorize(star,epoch,client,access,mac,null);
        });
    }
    private void authorize(View star,int epoch,HostClient client,CompletableFuture<org.json.JSONObject> access,
                           boolean pilot,PointF badge){
        access.whenComplete((policy,error)->app.main.post(()->{
            checking=false;
            if(!current(star,epoch,client))return;
            if(error!=null){app.temporaryNote("无法检查语音权限，请稍后重试");return;}
            if(ProBenefits.restricted(policy,"SkydiveProOnly")){ProBenefits.show(app,policy);return;}
            if(pilot && windows && !windowsPilot){app.temporaryNote("电脑未报告 Pilot 支持，请更新 Windows 端并重新连接。");return;}
            consent(star,epoch,pilot,badge);
        }));
    }
    private void consent(View star,int epoch,boolean usePilot,PointF badge){
        if(app.host==null||epoch!=app.generation||app.paused||!available())return;
        String key=app.host.deviceId()+"."+usePilot;
        android.content.SharedPreferences prefs=app.getSharedPreferences("voice-consent-v1",0);
        if(prefs.getBoolean(key,false)){enter(star,epoch,usePilot,badge,badge==null?300:0);return;}
        StationSheet.confirm(app,usePilot?"使用 Sharkode Pilot":"使用 Skydive",
            usePilot?"语音由阿里云听写，指令、窗口信息和获准共享的画面会发给电脑配置的模型。松手后自动操作电脑。":windows?"按住时声音会传入 CABLE Output，其他使用此输入的应用也能听到。请先在 ChatGPT 中开启 Skydive。":"将切换 Mac 音频输入，其他用麦应用也能听到。",
            "同意并继续",false,()->{prefs.edit().putBoolean(key,true).apply();enter(star,epoch,usePilot,badge,300);},null);
    }
    private void enter(View star,int epoch,boolean usePilot,PointF badge,int delay){
        star.postDelayed(()->{
                if(epoch!=app.generation||!star.isShown()||app.paused||!available())return;
                app.wave.star(star,badge,()->{
                    if(epoch!=app.generation||app.paused||!available()||app.voiceDock.recording())return;
                    pilot=usePilot;enabled=true;app.keyboard=false;app.dock();app.stage.glyphs();app.fullscreen.updateControls();prepare();
                });
            },delay);
    }
    void mount(LinearLayout parent){
        dock=new SkyPad(app,this,false);
        boolean compact=app.getResources().getConfiguration().orientation==2;
        LinearLayout.LayoutParams lp=new LinearLayout.LayoutParams(Math.min(app.dp(compact?202:250),Math.max(app.dp(140),app.getResources().getDisplayMetrics().widthPixels-app.dp(40))),app.dp(compact?50:64));
        lp.gravity=android.view.Gravity.CENTER_HORIZONTAL;
        lp.setMargins(app.dp(20),app.dp(7),app.dp(20),app.dp(8));parent.addView(dock,lp);
    }
    View floating(){orb=new SkyPad(app,this,true);return orb;}
    private void update(String text,boolean live,float level){
        status=text;power=level;
        if(active!=live){active=live;app.stage.recording(live);}
        if(dock!=null)dock.refresh();
        if(orb!=null){
            boolean changed=!text.equals(orb.getContentDescription());
            orb.refresh();
            if(changed&&orb.isShown()&&!live&&!text.isEmpty())app.temporaryNote(text);
        }
    }
    void pause(){
        if(!pilot){stop();return;}
        exit();app.dock();app.stage.glyphs();app.fullscreen.updateControls();
    }
    void stop(){
        if(continuous){pause();return;}
        if(!enabled||pilot&&held==null)return;
        finish(false);
    }
    private void finish(boolean submit){
        if(submit&&active)released=ticket;
        if(submit&&active&&pilot){
            pendingID=actionID;submittedAt=SystemClock.elapsedRealtime();
            usage(app.host,true,"submit",pendingID,0);
        }
        int t=++ticket;
        held=null;
        update(submit&&active&&pilot?"Pilot 正在处理":"",false,0);
        if(pilot&&ready)watch(t,modeLink,modeID,app.host);
    }
    void release(View pad,boolean up){if(held==pad)finish(up);}
    void reset(){
        probe=null;probeHost=null;probeEpoch=-1;
        if(pilot)sendExit(CLOSE);
        ++ticket;retries=0;
        pendingID=null;continuous=arming=ready=pilot=enabled=mac=windows=false;held=null;
        update("",false,0);
        dock=orb=null;modeID=null;modeLink=null;
    }
    void close(){reset();worker.shutdown();}
    private void exit(){
        if(!pilot)sendExit(EXIT);
        boolean win=windows;reset();mac=!win;windows=win;
    }
    private void sendExit(int code){
        byte[] id=modeID;peer.Link link=modeLink;
        if(link!=null&&id!=null)worker.execute(()->{
            for(int n=0;n<3&&link.micReady();n++){
                try{link.sendMic(packet(code,id));}catch(Exception ignored){}
                SystemClock.sleep(80);
            }
        });
    }
    private void watch(int t,peer.Link link,byte[] id,HostClient host){
        worker.execute(()->{
            long next=0,last=SystemClock.elapsedRealtime();
            try{
                while(t==ticket&&link==app.direct.microphone(host)&&link.micReady()){
                    long now=SystemClock.elapsedRealtime();
                    if(now-last>5000)break;
                    if(now>=next){link.sendMic(packet(PING,id));next=now+650;}
                    byte[] data=link.readMic(80);
                    if(data==null||data.length<17)continue;
                    int code=reply(java.util.Arrays.copyOf(data,17),id);
                    if(code==0)continue;
                    last=now;
                    if(code==ENDED||code==4)break;
                    if(code>=34&&code<=36)app.main.post(()->{
                        if(ticket!=t||pendingID==null)return;
                        usage(host,true,code==34?"done":code==35?"failed":"input",pendingID,SystemClock.elapsedRealtime()-submittedAt);
                        pendingID=null;
                    });
                    String msg;
                    switch(code){
                        case 32:msg="按住 · Pilot";break;
                        case 33:msg="Pilot 正在处理";break;
                        case 34:msg=data.length==17?"已完成 · 按住继续":new String(data,17,data.length-17,java.nio.charset.StandardCharsets.UTF_8);break;
                        case 35:case 36:msg=new String(data,17,data.length-17,java.nio.charset.StandardCharsets.UTF_8);break;
                        default:continue;
                    }
                    post(t,msg,false,0);
                }
            }catch(Exception ignored){}
            app.main.post(()->{if(ticket==t){pause();app.temporaryNote("Pilot 已退出");}});
        });
    }
    private void skyAudioIssue(int t,int code){
        app.main.post(()->{
            if(ticket!=t||pilot)return;
            pause();
            String[] why={"电脑无法启动麦克风保护，请检查是否被系统拦截。","请在 Windows 声音设置中启用 CABLE Output。","请取消 CABLE Output 静音并调高录音音量。","无法隔离麦克风，请关闭占用录音设备的程序后重试。","请将 Windows 默认输入和默认通信输入设为 CABLE Output。","启动麦克风保护超时，请稍后重试。"};
            app.temporaryNote(code==7?"请检查 Windows 上的 VB-CABLE 和 SkyDive 麦克风状态。":why[code-50]);
        });
    }
    private void guide(int t,int code,String label){
        if(!pilot&&(code>=50&&code<=55||windows&&code==7)){skyAudioIssue(t,code);return;}
        app.main.post(()->{
            if(t!=ticket||app.paused||app.isDestroyed())return;
            boolean usePilot=pilot;
            arming=false;stop();
            if(!enabled||pilot!=usePilot)return;
            update("请检查电脑配置",false,0);
            int stamp=ticket;
            if(usePilot){
                String reason=code==4?"请允许这台手机向 Pilot 发送语音指令。":
                    code>=25&&code<=27?SkyWire.guide(code):"Pilot 语音通道未就绪，请检查电脑版本和直连。";
                String path=windows?"设置 → 语音控制 → Sharkode Pilot":"设置 → 连接与隐私 → Sharkode Pilot";
                StationSheet.confirm(app,"配置 Pilot",reason+"\n\n在电脑打开「"+path+"」，确认模型和手机操作权限。",
                    "重新检测",false,()->{if(stamp==ticket&&enabled&&pilot)prepare();},null);
                return;
            }
            StationSheet.confirm(app,"配置 SkyDive","首次使用需要在电脑上准备语音环境。完成后保持本页打开即可继续。"+(windows?"":"\n手机识别码 · "+label),
                "在电脑上开始配置",false,()->{if(stamp==ticket&&valid()&&!pilot)requestSetup();},null);
        });
    }
    private void requestSetup(){
        int t=++ticket;
        HostClient host=app.host;
        update("正在打开电脑配置…",false,0);
        worker.execute(()->{
            try{
                peer.Link link=app.direct.microphone(host);
                byte[] id=random(16);
                boolean received=false;
                for(int i=0;i<120&&ticket==t&&link!=null&&link==app.direct.microphone(host);i++){
                    if(!received&&i>=4)break;
                    link.sendMic(packet(received?15:14,id));
                    long until=SystemClock.elapsedRealtime()+1000;
                    while(ticket==t&&SystemClock.elapsedRealtime()<until){
                        int code=reply(link.readMic(100),id);
                        if(code>=50&&code<=55){skyAudioIssue(t,code);return;}
                        if(code==16){
                            app.main.post(()->{if(ticket==t&&valid()&&!pilot&&host==app.host&&link==app.direct.microphone(host))prepare();});
                            return;
                        }
                        if(code==17&&!received){received=true;post(t,"请在电脑完成配置",false,0);}
                    }
                }
            }catch(Exception ignored){}
            app.main.post(()->{
                if(t!=ticket||!valid()||pilot)return;
                StationSheet.confirm(app,"配置 SkyDive","未确认配置完成。请在电脑的 Sharkode 设置中打开 SkyDive，配置后重新检测。",
                    "重新检测",false,()->{if(t==ticket&&valid()&&!pilot)prepare();},null);
            });
        });
    }
    private void post(int t,String message,boolean live,float level){
        app.main.post(()->{if(ticket==t)update(message,live,level);});
    }
    private void prepare(){
        if(pilot&&modeID!=null){sendExit(CLOSE);modeID=null;modeLink=null;}
        arming=pilot;ready=false;stop();update(pilot?"正在唤醒 Pilot":"正在检查 Skydive",false,0);
        start(false);
    }
    private void liveConsent(int t,peer.Link link,byte[] id,HostClient host){
        if(ticket!=t||!valid()){if(ticket==t)pause();return;}
        arming=false;ready=true;update("等待确认",false,0);
        watch(t,link,id,host);
        StationSheet.confirm(app,"开启 Pilot 实时交互？","将持续把麦克风声音传到电脑，电脑会把语音和授权的画面（可包含整块主屏幕、其他应用和通知）发送给电脑上配置的模型，可能产生费用。短暂断线恢复后自动继续，点按语音球或切到后台退出。","同意并开始",false,()->{
            if(ticket!=t||!valid()||!app.microphone()){if(ticket==t)pause();return;}
            app.speaker.stop();continuous=true;update("连接模型中…",false,0);start(true);
        },()->{if(ticket==t)pause();});
    }
    void press(View pad){
        if(continuous){pause();return;}
        if(held!=null||!valid()){if(enabled&&!valid())app.temporaryNote("请先连接电脑并允许控制输入");return;}
        if(pilot&&!ready){if(!arming)prepare();return;}
        if(!app.microphone()){update("允许麦克风后请重新按住",false,0);return;}
        app.speaker.stop();stop();held=pad;app.haptic(pad,HapticFeedbackConstants.VIRTUAL_KEY);
        update("正在连接麦克风",false,0);
        start(true);
    }
    private void recover(int t,HostClient host,long started){
        if(ticket!=t||!continuous)return;
        if(!valid()||app.host!=host){pause();return;}
        if(SystemClock.elapsedRealtime()-started>=15000)retries=0;
        int delay=Math.min(3200,350<<Math.min(retries++,4));
        update("正在恢复传音",false,0);
        app.main.postDelayed(()->{
            if(ticket!=t||!continuous)return;
            if(!valid()||app.host!=host){pause();return;}
            start(true);
        },delay);
    }
    private void start(boolean talk){
        int t=++ticket;
        boolean usePilot=pilot,liveMode=continuous,reconnecting=liveMode&&retries>0;
        byte[] mode=modeID;
        peer.Link original=modeLink;
        HostClient host=app.host;
        String device=host.deviceId();
        String eventID=java.util.UUID.randomUUID().toString().replace("-","");
        long started=SystemClock.elapsedRealtime();
        pendingID=null;
        if(talk)actionID=eventID;
        usage(host,usePilot,talk?"press":"open",eventID,0);
        worker.execute(()->{
            try{
                peer.Link found=null;
                for(int n=0;n<30&&ticket==t;n++){
                    found=app.direct.microphone(host);
                    if(found!=null&&found.micReady())break;
                    SystemClock.sleep(60);
                }
                if(ticket!=t)return;
                if(found==null||!found.micReady())throw new IOException("请确认已直连并更新电脑端");
                peer.Link link=found;
                byte[] key=identity(app,device),id=random(16);
                String label=label(key);
                if(t!=ticket)return;
                if(link!=app.direct.microphone(host))throw new IOException("传音直连已切换，请重试");
                link.sendMic(packet(IDENTIFY,key));
                if(!talk||!usePilot)app.main.post(()->{if(t==ticket){modeLink=link;modeID=id;}});
                if(reconnecting&&link!=original){
                    link.sendMic(packet(ARM,mode));
                    long until=SystemClock.elapsedRealtime()+2000;
                    while(ticket==t&&SystemClock.elapsedRealtime()<until){
                        int code=reply(link.readMic(60),mode);
                        if(code==LIVE_READY){
                            app.main.post(()->{
                                if(ticket!=t)return;
                                if(!valid()||app.host!=host){pause();return;}
                                modeID=mode;modeLink=link;start(true);
                            });
                            return;
                        }
                        if(code==ARMED||code==4||code==25||code==26||code==ENDED){
                            app.main.post(()->{if(ticket==t)pause();});return;
                        }
                    }
                    throw new IOException("等待实时语音连接");
                }
                if(talk&&usePilot&&(mode==null||link!=original))throw new IOException("直连已切换，请重新开启 Pilot");
                if(!talk){
                    link.sendMic(packet(usePilot?ARM:PREPARE,id));
                    long until=SystemClock.elapsedRealtime()+4000,repeatAt=SystemClock.elapsedRealtime()+900;
                    while(t==ticket&&link==app.direct.microphone(host)&&SystemClock.elapsedRealtime()<until){
                        if(usePilot&&SystemClock.elapsedRealtime()>=repeatAt){
                            link.sendMic(packet(ARM,id));repeatAt=SystemClock.elapsedRealtime()+900;
                        }
                        int code=reply(link.readMic(45),id);
                        if(usePilot&&code==LIVE_READY){
                            app.main.post(()->liveConsent(t,link,id,host));return;
                        }
                        if(usePilot&&code==ARMED){
                            app.main.post(()->{
                                if(ticket!=t)return;
                                usage(host,true,"ready",eventID,0);arming=false;ready=true;update("按住 · Pilot",false,0);
                                watch(t,link,id,host);
                            });
                            return;
                        }
                        if(usePilot&&code>=25&&code<=27){guide(t,code,label);return;}
                        if(!usePilot&&code==READY){usage(host,false,"ready",eventID,0);post(t,"按住 · Skydive",false,0);return;}
                        if(code>=4&&code<=7||!usePilot&&code>=50&&code<=55){guide(t,code,label);return;}
                    }
                    if(usePilot){guide(t,0,label);return;}
                    post(t,"未确认 Skydive 状态，按住再试",false,0);
                    return;
                }
                try(Source mic=new Microphone()){
                    stream(link,id,new Listener(){
                        public boolean continuous(){return liveMode;}
                        public void message(int code,String text){
                            if(code==LIVE_REPLY||code==LIVE_FAILURE)app.main.post(()->{if(ticket==t)app.temporaryNote(text);});
                        }
                        public boolean commit(){return released==t&&ticket==t+1&&link==app.direct.microphone(host);}
                        public boolean current(){return ticket==t&&link==app.direct.microphone(host);}
                        boolean reported;
                        public void status(String text,boolean live,float level){
                            if(live&&!reported){reported=true;usage(host,usePilot,"heard",eventID,SystemClock.elapsedRealtime()-started);}
                            post(t,text,live,level);
                        }
                        public void denied(int code){
                            if(code==ENDED){app.main.post(()->{if(ticket==t)pause();});return;}
                            guide(t,code,label);
                        }
                    },mic,usePilot?mode:null);
                }
                if(liveMode)app.main.post(()->recover(t,host,started));
                else if(usePilot)app.main.post(()->{if(ticket==t)pause();});
                else post(t,"传音已停止",false,0);
            }catch(Exception e){
                String text=e instanceof IOException?e.getMessage():"无法连接传音，请检查麦克风权限与电脑配置";
                app.main.post(()->{if(ticket==t){if(liveMode&&e instanceof IOException){recover(t,host,started);}else if(liveMode){pause();app.temporaryNote(text);}else{arming=false;stop();update(text,false,0);}}});
            }
        });
    }
}
