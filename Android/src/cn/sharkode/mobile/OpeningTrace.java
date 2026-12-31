package cn.sharkode.mobile;

import android.net.ConnectivityManager;
import android.net.NetworkCapabilities;
import android.os.Build;
import android.os.PowerManager;
import android.os.SystemClock;
import org.json.*;
import java.util.*;
import java.util.concurrent.CompletableFuture;

// One immutable group per user selection. Only report matched MediaCodec
// render callbacks. Decoded JPEGs without a presentation fence stay unknown.
final class OpeningTrace {
    private final long began=SystemClock.elapsedRealtime();
    private final HostClient host;
    private final String device,path;
    private final Main app;
    final ConnectionCard card;
    private final JSONObject group=new JSONObject();
    private final HashSet<String> seen=new HashSet<>();
    private final JSONArray points=new JSONArray();
    private boolean closed,frozen;
    private int tries;
    private long shown=-1,interaction=-1,directStart=Long.MAX_VALUE;
    private final Runnable expire=this::expire;
    private final Runnable checkpoint=this::checkpoint;
    private synchronized void checkpoint(){
        if(!closed&&!frozen)flush();
    }
    OpeningTrace(Main context,HostClient h,int build,String kind,boolean warm){
        card=new ConnectionCard(context,context.target);
        app=context;host=h;device=h.deviceId();
        path="routes/"+device+"/"+UUID.randomUUID()+"/experience";
        String network="other";
        try{
            ConnectivityManager cm=context.getSystemService(ConnectivityManager.class);
            NetworkCapabilities caps=cm.getNetworkCapabilities(cm.getActiveNetwork());
            if(caps!=null)network=caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)?"wifi":
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)?"cell":
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)?"wired":"other";
        }catch(RuntimeException ignored){}
        try{
            group.put("OS","android").put("Build",build).put("Kind",kind).put("Network",network)
                 .put("Host","unknown").put("Desktop",0).put("Warm",warm)
                 .put("Quality",context.getPreferences(0).getString("remoteVideoQuality","auto"));
        }catch(JSONException ignored){}
        mark("start");
        app.main.postDelayed(checkpoint,2000);
        app.main.postDelayed(expire,30000);
    }
    synchronized void observe(JSONObject status){
        if(frozen||closed)return;
        String os=status.optString("hostPlatform");
        try{
            group.put("Host","macos".equals(os)||"windows".equals(os)?os:"unknown")
                 .put("Desktop",Math.max(0,Math.min(99999,status.optInt("desktopBuild"))));
        }catch(JSONException ignored){}
    }
    synchronized void prepared(){
        if(!closed&&tries==1&&!frozen)try{group.put("Warm",true);}catch(JSONException ignored){}
    }
    synchronized void attempt(){
        if(closed||tries>=32)return;
        if(seen.contains("visible"))mark("reconnect");
        tries++;mark("attempt");
    }
    synchronized void mark(String event){mark(event,0);}
    private int reportedGaps;
    synchronized void mark(String event,long age){
        if(closed||age<0||points.length()>=48)return;
        if(event.equals("freeze")){
            if(reportedGaps>=8||points.length()>=44)return;
            reportedGaps++;
        }else if(!event.equals("attempt")&&!seen.add(event))return;
        long ms=Math.max(0,Math.min(120000,SystemClock.elapsedRealtime()-began-age));
        try{points.put(Main.obj("Event",event,"Attempt",tries,"Ms",ms));}catch(JSONException ignored){}
    }
    synchronized void source(boolean direct,long packetAge,long arrival){
        if(closed)return;
        if(direct){
            if(tries==0)attempt();
            mark("packet",packetAge);mark("frame");
            if(directStart==Long.MAX_VALUE)directStart=arrival;
        }else directStart=Long.MAX_VALUE;
    }
    synchronized void mediaFailure(boolean capture,long age){
        if(closed||seen.contains("frame"))return;
        mark("packet",age);
        mark(capture?"captureError":age<0?"noPacket":"frameIncomplete");
    }
    synchronized void interacted(){
        if(!closed&&shown>=0&&interaction<0)interaction=SystemClock.elapsedRealtime();
    }
    private void settleInteraction(long now){
        if(interaction>=0&&now-interaction>500)mark("freeze");
        interaction=-1;
    }
    volatile boolean viaNode;
    synchronized void output(long pts,boolean rendered){
        if(closed)return;
        boolean direct=pts>=directStart;
        if(direct)mark("decode");
        if(!rendered)return;
        long now=SystemClock.elapsedRealtime();
        settleInteraction(now);
        String event=direct?(viaNode?"privateVisible":"visible"):"relayVisible";
        if(seen.contains(event))return;
        mark(event);
        if(shown<0){shown=now;mark("outcome");app.main.removeCallbacks(expire);app.main.postDelayed(expire,30000);}
        flush();
    }
    private synchronized void expire(){
        if(closed)return;
        if(shown<0&&!seen.contains("timeout")){
            mark("timeout");flush();app.main.postDelayed(expire,60000);
        }else{
            if(shown>=0)mark("complete30");
            finish();
        }
    }
    synchronized void finish(){
        if(closed)return;
        settleInteraction(SystemClock.elapsedRealtime());
        app.main.removeCallbacks(expire);
        if(shown<0&&!seen.contains("timeout")&&!seen.contains("denied")&&!seen.contains("decodeError")&&!seen.contains("captureError"))mark("cancel");
        if(shown<0&&seen.contains("frame")&&!seen.contains("decodeError")&&!seen.contains("captureError")&&!seen.contains("denied"))mark("renderUnknown");
        if(shown<0)mark("outcome");
        if(Build.VERSION.SDK_INT>=29)try{
            if(app.getSystemService(PowerManager.class).getCurrentThermalStatus()>=PowerManager.THERMAL_STATUS_SEVERE)mark("thermal");
        }catch(RuntimeException ignored){}
        app.main.removeCallbacks(checkpoint);
        closed=true;flush();
    }
    private void flush(){
        if(points.length()==0)return;
        frozen=true;
        final JSONObject data;
        try{data=new JSONObject(group.toString()).put("Points",new JSONArray(points.toString()));}catch(JSONException ignored){return;}
        CompletableFuture.runAsync(()->{
            if(!device.equals(host.deviceId())||host.voiceToken().isEmpty())return;
            try{host.post(path,data);}catch(Exception ignored){}
        });
    }
}
