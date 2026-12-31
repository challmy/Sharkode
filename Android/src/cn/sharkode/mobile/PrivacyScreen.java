package cn.sharkode.mobile;

import android.os.SystemClock;
import android.text.SpannableString;
import android.text.Spanned;
import android.text.style.ForegroundColorSpan;
import android.text.style.RelativeSizeSpan;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONObject;

/** Only legacy hosts need periodic renewals. */
final class PrivacyScreen {
    private final Main app;
    private final ExecutorService lane=Executors.newSingleThreadExecutor();
    private String lease;
    private long lastFrame;
    private boolean busy;
    PrivacyScreen(Main app){this.app=app;}
    private HostClient owner;
    private String session;
    private volatile int generation;
    private boolean resumePending;

    void frame(){
        lastFrame=SystemClock.elapsedRealtime();
        if(!resumePending||app.paused)return;
        resumePending=false;
        if(lease!=null)renew(generation,owner,session,lease,0,false);
    }
    void pause(boolean keep){
        generation++;
        busy=false;
        lastFrame=0;
        resumePending=keep&&lease!=null;
        if(!resumePending){lease=null;owner=null;session=null;}
    }
    void stop(){pause(false);}
    void close(){stop();lane.shutdownNow();}

    private static String exitKey(JSONObject state){
        String key=state.optString("privacyExitKey","");
        return key.matches("Shift[+]Esc|Ctrl[+]Shift[+][A-Z]")?key:"Esc";
    }

    void add(StationSheet dialog,android.widget.LinearLayout group,JSONObject snapshot){
        if(!snapshot.has("privacyAllowed"))return;
        boolean enabled=snapshot.optBoolean("privacyActive");
        if(!enabled&&!app.watching())return;
        String instance=snapshot.optString("instance");
        HostClient host=app.host;
        android.widget.TextView row=dialog.action(group,enabled?"关闭隐私屏":"开启隐私屏",0xff181818,()->{
            dialog.dismiss();
            if(busy||host!=app.host)return;
            if(!enabled&&(!instance.equalsIgnoreCase(app.instance)||!live())){
                app.temporaryNote("请先打开电脑画面。");return;
            }
            if(enabled){
                lease=null;
                send(host,instance,UUID.randomUUID().toString(),"off");
                return;
            }
            app.task(()->host.post("commerce/status",Main.obj()),status->{
                if(host!=app.host||busy||!live()||!instance.equalsIgnoreCase(app.instance))return;
                if(ProBenefits.restricted(status,"PrivacyProOnly")){ProBenefits.show(app,status);return;}
                lease=UUID.randomUUID().toString();
                send(host,instance,lease,"on");
            });
        });
        String title=row.getText().toString();
        SpannableString text=new SpannableString(title+"    退出键 "+exitKey(snapshot));
        text.setSpan(new ForegroundColorSpan(0xff64646a),title.length(),text.length(),Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        text.setSpan(new RelativeSizeSpan(0.84f),title.length(),text.length(),Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        row.setText(text);
        app.rowIcon(row,enabled?"eye":"eye_off",0xff181818);
    }
    private boolean live(){
        return !app.paused&&!app.frame.isEmpty()&&SystemClock.elapsedRealtime()-lastFrame<6000;
    }
    private void send(HostClient host,String instance,String key,String mode){
        if("on".equals(mode)){owner=host;session=instance;}
        send(host,instance,key,mode,false);
    }

    private void renew(int epoch,HostClient host,String instance,String key,int waits,boolean retry){
        if(epoch!=generation||!key.equals(lease)||app.paused)return;
        if(app.host!=host||!app.watching()){stop();return;}
        if(!live()&&waits<12){
            app.main.postDelayed(()->renew(epoch,host,instance,key,waits+1,retry),250);
            return;
        }
        if(!live()||!instance.equalsIgnoreCase(app.instance)){
            stop();
            app.temporaryNote("隐私屏已停止续期，请确认电脑屏幕状态。");
            return;
        }
        send(host,instance,key,"renew",retry);
    }

    private void send(HostClient host,String instance,String key,String mode,boolean retry){
        final int epoch=generation;
        boolean off="off".equals(mode);
        busy=!"renew".equals(mode);
        lane.execute(()->{
            if(generation!=epoch)return;
            boolean transientError=false,manual=false;
            String issue=null,shortcut="Esc";
            try{
                JSONObject result=host.handle("remote",Main.obj("privacyScreen",Main.obj("_0",instance,"_1",key,"_2",mode)));
                shortcut=exitKey(result);
                manual=result.optBoolean("privacyManualOff");
                if(!instance.equalsIgnoreCase(result.optString("instance")))issue="电脑共享已变化";
                else if(!off&&!result.optBoolean("privacyActive"))issue="隐私屏已退出。";
            }catch(Exception e){
                transientError=e instanceof java.net.SocketTimeoutException||e instanceof java.net.SocketException;
                issue=e.getMessage()==null?"连接中断":e.getMessage();}
            boolean again=transientError&&!retry&&"renew".equals(mode);
            String error=issue,exit=shortcut;
            boolean persistent=manual;
            app.main.post(()->{
                if(generation!=epoch)return;
                if(!"renew".equals(mode))busy=false;
                if(app.isDestroyed()||host!=app.host||app.paused||(!off&&!key.equals(lease)))return;
                if(again){
                    app.main.postDelayed(()->renew(epoch,host,instance,key,0,true),250);
                    return;
                }
                if(error!=null){lease=null;app.temporaryNote("请检查电脑隐私屏状态 · "+error);return;}
                if(off){app.temporaryNote("隐私屏已关闭");return;}
                if("on".equals(mode))app.temporaryNote("隐私屏已开启，电脑端可按 "+exit+" 退出");
                if(persistent){lease=null;owner=null;session=null;return;}
                app.main.postDelayed(()->renew(epoch,host,instance,key,0,false),3000);
            });
        });
    }
}
