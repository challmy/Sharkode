package cn.sharkode.mobile;

import android.content.Context;
import android.os.SystemClock;
import org.json.JSONObject;
import java.io.*;
import java.util.UUID;
import peer.Peer;
import peer.AndroidInput;
import static java.nio.charset.StandardCharsets.UTF_8;
import java.util.concurrent.*;

// The video worker owns this link. A failed negotiation leaves cloud preview usable.
final class DirectPreview {
    static final class CaptureFailure extends IOException {
        CaptureFailure(){super("电脑已连接，但无法采集画面。请检查电脑录屏权限或重新选择窗口。");}
    }
    private final StreamMeter meter;
    DirectPreview(StreamMeter meter){this.meter=meter;}
    private peer.Link channel;
    private boolean rpcRegistered;
    private LiveFrames inbox;
    private static final class InputRoute{
        final HostClient host; final AndroidInput input;
        InputRoute(HostClient host,peer.Link channel){this.host=host;input=channel.androidInput();}
    }
    private volatile InputRoute inputRoute;
    private volatile HostClient trickleHost;
    private volatile boolean canHandover;
    boolean canHandover(HostClient host){
        Link link=active;
        return canHandover&&link!=null&&link.host==host&&trickleHost==host&&link.device.equals(host.deviceId());
    }
    void recheckNetwork(HostClient host){
        Link link=active;
        if(link!=null&&link.host==host&&link.device.equals(host.deviceId())&&canHandover(host))link.peer.networkChanged();
    }
    // On the video worker after the network has settled. Leave both media
    // and the ordered input lane on the old peer while a replacement gathers.
    void pathChanged(Main ctx,HostClient host,long changedAt){
        discardStaleStandby(ctx.routeRevision);
        if(!canHandover(host)||negotiating!=null||channel==null)return;
        // The native age is sampled during the JNI call. Taking "now" on
        // return could count time descheduled in JNI as proof of fresh media.
        // Both clocks truncate to milliseconds, so leave a rounding margin.
        long elapsed=SystemClock.elapsedRealtime()-changedAt;
        long age=channel.lastPacketAge();
        if(age>=0&&age+1<elapsed)return;
        negotiate(ctx,host,true,null);
    }
    void observeCapabilities(HostClient host,JSONObject state){
        trickleHost=state.optBoolean("trickleV1")?host:null;
    }
    private static final ExecutorService signalling=Executors.newCachedThreadPool();
    // CompletableFuture.cancel does not wake gomobile. Publish only the
    // pending peer here, never the viewer that is still displaying frames.
    private static final class Pending {
        final CompletableFuture<Void> interruptRelay=new CompletableFuture<>();
        volatile boolean cancelled;
        volatile peer.Link viewer;
        private boolean handedOff;
        private final String scope;
        private final DirectAddressSettings.Target target;
        Pending(Context context,String preference,HostClient host){
            target=host.directTarget;
            scope=target==null?cellularInterface(context,preference):"";
        }
        private CompletableFuture<peer.Link> preparation;
        synchronized void discardPreparation(){
            if(!handedOff)cancel();
        }
        synchronized boolean claim(){
            if(cancelled||handedOff)return false;
            handedOff=true;
            return true;
        }
        void gather(String preference){
            preparation=CompletableFuture.supplyAsync(()->{
                try{
                    peer.Link local=create(preference,false);
                    local.prepareOffer();
                    check();
                    return local;
                }catch(Exception failed){
                    peer.Link local=viewer;
                    if(local!=null)local.close();
                    return null;
                }
            },signalling);
        }
        private peer.Link create(String preference,boolean retry)throws Exception{
            check();
            String stun="stun:gateway.example.invalid:443";
            peer.Link peer=Peer.newViewerLink(stun,scope,preference,retry);
            viewer=peer;
            try{
                check();
                if(target!=null)peer.setDirectTarget(target.address,target.port);
                peer.enableVideoReceiver();
                return peer;
            }catch(Exception failed){peer.close();throw failed;}
        }
        peer.Link configured(HostClient host,String preference,boolean retry,OpeningTrace trace)throws Exception{
            String policy=host.privateRoute;
            if(policy.equals("off")||(!retry&&policy.startsWith("auto")))return takeOrCreate(preference,retry,trace);
            JSONObject ticket;
            try{ticket=host.relayConfig("ticket",new JSONObject());}
            catch(Exception unavailable){
                if(policy.equals("only"))throw unavailable;
                return takeOrCreate(preference,retry,trace);
            }
            if(preparation!=null){
                peer.Link old=preparation.get();
                if(old!=null)old.close();
            }
            check();
            peer.Link fresh=Peer.newPrivateViewerLink("stun:gateway.example.invalid:443","",preference,retry,ticket.toString());
            viewer=fresh;
            try{check();fresh.enableVideoReceiver();return fresh;}
            catch(Exception e){fresh.close();throw e;}
        }
        peer.Link takeOrCreate(String preference,boolean retry,OpeningTrace trace)throws Exception{
            peer.Link local=preparation==null?null:preparation.get();
            check();
            if(local==null)return create(preference,retry);
            if(trace!=null)trace.prepared();
            return local;
        }
        void cancel(){
            cancelled=true;
            peer.Link p=viewer;
            if(p!=null)signalling.execute(p::close);
        }
        void check(){
            if(cancelled)throw new CancellationException();
        }
    }
    private static final class Link {
        final long negotiationStarted=SystemClock.elapsedRealtime();
        final long offerAt;
        final HostClient host;
        final peer.Link peer;
        final String id=UUID.randomUUID().toString();
        final boolean independent,push,switchable,compact,rpc,backgroundHold;
        final String platform;
        boolean mic,systemAudio;
        private CompletableFuture<Void> report;
        private boolean reported;
        private void result(String phase){
            if(reported)return;
            reported=true;
            report.thenRunAsync(()->sendMetric(phase),signalling);
        }
        private String device;
        private String reason="";
        private void sendMetric(String phase){
            if(device.isEmpty()||!device.equals(host.deviceId())||host.voiceToken().isEmpty())return;
            try{host.post("routes/"+device+"/"+id+"/"+phase,"ice".equals(phase)?Main.obj("reason",reason):new JSONObject());}catch(Exception ignored){}
        }
        private volatile boolean checking;
        Link(Context ctx,HostClient host,boolean retry,String preference,boolean trickle,OpeningTrace trace,Pending pending)throws Exception{
            pending.check();
            this.host=host;
            device=host.deviceId();
            report=CompletableFuture.runAsync(()->sendMetric("attempt"),signalling);
            android.net.ConnectivityManager network=ctx.getSystemService(android.net.ConnectivityManager.class);
            compact=network!=null&&network.isActiveNetworkMetered();
            try{peer=pending.configured(host,preference,retry,trace);}
            catch(Exception failed){
                if(!pending.cancelled)result("gather");
                throw failed;
            }
            ConnectionCard card=trace==null?null:trace.card;
            int sampleId=card==null?0:card.begin();
            String phase="gather";
            try{
                pending.check();
                peer.setRouteScope(device+(compact?"/metered":"/local"));
                if(trickle)peer.enableTrickle();
                String offer=peer.offer();
                pending.check();
                if(!device.equals(host.deviceId()))throw new IOException("连接设备已变化");
                phase="signal";
                offerAt=SystemClock.elapsedRealtime();
                JSONObject state=host.handle("remote",Main.obj("peerOffer",Main.obj("_0",id,"_1",offer)));
                pending.check();
                if(trace!=null){trace.observe(state);trace.mark("signal");}
                platform=state.optString("hostPlatform");
                systemAudio=state.optBoolean("systemAudio");
                rpc=state.optBoolean("directRPC");independent=state.optBoolean("independentInput");
                push=state.optBoolean("mediaPush");switchable=state.optBoolean("switchesVideoWindow");backgroundHold=state.optBoolean("backgroundHold");
                peer.accept(state.getString("peerAnswer"));
                phase="ice";
                if(card!=null&&card.active()){
                    checking=true;
                    signalling.execute(()->{
                        try{
                            while(checking&&!pending.cancelled&&card.valid(sampleId)){
                                String sample=peer.connectionProgress();
                                if(checking)card.sample(sampleId,sample,false);
                                Thread.sleep(350);
                            }
                        }catch(InterruptedException interrupted){Thread.currentThread().interrupt();}
                    });
                }
                if(trickle)signalling.execute(()->{
                    // Allow a lost final snapshot to recover without extending viewerReady.
                    long start=SystemClock.elapsedRealtime(),until=start+4800,earliest=start;
                    for(int ms:new int[]{0,80,230,480,850,1250,1700,2250,2900,3550,4200}){
                        long now=SystemClock.elapsedRealtime();
                        if(ms>0&&start+ms<now)continue;
                        try{
                            Thread.sleep(Math.max(0,Math.max(start+ms,earliest)-now));
                            if(pending.cancelled||SystemClock.elapsedRealtime()>=until)return;
                            String sent=peer.candidateBatch();
                            if(pending.cancelled||sent.isEmpty()||!device.equals(host.deviceId()))return;
                            JSONObject reply=host.handle("remote",Main.obj("peerCandidates",Main.obj("_0",id,"_1",sent)));
                            peer.applyBatch(reply.getString("peerUpdates"));
                            if(peer.exchangeDone(sent))return;
                        }catch(InterruptedException e){Thread.currentThread().interrupt();return;}
                        catch(Exception ignored){ }
                        finally{earliest=SystemClock.elapsedRealtime()+80;}
                    }
                });
                if(!peer.viewerReady(6000))throw new IOException("无法建立直连");
                pending.check();
                checking=false;
                if(card!=null&&card.valid(sampleId))card.sample(sampleId,peer.connectionProgress(),false);
                if(trace!=null){trace.mark("pair",peer.firstPairAge());trace.mark("channel");}
                if(("macos".equals(platform)||"windows".equals(platform))&&state.optBoolean("remoteMicrophone")){
                    try{
                        if(state.optBoolean("remotePilot"))peer.openVoiceMic();else peer.openMic();mic=true;
                        signalling.execute(()->{
                            try{
                                for(int i=0;i<50&&!peer.micReady();i++)Thread.sleep(60);
                                if(!peer.micReady()||!device.equals(host.deviceId()))return;
                                byte[] key=SkyWire.packet(SkyWire.IDENTIFY,SkyWire.identity(ctx,device));
                                peer.sendMic(key);Thread.sleep(180);
                                if(peer.micReady())peer.sendMic(key);
                            }catch(Exception ignored){}
                        });
                    }catch(Exception ignored){}
                }
                if(independent)try{peer.openInput();}catch(Exception ignored){}
            }catch(Exception e){
                if(!pending.cancelled){
                    checking=false;
                    if("ice".equals(phase)){
                        reason=peer.failureCategory();
                        if(card!=null&&card.valid(sampleId))card.sample(sampleId,peer.connectionProgress(),true);
                    }
                    result(phase);
                }
                peer.close();
                throw e;
            }
        }
    }
    private CompletableFuture<Link> negotiating;
    private Pending pending;
    private HostClient negotiatingHost;
    private long standbyRevision;
    private boolean standby;
    // Called only on the serial video worker. A completed future can still
    // belong to the previous network while waiting for fetch() to adopt it.
    private void discardStaleStandby(long current){
        if(negotiating!=null&&standby&&standbyRevision!=current)cancelNegotiation();
    }
    private Future<Long> renewal;
    private volatile Link active;
    peer.Link output(HostClient host){
        Link l=active;
        return host!=null&&holdTicket==null&&l!=null&&l.host==host&&l.device.equals(host.deviceId())?l.peer:null;
    }
    boolean supportsOutput(peer.Link p){
        Link l=active;return l!=null&&l.peer==p&&l.systemAudio;
    }
    peer.Link microphone(HostClient host){
        Link l=active;
        return holdTicket==null&&l!=null&&l.host==host&&l.mic&&l.device.equals(host.deviceId())?l.peer:null;
    }
    private volatile String path="正在尝试直连";
    String path(){return path;}
    void refreshDiscovery(){
        // An in-flight attempt can already have a connection or a denial.
        // Wake only the delay between attempts, just like iOS.
        if(channel==null&&negotiating==null)attempts.refreshDiscovery();
    }
    void prepare(Main context,HostClient host){
        discardStaleStandby(context.routeRevision);
        if((active!=null&&active.host!=host)||(negotiating!=null&&negotiatingHost!=host))close();
        if(channel!=null||negotiating!=null||!attempts.due(SystemClock.elapsedRealtime()))return;
        negotiate(context,host,false,null);
    }

