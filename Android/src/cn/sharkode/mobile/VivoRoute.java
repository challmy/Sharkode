package cn.sharkode.mobile;

import android.content.Context;
import android.os.Build;
import android.os.SystemClock;
import com.vivo.push.PushClient;
import com.vivo.push.PushConfig;
import com.vivo.push.listener.IPushQueryActionListener;
import java.util.*;
import org.json.JSONObject;

/** Only initialize after consent, permission and an explicit task subscription. */
final class VivoRoute {
    private static volatile String registration="";
    private static long nextAttempt;
    private static int generation;

    static synchronized String current(Context ctx){
        String brand=(Build.MANUFACTURER+" "+Build.BRAND).toLowerCase(Locale.ROOT);
        if(!(brand.contains("vivo")||brand.contains("iqoo"))||
           !ctx.getPackageName().equals("cn.sharkode.mobile")||
           !PrivacyEntry.agreed(ctx)||!TaskAlerts.permission(ctx))return null;
        long now=SystemClock.elapsedRealtime();
        if(now>=nextAttempt){
            nextAttempt=now+60000;
            int epoch=++generation;
            Context app=ctx.getApplicationContext();
            try{
                PushClient client=PushClient.getInstance(app);
                client.initialize(new PushConfig.Builder().agreePrivacyStatement(true).build());
                if(client.isSupport())client.turnOnPush(code->{
                    if(code!=0)return;
                    try{client.getRegId(new IPushQueryActionListener(){
                        public void onSuccess(String value){
                            synchronized(VivoRoute.class){
                                if(generation==epoch&&value!=null&&!value.isEmpty()){
                                    registration=value;
                                    nextAttempt=SystemClock.elapsedRealtime()+3600000;
                                }
                            }
                        }
                        public void onFail(Integer reason){}
                    });}catch(RuntimeException ignored){}
                });
            }catch(Exception|LinkageError ignored){}
        }
        return registration.isEmpty()?null:registration;
    }

    static synchronized void disconnect(Context ctx){
        if(nextAttempt==0&& !TaskAlerts.prefs(ctx).getBoolean("vivo.used",false))return;
        generation++;registration="";nextAttempt=0;
        try{
            PushClient.getInstance(ctx.getApplicationContext()).turnOffPush(code->{});
            JSONObject saved=Session.read(ctx);
            if(saved==null)return;
            String installation=TaskAlerts.install(ctx);
            Set<String> ids=new HashSet<>(TaskAlerts.prefs(ctx).getStringSet(TaskAlerts.ACTIVE,Collections.emptySet()));
            new Thread(()->{
                for(String id:ids)try{
                    HostClient client=new HostClient();client.restore(saved);
                    client.post("android/watch/"+id+"/push-off",Main.obj("install",installation));
                }catch(Exception ignored){}
            },"vivo-unregister").start();
        }catch(Exception|LinkageError ignored){}
    }
}
