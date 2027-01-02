package cn.sharkode.mobile;

import android.app.AlertDialog;
import android.content.Intent;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.widget.Toast;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.ProgressBar;
import org.json.JSONObject;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

final class ReleaseReminder {
    private final Main owner;
    private final Handler ui=new Handler(Looper.getMainLooper());
    private final ExecutorService worker=Executors.newSingleThreadExecutor();
    private final Runnable poll=this::check;
    private AlertDialog dialog;
    private int generation,local;
    private String displayed="";
    boolean required;
    private boolean foreground,manual,blockedCall;
    private int pendingInstall;
    private JSONObject manualOffer;
    private boolean official(){return "cn.sharkode.mobile".equals(owner.getPackageName());}
    private void message(String text){Toast.makeText(owner,text,Toast.LENGTH_LONG).show();}
    void checkGate(){blockedCall=true;check();}
    void manualCheck(){manual=true;check();}

    ReleaseReminder(Main owner){this.owner=owner;}

    void resume(int build){
        foreground=true;
        local=build;
        if(!required&&local>0){
            try{
                JSONObject saved=new JSONObject(owner.getPreferences(0).getString("requiredUpdate","{}"));
                if(local<saved.optInt("minimumBuild"))apply(saved);
            }catch(Exception ignored){}
        }
        if(local>0)check();
    }
    void pause(){foreground=false;generation++;ui.removeCallbacks(poll);}
    void close(){
        pause();
        worker.shutdownNow();
        if(dialog!=null)dialog.dismiss();
    }
    private void check(){
        ui.removeCallbacks(poll);
        int id=++generation;
        boolean requested=manual&&!blockedCall;
        worker.execute(()->{
            JSONObject policy=fetch();
            JSONObject catalog=requested?published():null;
            ui.post(()->{
                if(id!=generation||owner.isFinishing()||owner.isDestroyed())return;
                JSONObject notice=policy;
                boolean gated=policy==null?required:local<policy.optInt("minimumBuild");
                if(gated||dialog==null||!dialog.isShowing())manualOffer=null;
                if(!gated&&catalog!=null&&(policy==null||catalog.optInt("build")>policy.optInt("build"))){
                    manualOffer=catalog;
                }
                // Keep the chosen package across polling and the install permission screen.
                if(manualOffer!=null&&(policy==null||manualOffer.optInt("build")>=policy.optInt("build")))notice=manualOffer;
                if(notice!=null){
                    if(requested&&notice.optInt("build")<=local)message(catalog==null?"无法检查官网版本，请稍后重试":"当前已是最新版本");
                    boolean restart=blockedCall&&!required;
                    blockedCall=false;
                    apply(notice);
                    if(restart&&!required&&!owner.paused&&owner.paired&&owner.frame.isEmpty()){
                        // A requirement can be withdrawn between the denied call and this check.
                        ui.postDelayed(()->{
                            if(id==generation&&foreground&&!required&&owner.paired&&owner.frame.isEmpty())owner.start();
                        },5000);
                    }
                    if(pendingInstall!=0&&pendingInstall==notice.optInt("build")&&dialog!=null&&dialog.isShowing()){
                        int target=pendingInstall;pendingInstall=0;
                        if(owner.getPackageManager().canRequestPackageInstalls())install(target);
                        else message("允许安装后，点更新按钮即可继续");
                    }else pendingInstall=0;
                }else if(manual)message("检查更新失败，请检查网络后重试");
                manual=false;
                ui.postDelayed(poll,90000);
            });
        });
    }
    private JSONObject published(){
        HttpURLConnection c=null;
        try{
            c=(HttpURLConnection)new URL("https://gateway.example.invalid/release.js").openConnection();
            c.setUseCaches(false);c.setInstanceFollowRedirects(false);
            c.setConnectTimeout(5000);c.setReadTimeout(5000);
            if(c.getResponseCode()!=200)return null;
            try(InputStream in=c.getInputStream()){
                ByteArrayOutputStream out=new ByteArrayOutputStream();
                byte[] buf=new byte[2048];
                for(int n;(n=in.read(buf))!=-1;){
                    if(out.size()+n>65536)return null;
                    out.write(buf,0,n);
                }
                PublishedApk apk=PublishedApk.parse(out.toString("UTF-8"));
                if(apk==null)return null;
                return new JSONObject().put("build",apk.build).put("version",apk.version)
                    .put("downloadURL",apk.url).put("notes","官网已提供新版本。");
            }
        }catch(Exception ignored){return null;}
        finally{if(c!=null)c.disconnect();}
    }
    // Only a successful response can lift an existing requirement.
    private JSONObject fetch(){
        HttpURLConnection c=null;
        try{
            c=(HttpURLConnection)new URL("https://gateway.example.invalid/v1/updates/android").openConnection();
            c.setUseCaches(false);c.setInstanceFollowRedirects(false);
            c.setConnectTimeout(5000);c.setReadTimeout(5000);
            int status=c.getResponseCode();
            if(status==204)return new JSONObject();
            if(status!=200)return null;
            try(InputStream in=c.getInputStream()){
                ByteArrayOutputStream out=new ByteArrayOutputStream();
                byte[] buf=new byte[2048];
                for(int n;(n=in.read(buf))!=-1;){
                    if(out.size()+n>32768)return null;
                    out.write(buf,0,n);
                }
                JSONObject msg=new JSONObject(out.toString("UTF-8"));
                if(msg.getInt("build")<1||msg.getInt("build")>99999999||msg.optInt("minimumBuild")>msg.getInt("build")||!msg.getString("downloadURL").matches("https://(download\\.)?sharkode\\.cn/downloads/([a-zA-Z0-9_-]+/)*[a-zA-Z0-9_-][a-zA-Z0-9._-]*\\.apk"))return null;
                return msg;
            }
        }catch(Exception ignored){return null;}
        finally{if(c!=null)c.disconnect();}
    }
    private void apply(JSONObject n){
        int target=n.optInt("build");
        boolean force=local<n.optInt("minimumBuild");
        String key=target+"/"+n.optLong("revision");
        if(dialog!=null&&dialog.isShowing()&&displayed.equals(key)&&required==force)return;
        if(force)owner.getPreferences(0).edit().putString("requiredUpdate",n.toString()).apply();
        else owner.getPreferences(0).edit().remove("requiredUpdate").apply();
        if(dialog!=null)dialog.dismiss();
        if(required!=force){
            required=force;
            if(force){
                owner.pauseRemote();
                owner.stopService(new Intent(owner,TaskAlerts.class));
            }else owner.resumeRemote();
        }
        if(target<=local||(!force&&!manual&&owner.getPreferences(0).getInt("seenRelease",0)==target))return;
        displayed=key;
        AlertDialog.Builder b=new AlertDialog.Builder(owner)
            .setTitle(force?"请更新 Sharkode 后继续使用":"发现新版本")
            .setMessage("Sharkode "+n.optString("version")+"\n"+n.optString("notes"))
            .setCancelable(!force).setPositiveButton(official()?"立即更新":"前往官网",null);
        b.setNeutralButton(force?"重新检查":"官网下载",null);
        b.setNegativeButton(force?"官网下载":"稍后",null);
        ProgressBar bar=new ProgressBar(owner,null,android.R.attr.progressBarStyleHorizontal);
        bar.setMax(100);
        bar.setVisibility(View.GONE);
        FrameLayout panel=new FrameLayout(owner);
        int inset=Math.round(24*owner.getResources().getDisplayMetrics().density);
        panel.setPadding(inset,0,inset,0);
        panel.addView(bar,new FrameLayout.LayoutParams(-1,-2));
        b.setView(panel);
        dialog=b.show();
        if(!force&&n!=manualOffer)owner.getPreferences(0).edit().putInt("seenRelease",target).apply();
        AlertDialog shown=dialog;
        Runnable waiting=()->{
            if(shown==dialog&&shown.isShowing()&&bar.getVisibility()==View.VISIBLE)
                shown.getButton(-1).setText("等待网络…");
        };
        shown.setOnDismissListener(d->ui.removeCallbacks(waiting));
        String url=n.optString("downloadURL");
        shown.getButton(-3).setOnClickListener(v->{if(force)manualCheck();else browser(url);});
        if(force){
            shown.getButton(-2).setOnClickListener(v->browser(url));
        }
        shown.getButton(-1).setOnClickListener(v->{
            if(!official()){browser(url);return;}
            v.setEnabled(false);
            shown.getButton(-1).setText("更新中…");
            shown.setMessage("正在准备更新…");
            bar.setIndeterminate(true);
            bar.setVisibility(View.VISIBLE);
            worker.execute(()->{
                try{
                    ApkUpdate.prepare(owner,url,local,target,(label,percent)->ui.post(()->{
                        if(!shown.isShowing()||shown!=dialog)return;
                        ui.removeCallbacks(waiting);
                        shown.getButton(-1).setText("更新中…");
                        if(percent!=100&&label.startsWith("正在下载"))ui.postDelayed(waiting,4000);
                        bar.setIndeterminate(percent<0);
                        if(percent>=0)bar.setProgress(percent);
                        shown.setMessage(label);
                    }));
                    ui.post(()->{
                        if(!shown.isShowing()||shown!=dialog)return;
                        ui.removeCallbacks(waiting);
                        bar.setVisibility(View.GONE);
                        v.setEnabled(true);
                        shown.setMessage("更新包已校验，点击继续安装。首次安装可能需要允许此来源。");
                        shown.getButton(-1).setText("继续安装");
                        if(foreground)install(target);
                    });
                }catch(Exception ex){
                    ui.post(()->{
                        if(!shown.isShowing()||shown!=dialog)return;
                        ui.removeCallbacks(waiting);
                        bar.setVisibility(View.GONE);
                        v.setEnabled(true);
                        shown.getButton(-1).setText("重试");
                        shown.setMessage("下载或校验失败，请检查网络和可用空间后重试，也可从官网下载完整包。");
                    });
                }
            });
        });
    }
    private void install(int target){
        try{
            if(!owner.getPackageManager().canRequestPackageInstalls()){
                pendingInstall=target;
                ApkUpdate.authorize(owner);
            }else ApkUpdate.install(owner,target);
        }catch(RuntimeException ex){pendingInstall=0;message("系统无法打开安装程序，请选择官网下载");}
    }
    private void browser(String url){
        try{owner.startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse(url)));}
        catch(RuntimeException e){message("请使用浏览器打开 Sharkode 官网下载");}
    }
}
