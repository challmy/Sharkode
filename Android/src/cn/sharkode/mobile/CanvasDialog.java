package cn.sharkode.mobile;

import android.app.Dialog;
import android.graphics.Color;
import android.os.*;
import android.view.*;
import android.webkit.*;
import android.widget.FrameLayout;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.*;
import org.json.*;

final class CanvasDialog extends Dialog {
    final Main app;
    final HostClient host;
    final WebView web;
    final String target;
    final String owner;
    static final java.util.concurrent.ExecutorService draftIO=java.util.concurrent.Executors.newSingleThreadExecutor();
    String draftKey(String thread)throws Exception{return "canvas.draft."+handle(owner+"/"+host.deviceId()+"/"+thread);}

    final boolean arrival;
    volatile boolean closed, asleep;
    LiveVoice voice;
    final CanvasFiles files=new CanvasFiles(this);
    volatile String session="";


    volatile String geometry="[]";
    void measureBrand(){
        ViewGroup bar=app.coreHeader;
        if(closed||bar==null||bar.getChildCount()<3||!bar.isLaidOut()||!web.isLaidOut())return;
        int[] origin=new int[2],xy=new int[2];
        web.getLocationOnScreen(origin);
        float density=web.getResources().getDisplayMetrics().density;
        JSONArray bounds=new JSONArray();
        for(int i:new int[]{0,2}){
            View part=bar.getChildAt(i);
            if(part.getWidth()==0)return;
            part.getLocationOnScreen(xy);
            bounds.put(Float.valueOf((xy[0]-origin[0])/density));
            bounds.put(Float.valueOf((xy[1]-origin[1])/density));
            bounds.put(Float.valueOf(part.getWidth()/density));
            bounds.put(Float.valueOf(part.getHeight()/density));
        }
        String next=bounds.toString();
        if(!geometry.equals(next)){geometry=next;js("window.alignBrand && alignBrand()");}
    }
    int navBottom,imeBottom,cssBottom;
    void updateViewport(FrameLayout root){
        if(closed)return;
        android.graphics.Rect visible=new android.graphics.Rect();
        root.getWindowVisibleDisplayFrame(visible);
        int[] xy=new int[2];root.getLocationOnScreen(xy);
        float scale=root.getResources().getDisplayMetrics().density;
        int covered=visible.isEmpty()?0:xy[1]+root.getHeight()-visible.bottom;
        int keyboard=Math.max(imeBottom,covered>navBottom+70*scale?covered:0);
        if(root.getPaddingBottom()!=keyboard)
            root.setPadding(root.getPaddingLeft(),root.getPaddingTop(),root.getPaddingRight(),keyboard);
        int bottom=keyboard>0?0:Math.round(navBottom/scale);
        if(cssBottom!=bottom){cssBottom=bottom;syncBottom();}
    }
    void syncBottom(){js("window.canvasBottom && canvasBottom("+cssBottom+")");}

