package cn.sharkode.mobile;

import android.Manifest;
import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.net.*;
import android.os.PowerManager;
import android.os.Build;
import android.os.IBinder;
import android.widget.*;
import org.json.*;
import java.util.*;
import java.util.concurrent.*;

public final class TaskAlerts extends Service {
    static final String ACTIVE="watch.devices",CHANNEL="task.events",MONITOR="task.monitor";
    private final ExecutorService workers=Executors.newCachedThreadPool();
    private final Set<String> running=new HashSet<>();
    private volatile boolean stopped;

    private final Object retry=new Object();
    private long networkEpoch;
    private PowerManager.WakeLock lease;
    private final ConnectivityManager.NetworkCallback networks=new ConnectivityManager.NetworkCallback(){
        public void onAvailable(Network n){synchronized(retry){networkEpoch++;retry.notifyAll();}}
    };
    public void onCreate(){
        super.onCreate();
        if(!PrivacyEntry.agreed(this))return;
        getSystemService(ConnectivityManager.class).registerDefaultNetworkCallback(networks);
        lease=getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,"Sharkode:TaskWatch");
        lease.setReferenceCounted(false);
    }
    private void updatePower(){
        if(prefs(this).getBoolean("watch.awake",false)){
            if(!lease.isHeld())lease.acquire(60*60*1000L);
        }else if(lease.isHeld())lease.release();
    }
    static SharedPreferences prefs(Context ctx){return ctx.getSharedPreferences("sharkode",0);}
    static synchronized String install(Context ctx){
        SharedPreferences p=prefs(ctx);String value=p.getString("watch.install","");
        if(value.isEmpty()){value=UUID.randomUUID().toString().replace("-","");p.edit().putString("watch.install",value).apply();}
        return value;
    }
    static synchronized void track(Context ctx,String id,boolean enabled){
        SharedPreferences p=prefs(ctx);Set<String> devices=new HashSet<>(p.getStringSet(ACTIVE,Collections.emptySet()));
        if(enabled)devices.add(id);else devices.remove(id);
        SharedPreferences.Editor editor=p.edit().putStringSet(ACTIVE,devices);
        if(!enabled)editor.remove("watch.windows."+id);
        editor.apply();
    }
    private static boolean available(Context ctx){
        return permission(ctx)&&AlertCheck.channelEnabled(ctx);
    }
    static void resume(Main ctx){
        ctx.alertsAvailable=available(ctx);
        if(!ctx.alertsAvailable||prefs(ctx).getStringSet(ACTIVE,Collections.emptySet()).isEmpty()){
            ctx.stopService(new Intent(ctx,TaskAlerts.class));
            return;
        }
        try{ctx.startForegroundService(new Intent(ctx,TaskAlerts.class));}
        catch(IllegalStateException|SecurityException ex){Toast.makeText(ctx,"无法在后台监控任务，请检查后台运行设置",Toast.LENGTH_LONG).show();}
    }
    static boolean permission(Context ctx){
        return (Build.VERSION.SDK_INT<33 || ctx.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)==PackageManager.PERMISSION_GRANTED)
            && ctx.getSystemService(NotificationManager.class).areNotificationsEnabled();
    }
    static boolean watched(Main app){
        return app.alertsAvailable&&prefs(app).getStringSet("watch.windows."+app.host.deviceId(),Collections.emptySet()).contains(app.target);
    }
    static synchronized void setSymbol(Main app,String id,String window,boolean on){
        String key="watch.windows."+id;
        Set<String> windows=new HashSet<>(prefs(app).getStringSet(key,Collections.emptySet()));
        if(on)windows.add(window);else windows.remove(window);
        prefs(app).edit().putStringSet(key,windows).apply();
        if(app.stage!=null)app.stage.glyphs();
    }
    static void configure(Main app){
        if(app.windows.length()==0&&app.paired){
            HostClient current=app.host;String window=app.target;
            app.task(()->current.handle("remote",Main.obj("windows",Main.obj())),r->{
                if(current!=app.host||!window.equals(app.target))return;
                app.windows=r.getJSONArray("windows");showSettings(app);
            });
        }else showSettings(app);
    }
    static String taskHandle(JSONObject w) {
        String handle=w.optString("watchHandle");
        if(handle.matches("[a-f0-9]{32}"))return handle;
        java.util.regex.Matcher m=java.util.regex.Pattern.compile("Sharkode ([a-f0-9]{32})(?![a-f0-9])").matcher(w.optString("title"));
        return m.find()?m.group(1):"";
    }
    private static void showSettings(Main app){
        String task="",source=app.targetName();final String window=app.target;
        for(int i=0;i<app.windows.length();i++){
            JSONObject w=app.windows.optJSONObject(i);
            if(w!=null&&window.equals(w.optString("id"))){task=taskHandle(w);break;}
        }
        if(!task.matches("[a-f0-9]{32}")){app.note("请在窗口列表中选择支持任务提醒的 AI 窗口");return;}
        HostClient host=app.host;String id=host.deviceId();final String handle=task;
        app.task(()->host.post("commerce/status",Main.obj()),policy->{
            if(app.paused||app.host!=host||!window.equals(app.target))return;
            if(ProBenefits.allTasksLocked(policy)){ProBenefits.show(app,policy);return;}
            if(!permission(app)){
                if(Build.VERSION.SDK_INT>=33 && app.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)!=PackageManager.PERMISSION_GRANTED && (!app.getPreferences(0).getBoolean("askedTaskNotifications",false)||app.shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)))
                    app.requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS},11);
                else AlertCheck.show(app);
                return;
            }
            if(!AlertCheck.channelEnabled(app)){AlertCheck.show(app);return;}
            app.task(()->host.post("android/watch/"+id+"/status",Main.obj("install",install(app),"task",handle)),flags->{
                if(app.host!=host||!window.equals(app.target))return;
                StationSheet dialog=new StationSheet(app,"任务提醒");dialog.body.addView(app.text(source,14));LinearLayout form=dialog.group();
                String[] keys=ProBenefits.TASKS,labels={"需要补充信息","等待审批","本轮回复已完成","任务失败"};
                Switch[] switches=new Switch[keys.length];
                for(int i=0;i<keys.length;i++){
                    JSONObject caps=policy.optJSONObject("TaskDaily"),left=policy.optJSONObject("TaskRemaining");
                    int limit=caps==null?-1:caps.optInt(keys[i],-1);
                    String label=labels[i]+(limit<0?"":limit==0?" · Pro 专享":" · 今日剩余 "+(left==null?limit:left.optInt(keys[i],limit))+"/"+limit);
                    switches[i]=dialog.toggle(form,label,limit!=0&&flags.optBoolean(keys[i]));
                    switches[i].setEnabled(limit!=0);
                }
                setSymbol(app,id,window,flags.optBoolean("input")||flags.optBoolean("approval")||flags.optBoolean("completed")||flags.optBoolean("failure"));
                TextView duration=app.text("开启本轮回复完成提醒后，运行状态将在通知栏静默显示（需服务端支持）。保存后提醒有效期为 24 小时。再次保存可续期，全部关闭可取消此窗口的提醒。",14);
                duration.setPadding(app.dp(12),0,app.dp(12),app.dp(12));
                dialog.body.addView(duration);
                dialog.action(dialog.group(),"锁屏提醒检查与测试",0xff1476d9,()->AlertCheck.show(app));
                TextView error=app.text("",14);dialog.body.addView(error);
                dialog.show();dialog.done.setOnClickListener(v->{
                    JSONObject req=new JSONObject();boolean any=false;
                    try{req=Main.obj("install",install(app),"task",handle,"window",window,"source",source);for(int i=0;i<keys.length;i++){boolean on=switches[i].isChecked();req.put(keys[i],on);any|=on;}}catch(JSONException e){return;}
                    final JSONObject payload=req;final boolean enabled=any;v.setEnabled(false);
                    app.network.execute(()->{try{
                        host.post("android/watch/"+id+"/set",payload);
                        app.main.post(()->{
                            if(app.isDestroyed()||app.host!=host)return;
                            setSymbol(app,id,window,enabled);
                            String k="canvas.window."+id+"."+window;
                            if(enabled)prefs(app).edit().putString(k,handle).apply();
                            else prefs(app).edit().remove(k).apply();
                            if(enabled)track(app,id,true);
                            if(!app.paused)resume(app);
                            dialog.dismiss();
                            Toast.makeText(app,enabled?"已保存，提醒有效期为 24 小时":"已关闭此窗口的任务提醒",Toast.LENGTH_SHORT).show();
                        });
                    }catch(Exception ex){app.main.post(()->{if(dialog.isShowing()){v.setEnabled(true);error.setText(ex.getMessage());}});}});
                });
            });
        });
    }

    static void channels(NotificationManager nm){
        nm.createNotificationChannel(new NotificationChannel(MONITOR,"关注中的窗口",NotificationManager.IMPORTANCE_LOW));
        nm.createNotificationChannel(new NotificationChannel(CHANNEL,"AI 任务提醒",NotificationManager.IMPORTANCE_HIGH));
    }
    public IBinder onBind(Intent i){return null;}
    @Override public int onStartCommand(Intent intent,int flags,int startId){
        if(lease==null||!PrivacyEntry.agreed(this)){stopSelf();return START_NOT_STICKY;}
        NotificationManager nm=getSystemService(NotificationManager.class);
        channels(nm);
        startForeground(1,monitor());
        if(!available(this)){stopSelf();return START_NOT_STICKY;}
        for(String device:prefs(this).getStringSet(ACTIVE,Collections.emptySet()))if(running.add(device))workers.execute(()->poll(device));
        if(running.isEmpty()){stopSelf();return START_NOT_STICKY;}updatePower();return START_STICKY;
    }
    static Notification.Builder alert(Context context,String channel,String title,String detail,PendingIntent click){
        int icon=context.getResources().getIdentifier("shark_notification","drawable",context.getPackageName());
        Notification safe=new Notification.Builder(context,channel).setSmallIcon(icon)
            .setContentTitle("Sharkode").setContentText(channel.equals(MONITOR)?"正在关注 AI 任务":"有新的任务提醒，解锁后查看")
            .setVisibility(Notification.VISIBILITY_PUBLIC).setContentIntent(click).build();
        boolean hide=prefs(context).getBoolean("watch.private",false);
        return new Notification.Builder(context,channel).setSmallIcon(icon)
            .setContentTitle(hide?"Sharkode":title)
            .setContentText(hide?(channel.equals(MONITOR)?"正在关注 AI 任务":"有新的任务提醒，轻点查看"):detail)
            .setVisibility(Notification.VISIBILITY_PRIVATE).setPublicVersion(safe).setContentIntent(click);
    }
    private Notification monitor(){
        PendingIntent click=PendingIntent.getActivity(this,0,
            new Intent(this,Main.class).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP|Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE);
        return alert(this,MONITOR,"正在关注 AI 任务",
            "任务需要处理时会提醒你",click)
            .setCategory(Notification.CATEGORY_SERVICE).setOnlyAlertOnce(true).setOngoing(true).build();
    }
    private void poll(String device){
        int backoff=1000;
        TaskProgress progress=null;
        try{
            JSONObject saved=Session.read(this);if(saved==null)return;HostClient host=new HostClient();host.restore(saved);
            String owner=saved.getString("email"),key="watch.seq."+device,installation=install(this);
            progress=new TaskProgress(this,owner,device,installation);
            while(!stopped && available(this) && prefs(this).getStringSet(ACTIVE,Collections.emptySet()).contains(device)){
                long epoch;
                synchronized(retry){epoch=networkEpoch;}
                try{
                    long cursor=prefs(this).getLong(key,0);
                    JSONObject request=Main.obj("install",installation,"after",cursor,"progress",progress.version());
                    String reg=VivoRoute.current(this);
                    if(reg!=null){
                        request.put("vivo",reg);
                        if(!prefs(this).getBoolean("vivo.used",false))prefs(this).edit().putBoolean("vivo.used",true).apply();
                    }
                    JSONObject r=host.post("android/watch/"+device+"/poll",request);
                    if(stopped||!available(this)||!prefs(this).getStringSet(ACTIVE,Collections.emptySet()).contains(device)||!prefs(this).contains("session")||!installation.equals(prefs(this).getString("watch.install","")))break;
                    // The optional snapshot must not block approval or completion alerts.
                    try{progress.update(r);}catch(JSONException|RuntimeException ignored){}
                    JSONArray events=r.getJSONArray("events");List<JSONObject> ordered=new ArrayList<>();for(int i=0;i<events.length();i++)ordered.add(events.getJSONObject(i));
                    ordered.sort(Comparator.comparingLong(e->e.optLong("Seq")));
                    // Coalesce only identical kinds for the same target within a single catch-up batch.
                    Map<List<String>,Long> last=new HashMap<>();
                    for(JSONObject e:ordered)last.put(group(e),e.getLong("Seq"));
                    for(JSONObject e:ordered){
                        long seq=e.getLong("Seq");
                        if(seq<=cursor||seq!=last.get(group(e)))continue;
                        notifyTask(owner,device,e);
                        prefs(this).edit().putLong(key,seq).apply();
                        cursor=seq;
                    }
                    prefs(this).edit().putLong("watch.sync."+device,System.currentTimeMillis()).apply();
                    if(!r.getBoolean("active")){
                        if(reg!=null&&!ordered.isEmpty())try{
                            host.post("android/watch/"+device+"/push-ack",Main.obj("install",installation,"after",cursor));
                        }catch(Exception ignored){}
                        track(this,device,false);break;
                    }
                    backoff=1000;
                }catch(HostClient.AccessDenied denied){
                    // A revoked device cannot recover by polling. Keep subscriptions on login expiry.
                    // Leave saved watches intact so restored access can resume on the next foreground entry.
                    break;
                }catch(Exception ex){if(stopped)break;synchronized(retry){if(epoch==networkEpoch&&!stopped)retry.wait(backoff);}
                    backoff=Math.min(10000,backoff*2);}
            }
        }catch(Exception ignored){}finally{if(progress!=null)progress.clear();new android.os.Handler(getMainLooper()).post(()->{running.remove(device);
            if(running.isEmpty())stopSelf();
        });}
    }
    private static List<String> group(JSONObject event)throws JSONException{
        return Arrays.asList(event.getString("Window"),event.optString("Task"),event.optString("Kind",event.getString("ID")));
    }
    private void notifyTask(String owner,String device,JSONObject e)throws JSONException{
        String event=e.getString("ID"),window=e.getString("Window"),title=e.getString("Title");
        Intent intent=new Intent(this,Main.class).setAction("cn.sharkode.TASK")
            .setFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP|Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra("owner",owner).putExtra("install",install(this)).putExtra("device",device).putExtra("window",window).putExtra("source",e.optString("Source"));
        int id=(device+event).hashCode();
        PendingIntent click=PendingIntent.getActivity(this,id,intent,PendingIntent.FLAG_IMMUTABLE|PendingIntent.FLAG_UPDATE_CURRENT);
        getSystemService(NotificationManager.class).notify("task",id,
            alert(this,CHANNEL,title,"轻点回到对应窗口",click)
                .setCategory(Notification.CATEGORY_EVENT).setAutoCancel(true).build());
    }
    public void onDestroy(){stopped=true;workers.shutdownNow();
        if(lease!=null)getSystemService(ConnectivityManager.class).unregisterNetworkCallback(networks);
        if(lease!=null&&lease.isHeld())lease.release();
        super.onDestroy();}
}
