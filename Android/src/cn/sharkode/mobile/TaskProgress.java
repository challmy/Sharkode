package cn.sharkode.mobile;

import android.app.*;
import android.content.*;
import android.net.Uri;
import android.os.SystemClock;
import java.util.*;
import org.json.*;

/** One silent card per watched task. Never advance the alert cursor here. */
final class TaskProgress {
    private final Context context;
    private final NotificationManager notifications;
    private final String owner,device,installation;
    private final Map<String,Integer> shown=new HashMap<>();
    private String version="";
    private boolean hidden;
    private long refreshed;

    TaskProgress(Context context,String owner,String device,String installation){
        this.context=context;this.owner=owner;this.device=device;this.installation=installation;
        notifications=context.getSystemService(NotificationManager.class);
    }
    String version(){return version;}

    private String tag(String task){return "progress/"+device+"/"+task;}
    private void retain(Set<String> active){
        for(Iterator<String> it=shown.keySet().iterator();it.hasNext();){
            String task=it.next();
            if(!active.contains(task)){notifications.cancel(tag(task),1);it.remove();}
        }
    }
    void clear(){retain(Collections.emptySet());version="";refreshed=0;}

    void update(JSONObject reply)throws JSONException{
        JSONArray states=reply.optJSONArray("running");
        if(states==null||!reply.optBoolean("active")){clear();return;}
        String next=reply.getString("progress");
        boolean privacy=TaskAlerts.prefs(context).getBoolean("watch.private",false);
        long now=SystemClock.elapsedRealtime();
        if(next.equals(version)&&hidden==privacy&&now-refreshed<30000)return;
        Set<String> current=new HashSet<>();
        for(int i=0;i<states.length();i++){
            JSONObject e=states.getJSONObject(i);
            String task=e.getString("Task"),window=e.getString("Window"),source=e.optString("Source");
            if(!"running".equals(e.optString("Kind"))||task.isEmpty()||window.isEmpty()||!current.add(task))continue;
            Intent route=new Intent(context,Main.class).setAction("cn.sharkode.TASK")
                .setData(new Uri.Builder().scheme("sharkode").authority("progress")
                    .appendPath(installation).appendPath(device).appendPath(task).build())
                .setFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP|Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra("owner",owner).putExtra("install",installation)
                .putExtra("device",device).putExtra("window",window).putExtra("source",source);
            PendingIntent click=PendingIntent.getActivity(context,0,route,
                PendingIntent.FLAG_IMMUTABLE|PendingIntent.FLAG_UPDATE_CURRENT);
            int number=shown.computeIfAbsent(task,key->{
                int slot=1;
                while(shown.containsValue(slot))slot++;
                return slot;
            });
            String title=(source.isEmpty()?"AI":source)+" · 任务 "+number+" 运行中";
            Notification card=TaskAlerts.alert(context,TaskAlerts.MONITOR,title,
                window.startsWith("chat/")?"轻点回到对应对话":"轻点回到对应窗口",click)
                .setCategory(Notification.CATEGORY_PROGRESS).setOnlyAlertOnce(true).setOngoing(true)
                .setWhen(e.getLong("At")*1000L).setTimeoutAfter(60000).build();
            notifications.notify(tag(task),1,card);

        }
        retain(current);
        version=next;hidden=privacy;refreshed=now;
    }
}