    CanvasDialog(Main a,String target,boolean arrival){
        super(a,android.R.style.Theme_Material_NoActionBar);
        app=a;owner=a.email;this.arrival=arrival;host=a.host;this.target=target;
        web=new WebView(a);web.setBackgroundColor(Color.BLACK);
        Window w=getWindow();w.setWindowAnimations(0);
        w.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
        w.setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        if(arrival)w.getDecorView().setAlpha(0f);
        w.setStatusBarColor(Color.BLACK);w.setNavigationBarColor(Color.TRANSPARENT);
        if(Build.VERSION.SDK_INT>=29)w.setNavigationBarContrastEnforced(false);
        web.setFocusableInTouchMode(true);
        w.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        // Fixed CSS controls use the WebView viewport, ignoring WebView padding.
        // Size that viewport inside the safe area. On API 28–29 the decor fits it.
        FrameLayout safeArea=new FrameLayout(a);
        safeArea.setBackgroundColor(Color.BLACK);
        safeArea.addView(web,new FrameLayout.LayoutParams(-1,-1));
        if(Build.VERSION.SDK_INT>=30){
            w.setDecorFitsSystemWindows(false);
            safeArea.setOnApplyWindowInsetsListener((v,i)->{
                android.graphics.Insets b=i.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout());
                navBottom=b.bottom;
                imeBottom=i.getInsets(WindowInsets.Type.ime()).bottom;
                v.setPadding(b.left,b.top,b.right,v.getPaddingBottom());
                updateViewport(safeArea);
                return WindowInsets.CONSUMED;
            });
        }
        safeArea.getViewTreeObserver().addOnGlobalLayoutListener(()->{updateViewport(safeArea);measureBrand();});
        setContentView(safeArea);
        setOnShowListener(dialog->{
            safeArea.requestApplyInsets();
            if(arrival)web.postDelayed(()->{if(active())w.getDecorView().setAlpha(1f);},1400);
        });
        WebSettings settings=web.getSettings();
        settings.setAllowFileAccess(false);settings.setAllowContentAccess(false);
        settings.setBlockNetworkLoads(true);settings.setJavaScriptEnabled(true);
        web.setWebViewClient(new WebViewClient(){
            public void onPageFinished(WebView v,String url){syncBottom();}
            public boolean shouldOverrideUrlLoading(WebView v,WebResourceRequest r){return true;}
        });
        web.addJavascriptInterface(new Bridge(),"Shark");
        try{
            String html=asset("canvas.html").replace("__MARK__",android.util.Base64.encodeToString(bytes("wordmark.png"),2));
            web.loadDataWithBaseURL("https://canvas.invalid/",html,"text/html","UTF-8",null);
        }catch(IOException e){throw new IllegalStateException(e);}
    }
    byte[] bytes(String name)throws IOException{
        try(InputStream in=app.getAssets().open(name);ByteArrayOutputStream b=new ByteArrayOutputStream()){
            byte[] data=new byte[8192];int n;while((n=in.read(data))>0)b.write(data,0,n);return b.toByteArray();
        }
    }
    String asset(String name)throws IOException{return new String(bytes(name),StandardCharsets.UTF_8);}
    boolean active(){return !closed&&app.canvas==this&&app.host==host;}
    void js(String code){app.main.post(()->{if(active())web.evaluateJavascript(code,null);});}
    void sleep(){asleep=true;stopVoice();js("window.sleepCanvas?.()");web.onPause();}
    void wake(){asleep=false;web.onResume();js("window.wakeCanvas?.()");}
    void stopVoice(){if(voice!=null)voice.cancel();voice=null;}
    public void dismiss(){if(closed)return;closed=true;files.reset("");stopVoice();super.dismiss();web.removeJavascriptInterface("Shark");web.destroy();}
    public void onBackPressed(){js("backCanvas()");}
    String handle(String id)throws Exception{
        byte[] b=MessageDigest.getInstance("SHA-256").digest(("sharkode.codex/"+id).getBytes(StandardCharsets.UTF_8));
        StringBuilder text=new StringBuilder();for(int i=0;i<16;i++)text.append(String.format(Locale.ROOT,"%02x",b[i]&255));return text.toString();
    }
    JSONObject watch(JSONObject q)throws Exception{
        String device=host.deviceId(),key=q.getString("key"),window=q.optString("window","chat/"+key);
        if(!window.equals("chat/"+key)){
            if(!q.has("flags")||q.getJSONObject("flags").length()!=0)throw new IOException();
            key=TaskAlerts.prefs(app).getString("canvas.window."+device+"."+window,"");
            for(int i=0;i<app.windows.length();i++){
                JSONObject item=app.windows.optJSONObject(i);
                if(item!=null&&window.equals(item.optString("id"))){String latest=TaskAlerts.taskHandle(item);if(!latest.isEmpty())key=latest;break;}
            }
            if(key.isEmpty())throw new HostClient.Rejected("请在 Core 刷新窗口列表后重试");
        }
        if(!key.matches("[a-f0-9]{32}"))throw new IOException();
        boolean set=q.has("flags"),enabled=false;
        JSONObject data=Main.obj("install",TaskAlerts.install(app),"task",key);
        if(set){
            for(String flag:ProBenefits.TASKS){boolean on=q.getJSONObject("flags").optBoolean(flag);enabled|=on;data.put(flag,on);}
            if(enabled&&!TaskAlerts.permission(app)){
                app.main.post(()->{if(active())AlertCheck.show(app);});
                throw new HostClient.Rejected("请先允许通知");
            }
            data.put("window",window).put("source",q.optString("source","Codex"));
        }
        JSONObject result=host.post("android/watch/"+device+"/"+(set?"set":"status"),data);
        boolean any=false;for(String k:ProBenefits.TASKS)any|=result.optBoolean(k);
        final boolean on=any;
        app.main.post(()->{if(!active())return;TaskAlerts.setSymbol(app,device,window,on);if(on)TaskAlerts.track(app,device,true);TaskAlerts.resume(app);});
        return result;
    }
    JSONObject request(JSONObject q)throws Exception{
        String op=q.getString("op");
        if(op.equals("watch"))return watch(q);
        if(!Arrays.asList("list","read","create","send","answer","interrupt","follow","receipt").contains(op))throw new IOException();
        if(!q.has("thread"))q.put("thread","");
        if(!q.has("text"))q.put("text","");
        if(!q.has("id"))q.put("id",UUID.randomUUID().toString().toUpperCase(Locale.ROOT));
        if(!op.equals("list"))q.put("session",session);
        if(op.equals("send")){
            // Upload errors happen before the message is submitted to the host.
            try{files.upload(q);}
            catch(Exception e){
                String reason=files.cancelled?"已停止上传，附件已保留":e instanceof HostClient.Rejected?e.getMessage():"附件上传失败，未发送";
                return Main.obj("receipt","rejected","reason",reason);
            }
        }
        JSONObject r=host.handle("remote",Main.obj("chat",Main.obj("_0",q)));
        if(!r.has("agentPage"))throw new HostClient.Rejected("请更新电脑端并开启 Canvas。");
        if(op.equals("list")){
            session=r.getString("instance");
            r.getJSONObject("agentPage").put("windowsHost","windows".equals(r.optString("hostPlatform")));
        }
        JSONObject page=r.getJSONObject("agentPage");
        JSONArray rooms=page.optJSONArray("threads");
        if(rooms!=null)for(int i=0;i<rooms.length();i++){
            JSONObject room=rooms.getJSONObject(i);String id=room.getString("id"),key=handle(id);
            room.put("key",key);
        }
        if(page.has("thread")){JSONObject room=page.getJSONObject("thread");room.put("key",handle(room.getString("id")));}
        return page;
    }
    static final int EXPORT=1497;
    String exportText;
    void exported(android.content.Intent result){
        String text=exportText;exportText=null;
        if(!active()||text==null||result==null||result.getData()==null||!"content".equals(result.getData().getScheme()))return;
        draftIO.execute(()->{
            try(OutputStream writer=app.getContentResolver().openOutputStream(result.getData(),"wt")){
                writer.write(text.getBytes(StandardCharsets.UTF_8));
            }catch(Exception e){js("warn('导出失败')");return;}
            js("warn('已导出成果')");
        });
    }
    final class Bridge {
        @JavascriptInterface public void artifacts(String op,String raw){
            if(closed||raw==null||raw.length()>2100000)return;
            draftIO.execute(()->{try{
                String key="canvas.artifacts."+handle(owner+"/"+host.deviceId());
                JSONObject prior=Session.read(app,key);
                JSONArray list=prior==null?new JSONArray():prior.getJSONArray("items");
                String notice="";
                if("save".equals(op)||"remove".equals(op)){
                    JSONObject item=new JSONObject(raw);
                    boolean add="save".equals(op);
                    JSONArray next=new JSONArray();
                    if(add)next.put(item);
                    for(int i=0;i<list.length();i++){
                        JSONObject row=list.getJSONObject(i);
                        if(!row.getString("thread").equals(item.getString("thread"))||!row.getString("id").equals(item.getString("id")))next.put(row);
                    }
                    if(next.length()>100||next.toString().getBytes(StandardCharsets.UTF_8).length>2000000){
                        js("warn('本机收藏空间不足，请先导出并移除部分成果')");return;
                    }
                    Session.save(app,key,Main.obj("items",next));
                    list=next;notice=add?"已存为成果":"已移除收藏";
                }
                js("shelfLoaded("+list+","+JSONObject.quote(notice)+")");
            }catch(Exception e){js("warn('无法读写本机收藏，请重试')");}});
        }
        @JavascriptInterface public void exportArtifact(String text,String ext){
            app.main.post(()->{
                if(!active()||asleep||text==null||text.isEmpty()||exportText!=null)return;
                android.content.Intent intent=new android.content.Intent(android.content.Intent.ACTION_CREATE_DOCUMENT);
                intent.addCategory(android.content.Intent.CATEGORY_OPENABLE);
                intent.setType("text/plain");
                intent.putExtra(android.content.Intent.EXTRA_TITLE,"Canvas-"+System.currentTimeMillis()+("md".equals(ext)?".md":".txt"));
                exportText=text;
                try{app.startActivityForResult(intent,EXPORT);}catch(Exception e){exportText=null;js("warn('无法打开文件选择器')");}
            });
        }

        @JavascriptInterface public String linePosition(String text){
            try{
                byte[] bytes=text.getBytes(StandardCharsets.UTF_8);
                byte[] hash=MessageDigest.getInstance("SHA-256").digest(bytes);
                return Main.obj("count",bytes.length,"digest",android.util.Base64.encodeToString(
                    Arrays.copyOf(hash,12),android.util.Base64.NO_WRAP)).toString();
            }catch(Exception e){return "null";}
        }
        @JavascriptInterface public String brandBounds(){return geometry;}
        @JavascriptInterface public void brandReady(){web.post(()->{
            if(active())web.postVisualStateCallback(1,new WebView.VisualStateCallback(){
                public void onComplete(long id){if(active())getWindow().getDecorView().setAlpha(1f);}
            });
        });}
        @JavascriptInterface public boolean arrival(){return arrival&&android.animation.ValueAnimator.areAnimatorsEnabled();}
        @JavascriptInterface public void saveDraft(String thread,String text,String request,int ticket){
            draftIO.execute(()->{try{
                if(thread.isEmpty()||text.length()>64000||request.length()>64)throw new IOException();
                String key=draftKey(thread);
                if(text.isEmpty()&&request.isEmpty())TaskAlerts.prefs(app).edit().remove(key).apply();
                else Session.save(app,key,Main.obj("text",text,"request",request),ticket!=0);
                if(ticket!=0)js("reply("+ticket+",true,null)");
            }catch(Exception e){
                if(ticket!=0)js("reply("+ticket+",null,'草稿暂时无法保存，未发送')");
                else js("warn('草稿暂时无法保存')");
            }});
        }
        @JavascriptInterface public void readDraft(String thread,int stamp){
            draftIO.execute(()->{try{
                JSONObject state=Session.read(app,draftKey(thread));
                if(state==null)state=new JSONObject();
                js("restoreDraft("+stamp+","+JSONObject.quote(state.optString("text"))+","+JSONObject.quote(state.optString("request"))+")");
            }catch(Exception e){js("restoreDraft("+stamp+",null)");}});
        }
        @JavascriptInterface public void remoteWindow(){app.main.post(()->{
            if(!active())return;
            app.getPreferences(0).edit().putBoolean("canvas",false).apply();
            app.canvas=null;dismiss();app.resumeRemote();app.list();
        });}
        @JavascriptInterface public void openLink(String link){app.main.post(()->{
            if(!active()||asleep||link.length()>4096)return;
            android.net.Uri uri=android.net.Uri.parse(link);
            if(!("https".equals(uri.getScheme())||"http".equals(uri.getScheme()))||uri.getHost()==null)return;
            try{app.startActivity(new android.content.Intent(android.content.Intent.ACTION_VIEW,uri).addCategory(android.content.Intent.CATEGORY_BROWSABLE));}
            catch(RuntimeException ignored){js("warn('未找到浏览器')");}
        });}
        @JavascriptInterface public void pick(String id,boolean images,int count){app.main.post(()->files.pick(id,images,count));}
        @JavascriptInterface public void forget(String id){files.remove(id);}
        @JavascriptInterface public void cancelUpload(){files.cancelled=true;}
        @JavascriptInterface public void clearFiles(){files.reset("");}
        @JavascriptInterface public String target(){return target;}
        @JavascriptInterface public String messageID(){return UUID.randomUUID().toString().toUpperCase(Locale.ROOT);}
        @JavascriptInterface public String windowName(String id){
            JSONArray windows=app.windows;
            for(int i=0;i<windows.length();i++){
                JSONObject row=windows.optJSONObject(i);
                if(row!=null&&id.equals(row.optString("id")))return row.optString("app","Core")+" · "+row.optString("title","");
            }
            return "";
        }
        @JavascriptInterface public String watched(){
            return new JSONArray(TaskAlerts.prefs(app).getStringSet("watch.windows."+host.deviceId(),Collections.emptySet())).toString();
        }
        @JavascriptInterface public void core(){app.main.post(()->{if(active()){
            app.getPreferences(0).edit().putBoolean("canvas",false).apply();app.canvas=null;dismiss();app.resumeRemote();
        }});}
        @JavascriptInterface public void vibrate(){app.main.post(()->{if(active())app.haptic(web,HapticFeedbackConstants.LONG_PRESS);});}
        @JavascriptInterface public void record(int mode){app.main.post(()->{
            if(!active()||asleep)return;
            if(mode<0){stopVoice();return;}
            if(mode==0){if(voice!=null)voice.finish();return;}
            if(!app.allowVoice()){js("dictate('',true,true)");return;}
            stopVoice();voice=new LiveVoice((text,done,error)->{
                js("dictate("+JSONObject.quote(text)+","+done+","+error+")");if(done)voice=null;
            });voice.start(host.voiceToken());
        });}
        @JavascriptInterface public void rpc(int ticket,String raw){
            if(!active()||asleep||raw.length()>130000){js("reply("+ticket+",null,'操作不可用')");return;}
            app.network.execute(()->{
                if(!active()||asleep){js("reply("+ticket+",null,'已暂停')");return;}
                try{
                    JSONObject result=request(new JSONObject(raw));
                    js("reply("+ticket+",JSON.parse("+JSONObject.quote(result.toString())+"),null)");
                }catch(Exception e){
                    String reason=files.cancelled&&e instanceof IOException&&"上传已取消".equals(e.getMessage())?"已停止上传，附件已保留":e instanceof HostClient.Rejected?e.getMessage():"暂时未收到电脑回复，请检查连接";
                    js("reply("+ticket+",null,"+JSONObject.quote(reason)+")");
                }
            });
        }
    }
}