    // Window metadata is already authenticated. Carry only transport flags
    // to one selection. Never reuse a frame, authorization or window list.
    static final class Capabilities {
        final HostClient host;
        final String device;
        final long network,started;
        final JSONObject flags=new JSONObject();
        Capabilities(HostClient host,long network,long started,JSONObject state)throws Exception{
            this.host=host;device=host.deviceId();this.network=network;this.started=started;
            for(String key:new String[]{"hostPlatform","desktopBuild","supportsPeer","trickleV1","supportsVideo","displayVideo"})
                if(state.has(key))flags.put(key,state.get(key));
        }
        boolean matches(HostClient current,long path,long now){
            return host==current&&!device.isEmpty()&&device.equals(current.deviceId())&&network==path
                &&now>=started&&now-started<5000&&flags.optBoolean("supportsPeer");
        }
    }

    // Called on the serial video worker. Gather only local candidates while
    // status is in flight. Do not send an offer or start the exchange clock
    // until the paired host has confirmed the transport it can use.
    boolean discover(Main ctx,HostClient host,PreviewRequest preview,OpeningTrace trace,String win,Capabilities hint)throws Exception{
        final long start=SystemClock.elapsedRealtime(),path=ctx.routeRevision;
        final String device=host.deviceId(),preference=ConnectionPreference.selected(ctx).value;
        if(channel==null&&attempts.retry())close();
        if(holdTicket!=null){
            try{
                if(active!=null&&active.host==host&&active.device.equals(device)&&holdPath==path
                        &&start<holdUntil&&inbox!=null){
                    JSONObject lease=Main.obj("peerLease",Main.obj("_0",holdTicket));
                    JSONObject state=host.handle("remote",lease,preview);
                    if(!preview.cancelled()&&ctx.host==host&&ctx.routeRevision==path&&device.equals(host.deviceId())
                            &&SystemClock.elapsedRealtime()<holdUntil&&state.optBoolean("supportsVideo")){
                        leaseAt=start;renewAt=start+5000;
                        preview.hostMode.observe(active.platform,true);
                        if(trace!=null)trace.observe(state);
                        holdTicket=null;
                        return true;
                    }
                }
            }catch(HostClient.AccessDenied|HostClient.UpgradeRequired denied){throw denied;}
            catch(Exception stale){ /* Reconnect with a fresh offer and normal authorization. */ }
            finally{if(holdTicket!=null)close();}
            if(preview.cancelled()||ctx.host!=host||ctx.routeRevision!=path)throw new InterruptedIOException();
        }
        boolean recent=hint!=null&&hint.matches(host,path,start);
        Pending local=null;
        if(!recent&&!device.isEmpty()&&channel==null&&negotiating==null&&!attempts.retry()&&attempts.due(start)){
            local=new Pending(ctx,preference,host);
            preview.onCancel(local::discardPreparation);
            local.gather(preference);
        }
        try{
            JSONObject caps=recent?hint.flags:host.handle("remote",Main.obj("status",Main.obj()),preview);
            if(preview.cancelled()||ctx.host!=host||!device.equals(host.deviceId())||ctx.routeRevision!=path)
                throw new InterruptedIOException("画面请求已变化");
            if(trace!=null)trace.observe(caps);
            observeCapabilities(host,caps);
            preview.hostMode.observe(caps.optString("hostPlatform"),caps.optBoolean("supportsPeer"));
            boolean use=preview.hostMode.canConnect()||(caps.optBoolean("supportsPeer")&&caps.optBoolean("supportsVideo")
                        &&(!Main.isDisplay(win)||caps.optBoolean("displayVideo")));
            if(use&&local!=null&&SystemClock.elapsedRealtime()-start<10000
                    &&preference.equals(ConnectionPreference.selected(ctx).value)
                    &&local.target==host.directTarget&&local.scope.equals(local.target==null?cellularInterface(ctx,preference):"")&&local.claim()){
                negotiate(ctx,host,false,local);
            }
            return use;
        }finally{if(local!=null)local.discardPreparation();}
    }
    // Bind before gathering on every attempt, including prewarm and handover. Never
    // redirect Wi-Fi, VPN or manually selected overlay traffic onto mobile data.
    static String cellularInterface(Context context,String preference){
        if("tailscale".equals(preference))return "";
        try{
            android.net.ConnectivityManager cm=context.getSystemService(android.net.ConnectivityManager.class);
            android.net.Network n=cm.getActiveNetwork();
            if(n==null)return "";
            android.net.NetworkCapabilities c=cm.getNetworkCapabilities(n);
            if(c==null||!c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR)
                ||c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)
                ||c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI)
                ||c.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET))return "";
            android.net.LinkProperties p=cm.getLinkProperties(n);
            String name=p==null?null:p.getInterfaceName();
            if(name!=null&&!name.isEmpty()&&n.equals(cm.getActiveNetwork()))return "="+name;
        }catch(RuntimeException ignored){}
        return "";
    }
    private void negotiate(Main context,HostClient host,boolean replacing,Pending local){
        String preference=ConnectionPreference.selected(context).value;
        Context ctx=context.getApplicationContext();
        negotiatingHost=host;
        standby=replacing;standbyRevision=context.routeRevision;
        if(!replacing&&!attempts.allowRelay())path=!attempts.retry()?"正在尝试直连":"正在重试直连";
        boolean retry=replacing||attempts.retry(), trickle=trickleHost==host;
        OpeningTrace trace=replacing?null:context.opening;
        if(trace!=null)trace.attempt();
        Pending attempt=local!=null?local:new Pending(ctx,preference,host);
        pending=attempt;
        negotiating=CompletableFuture.supplyAsync(()->{
            try{return new Link(ctx,host,retry,preference,trickle,trace,attempt);}catch(Exception e){throw new CompletionException(e);}
        },signalling);
        // Wake a pending fallback read only for a usable connection or a
        // definitive refusal. A failed ICE check must not interrupt relay video.
        negotiating.whenComplete((link,error)->{
            if(error instanceof CompletionException)error=error.getCause();
            if(link!=null||error instanceof HostClient.AccessDenied||error instanceof HostClient.UpgradeRequired)
                attempt.interruptRelay.complete(null);
        });
    }
    private long leaseAt,renewAt,renewDeadline,frameDeadline;
    private boolean push,switchable,inputStarted;
    private int repairsLeft;
    private String window,selection;
    boolean negotiating(){return negotiating!=null;}
    boolean stillPeer(){return channel!=null&&!push;}
    boolean lastRelay(){return "服务器转发".equals(path);}
    boolean lastDirect(){return channel!=null&&(path.startsWith("P2P")||path.equals("私有中转"));}
    long packetAge(){return channel==null?-1:channel.firstPacketAge();}
    boolean meshActive(){
        Link link=active;
        if(link==null)return false;
        try{
            JSONObject mesh=new JSONObject(link.peer.connectionProgress()).optJSONObject("mesh");
            return mesh!=null&&mesh.optInt("phase",0)==4;
        }catch(Exception ignored){return false;}
    }
    boolean streaming(){return push&&window!=null;}
    private volatile boolean adapted;
    private final DirectAttempts attempts=new DirectAttempts();
    private int recoveries;
    private String chosenQuality="auto";
    private JSONObject readFrame(String quality,String target)throws Exception{
        boolean changed=!target.equals(window)||!quality.equals(chosenQuality);
        if(changed){adapted=false;recoveries=0;}
        boolean responsive=quality.equals("responsive");
        boolean automatic=quality.equals("auto");
        boolean windows="windows".equals(active.platform);
        // A metered Mac stream starts compact (1280px) but can still use
        // the 960px priority profile after sustained decoder pressure.
        boolean canReduce=responsive||automatic;
        boolean ease=!changed&&switchable&&canReduce&&!adapted&&meter.overloaded();
        boolean restore=!changed&&!responsive&&adapted&&switchable&&recoveries<2&&meter.recovered();
        if(changed||ease||restore){
            if(ease||restore){
                adapted=ease;
                if(restore)recoveries++;
                meter.reset();
            }
            if(window!=null&&!switchable)throw new IOException("电脑需要重新建立视频连接");
            selection=switchable?UUID.randomUUID().toString():null;
            // Always keep direct capture unpaced. The Windows encoder already
            // understands the 960px profile over ICE; it does not change transport.
            boolean compact=quality.equals("smooth")||adapted||automatic&&active.compact;
            String wireQuality=windows&&adapted&&(responsive||active.compact)?"relay-low":
                    responsive?"smooth":quality;
            JSONObject pick=Main.obj("mediaWindow",target,"localPointer",true,"compactVideo",compact,"quality",wireQuality);
            if(responsive||automatic&&adapted)pick.put("prioritizeFrames",true);
            chosenQuality=quality;
            if(selection!=null)pick.put("selection",selection);
            if(inbox!=null)inbox.select(selection);
            else inbox=new LiveFrames(channel,selection,meter);
            channel.send(pick.toString().getBytes(UTF_8));
            repairsLeft=0;
            window=target;frameDeadline=SystemClock.elapsedRealtime()+5000;
        }
        JSONObject state=inbox.next();
        if(state!=null){
            repairsLeft=2;
            frameDeadline=SystemClock.elapsedRealtime()+4000;
            return state;
        }
        if(channel.captureFailed())throw new CaptureFailure();
        long remaining=frameDeadline-SystemClock.elapsedRealtime();
        if(remaining<=0)throw new IOException("等待视频帧超时");
        // Match iOS. Leave static captures alone for the first 2.3 seconds.
        if(repairsLeft>0&&remaining<=(repairsLeft==2?1700:850)&&channel.requestRefresh())repairsLeft--;
        return Main.obj("unchanged",true,"supportsVideo",true,"displayVideo",true);
    }
    private volatile String holdTicket;
    private long holdUntil,holdPath;
    boolean parked(){return holdTicket!=null;}

    // Owned by the serial video worker. Keep exactly one RTP reader but
    // drop its old selection and stop requesting pictures or renewing access.
    void pause(HostClient host,BackgroundConnection option,long at,long pathRevision){
        if(option.seconds==0||active==null||active.host!=host||!active.backgroundHold||!switchable
                ||!streaming()||inbox==null||negotiating!=null||!lastDirect()||holdTicket!=null
                ||SystemClock.elapsedRealtime()>=at+option.seconds*1000L){close();return;}
        holdTicket=UUID.randomUUID().toString();
        holdUntil=at+option.seconds*1000L;
        holdPath=pathRevision;
        canHandover=false;
        if(renewal!=null){renewal.cancel(true);renewal=null;}
        if(host.rpcLink==channel)host.rpcLink=null;
        inputRoute=null;inputStarted=false;rpcRegistered=false;
        inbox.pause(holdTicket);
        try{
            JSONObject pause=Main.obj("mediaWindow",window,"selection",holdTicket,"holdSeconds",option.seconds);
            channel.send(pause.toString().getBytes(UTF_8));
            window=null;
        }catch(Exception e){close();}
    }
    void close(){attempts.reset();closeTransport();}
    private void cancelNegotiation(){
        if(pending!=null){pending.cancel();pending=null;}
        negotiating=null;negotiatingHost=null;standby=false;
    }
    private void closeTransport(){
        cancelNegotiation();
        retire();
        path="正在尝试直连";
    }
    private void retire(){
        holdTicket=null;
        canHandover=false;
        if(renewal!=null){renewal.cancel(true);renewal=null;}
        if(inbox!=null){inbox.close();inbox=null;}
        window=null;adapted=false;push=false;inputStarted=false;inputRoute=null;
        if(active!=null&&active.host.rpcLink==channel)active.host.rpcLink=null;
        if(channel!=null){channel.close();channel=null;}
        active=null;
    }
    private void fallback(){
        closeTransport();
        attempts.failed(SystemClock.elapsedRealtime());
    }
    // Retry a lease once on a short transport fault only. Access denial,
    // invalid responses and application refusals never enter this branch.
    private static long renew(Link link,long deadline)throws Exception{
        JSONObject lease=Main.obj("peerLease",Main.obj("_0",link.id));
        for(int attempt=0;;attempt++){
            long sent=SystemClock.elapsedRealtime();
            if(sent>=deadline||Thread.currentThread().isInterrupted()||!link.device.equals(link.host.deviceId()))
                throw new InterruptedIOException("直连续期已停止");
            try{link.host.handle("remote",lease);return sent;}
            catch(java.net.SocketTimeoutException|java.net.SocketException|java.net.UnknownHostException|EOFException lost){
                if(attempt!=0)throw lost;
                Thread.sleep(300);
            }
        }
    }
    private void maintain()throws Exception{
        long now=SystemClock.elapsedRealtime();
        if(renewal!=null&&renewal.isDone()){
            try{leaseAt=renewal.get();}
            catch(ExecutionException e){
                if(e.getCause() instanceof HostClient.AccessDenied)throw (HostClient.AccessDenied)e.getCause();
                if(e.getCause() instanceof HostClient.UpgradeRequired)throw (HostClient.UpgradeRequired)e.getCause();
                if(e.getCause() instanceof HostClient.Rejected){close();throw (HostClient.Rejected)e.getCause();}
                throw e;
            }
            renewal=null;renewAt=leaseAt+5000;
        }
        // Use the send time as a conservative bound on the host's grant.
        // Starting an early renewal must not age the current grant by 5s.
        if(now-leaseAt>=15000||renewal!=null&&now>=renewDeadline)
            throw new IOException("直连续期超时");
        if(renewal==null&&now>=renewAt){
            Link link=active;
            long deadline=Math.min(leaseAt+15000,now+8000);
            renewDeadline=deadline;
            renewal=signalling.submit(()->renew(link,deadline));
        }
    }
    boolean control(HostClient host,JSONObject action)throws Exception{
        InputRoute route=inputRoute;
        if(route==null||route.host!=host||action.getJSONObject("gesture").has("type"))return false;
        String result;
        try{result=route.input.submit(action.toString().getBytes(UTF_8));}
        catch(Exception ex){if(inputRoute==route)inputRoute=null;throw new IOException("未收到电脑的操作回执，请查看窗口后再试",ex);}
        if(result.startsWith("rejected:"))throw new IOException(result.substring(9));
        return result.isEmpty();
    }
    static JSONObject snapshot(String target)throws Exception{
        return WindowsPreview.mainDisplay(target)?Main.obj("screen",Main.obj()):Main.obj("window",Main.obj("_0",target));
    }
    private static JSONObject ordinary(JSONObject request,WindowsPreview mode)throws Exception{
        if(!mode.needsSnapshot())return request;
        return snapshot(request.getJSONObject("videoWindow").getString("_0"));
    }
    JSONObject fetch(Main ctx,HostClient host,JSONObject request,PreviewRequest preview)throws Exception{
        WindowsPreview mode=preview.hostMode;
        // A failed receipt poisons this ordered input lane. Start a fresh peer
        // on the video worker, never replay the uncertain gesture.
        if(inputStarted&&inputRoute==null)close();
        Boolean terminal=attempts.finalDenial();
        if(terminal!=null)throw new HostClient.RelayDenied(terminal);
        prepare(ctx,host);
        if(negotiating!=null&&negotiating.isDone()){
            CompletableFuture<Link> done=negotiating;negotiating=null;pending=null;
            try{
                Link next=done.get();
                if(next.host!=host||!next.device.equals(host.deviceId())){
                    next.peer.close();close();throw new IOException("连接设备已变化");
                }
                if(active!=null){
                    retire();
                    if(ctx.opening!=null)ctx.opening.attempt();
                }
                active=next;
                channel=active.peer;rpcRegistered=false;
                mode.observe(active.platform,true);
                push=mode.usePush(active.push);switchable=active.switchable;
                leaseAt=active.offerAt;
                long now=SystemClock.elapsedRealtime();
                renewAt=now-active.negotiationStarted>=3000?now:leaseAt+5000;
            }catch(ExecutionException e){
                if(e.getCause() instanceof HostClient.AccessDenied){close();throw (HostClient.AccessDenied)e.getCause();}
                if(e.getCause() instanceof HostClient.UpgradeRequired){close();throw (HostClient.UpgradeRequired)e.getCause();}
                // Negotiating a standby must never disconnect a healthy stream.
                if(channel==null){
                    if(mode.captureFallback())throw new CaptureFailure();
                    fallback();
                }
            }
        }
        if(channel!=null)try{
            maintain();
            JSONObject state;
            if(push)state=readFrame(ctx.getPreferences(0).getString("remoteVideoQuality","auto"),request.getJSONObject("videoWindow").getString("_0"));
            else{
                channel.send(ordinary(request,mode).toString().getBytes(UTF_8));
                JSONObject reply=new JSONObject(new String(channel.read(3500),UTF_8));
                if(reply.has("rejected"))throw new HostClient.Rejected(reply.getJSONObject("rejected").getString("_0"));
                state=reply.getJSONObject("state").getJSONObject("_0");
            }
            if(state.has("frame")){
                mode.receivedFrame();
                boolean viaNode=channel.usingPrivateRelay();
                if(ctx.opening!=null)ctx.opening.viaNode=viaNode;
                active.result(viaNode?"private":"direct");
                canHandover=push&&switchable&&trickleHost==host;
                if(push&&switchable&&active.rpc&&!rpcRegistered){
                    host.rpcLink=channel;rpcRegistered=true;
                }
                attempts.reset();
                path=viaNode?"私有中转":push?"P2P 直连 · 视频流":"P2P 直连 · 逐帧";
                // Never reuse a channel with an ambiguous or late input acknowledgement.
                if(active.independent&&!inputStarted){
                    inputRoute=new InputRoute(host,channel);inputStarted=true;
                }
            }
            if(state.has("frame")||!push||!lastRelay()||!attempts.allowRelay()||attempts.lastProbe())return state;
            // The data channel can open seconds before a video keyframe.
            // Keep an existing relay usable, without starting a new fallback.
        }catch(HostClient.AccessDenied denied){close();throw denied;}
        catch(HostClient.UpgradeRequired required){close();throw required;}
        catch(HostClient.Rejected denied){
            if(mode.captureFallback()&&!mode.missingTarget(request.getJSONObject("videoWindow").getString("_0"),denied.getMessage()))
                throw new CaptureFailure();
            throw denied;
        }
        catch(Exception e){
            OpeningTrace trace=ctx.opening;
            if(push&&trace!=null&&channel!=null)trace.mediaFailure(channel.captureFailed(),channel.firstPacketAge());
            if(active!=null)active.result("media");
            if(negotiating!=null){
                // A lost old path can fail before the standby becomes ready.
                // Keep the pending negotiation, with no replay of old input.
                retire();
                return Main.obj("unchanged",true,"supportsVideo",true,"displayVideo",true);
            }
            boolean capture=push&&channel!=null&&channel.captureFailed();
            if(mode.retryStill(push,capture)){
                // runMedia takes over the data channel. A fresh link is needed for screen/window.
                closeTransport();prepare(ctx,host);
                return Main.obj("unchanged",true,"supportsVideo",true,"displayVideo",true);
            }
            if(capture||mode.captureFallback())throw new CaptureFailure();
            fallback();
        }
        if(attempts.finalDenial()!=null)throw new HostClient.RelayDenied(attempts.finalDenial());
        // Include the short backoff and the full second negotiation. A
        // completed fallback may keep playing during later background probes.
        if(!attempts.allowRelay()||attempts.lastProbe()){
            path=!attempts.retry()?"正在尝试直连":"正在重试直连";
            return Main.obj("unchanged",true,"supportsVideo",true,"displayVideo",true);
        }
        if(!host.allowOfficial())throw new HostClient.RelayDenied(false);
        path="服务器转发";
        if(ctx.opening!=null)ctx.opening.card.relay(2);
        JSONObject read=ctx.relayIdle.slow(SystemClock.elapsedRealtime())?snapshot(request.getJSONObject("videoWindow").getString("_0")):ordinary(request,mode);
        if(read.has("screen")||read.has("window"))ctx.relayIdle.hint(read);
        try{
            CompletableFuture<Void> wake;
            if(channel!=null&&push&&inbox!=null){
                wake=new CompletableFuture<>();
                inbox.wakeOnPicture(wake);
                // Bound this read so media failure and lease renewal still run.
                new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(()->wake.complete(null),600);
            }else if(pending!=null)wake=pending.interruptRelay;
            else return host.handle("remote",read,preview);
            JSONObject frame=preview.whileConnecting(wake,signalling,
                    scope->host.handle("remote",read,scope));
            if(frame!=null)return frame;
        }catch(HostClient.RelayDenied denied){
            if(!attempts.reserveLastProbe(denied.pro))throw denied;
            path="正在重试直连";
            if(ctx.opening!=null)ctx.opening.card.relay(5);
        }
        // The next poll will consume the completed negotiation. Keep the
        // caller's cursor and do not publish a late relay frame or a blank.
        return Main.obj("unchanged",true,"supportsVideo",true,"displayVideo",true);
    }
}
