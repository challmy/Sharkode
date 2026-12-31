package cn.sharkode.mobile;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.graphics.Color;
import android.net.Uri;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;
import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.util.Locale;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import peer.Peer;

/** Embedded Tailscale node settings. Uses the same StationSheet rows as the rest of the app. */
final class TailnetSettings {
    static final String KEY_ENABLED="builtinTailnet",KEY_HOST="builtinTailnetHost";
    private static final String ON_TIP="内置节点通过应用内嵌虚拟网络接口加入 tailnet，不创建系统 VPN，也不需要安装 Tailscale App。\n\n节点可在 tailnet 管理后台移除；移除后连接会中断，需要重新登录。若手机同时运行系统 Tailscale，建议只保留一个启用。";
    private static final String OFF_TIP="内置 Tailscale 在应用内直接接入 tailnet，不创建系统 VPN。开启后，连接电脑时会通过内嵌虚拟网络接口直连同一 tailnet 的设备。\n\n首次启用需要登录 tailnet：可使用 Auth Key，或在浏览器中完成登录。Auth Key 只用于本次登录，不会保存。";
    private static final ExecutorService worker=Executors.newSingleThreadExecutor();
    private static final long POLL_MS=1000,MESH_SETTLE_MS=9000;
    private static Main observed;
    private static boolean observing,wasRunning;
    private static long runningSince;
    private static int meshRetries;
    private static boolean browserLoginPending;
    private static String lastBrowserLoginUrl="";
    private static TextView summaryRow;
    private static Runnable sheetRefresh;
    private static final Runnable watch=new Runnable(){
        public void run(){
            Main app=observed;
            if(app==null||!observing||app.isDestroyed()||app.isFinishing())return;
            maybeOpenBrowserLogin(app);
            if(summaryRow!=null)refreshRow(app);
            if(sheetRefresh!=null)sheetRefresh.run();
            JSONObject status=status();
            boolean running=status.optBoolean("enabled")&&"Running".equals(status.optString("state"));
            if(running!=wasRunning){
                wasRunning=running;
                runningSince=running?android.os.SystemClock.elapsedRealtime():0;
                meshRetries=0;
                reconnect(app);
            }else if(running&&runningSince!=0&&android.os.SystemClock.elapsedRealtime()-runningSince>=MESH_SETTLE_MS
                    &&meshRetries<2&&ConnectionPreference.selected(app)==ConnectionPreference.TAILSCALE
                    &&app.watching()&&app.direct.lastDirect()&&!app.direct.meshActive()){
                // The overlay can be Running before its first WireGuard handshake
                // completes. Retry once the transport has settled so the active
                // link is rebuilt with the mesh candidates instead of staying on fallback.
                meshRetries++;
                runningSince=android.os.SystemClock.elapsedRealtime();
                reconnect(app);
            }
            app.main.postDelayed(this,POLL_MS);
        }
    };

    private TailnetSettings(){}

    static String dir(Main app){return new File(app.getFilesDir(),"tailnet").getAbsolutePath();}

    static JSONObject status(){
        try{return new JSONObject(Peer.androidTailnetStatus());}
        catch(Exception e){return new JSONObject();}
    }

    static String summary(Main app){
        JSONObject status=status();
        boolean wanted=app.getPreferences(0).getBoolean(KEY_ENABLED,false);
        if(!status.optBoolean("enabled"))return wanted?"正在启动…":"未开启";
        String state=status.optString("state","");
        if("Running".equals(state)){
            String ip=status.optString("ip4");
            if(ip.isEmpty())ip=status.optString("ip6");
            return ip.isEmpty()?"已连接":"已连接 · "+ip;
        }
        if("NeedsLogin".equals(state))return "等待登录";
        if("NeedsMachineAuth".equals(state))return "等待管理员批准";
        if("Stopped".equals(state))return "已停止";
        if(!status.optString("error").isEmpty())return "连接异常";
        return "正在连接…";
    }

    private static String stateTitle(JSONObject status,boolean wanted){
        if(!status.optBoolean("enabled"))return wanted?"正在启动…":"未开启";
        String state=status.optString("state","");
        if("Running".equals(state))return "已连接";
        if("NeedsLogin".equals(state))return "等待登录";
        if("NeedsMachineAuth".equals(state))return "等待管理员批准";
        if("Stopped".equals(state))return "已停止";
        if("Starting".equals(state)||"NoState".equals(state)||state.isEmpty())return "正在连接…";
        return state;
    }

    private static String deviceHost(Main app){
        String saved=app.getPreferences(0).getString(KEY_HOST,"");
        if(!saved.isEmpty())return saved;
        String model=android.os.Build.MODEL==null?"":android.os.Build.MODEL;
        String clean=model.replaceAll("[^A-Za-z0-9]+","-").replaceAll("^-+|-+$","").toLowerCase(Locale.ROOT);
        String host=clean.isEmpty()?"sharkode-android":"sharkode-"+clean;
        if(host.length()>40)host=host.substring(0,40).replaceAll("-+$","");
        app.getPreferences(0).edit().putString(KEY_HOST,host).apply();
        return host;
    }

    private static void refreshRow(Main app){
        TextView row=summaryRow;
        if(row==null)return;
        String text="内置 Tailscale    "+summary(app);
        if(!text.contentEquals(row.getText()))row.setText(text);
    }

    static void resume(Main app){
        if(!app.getPreferences(0).getBoolean(KEY_ENABLED,false))return;
        final String dir=dir(app),host=deviceHost(app);
        worker.execute(()->{
            JSONObject status=status();
            if(status.optBoolean("enabled"))return;
            String error="";
            try{Peer.startAndroidTailnet(dir,host,"","");}
            catch(Exception failure){
                error=failure.getMessage()==null||failure.getMessage().isEmpty()?"无法启动内置 Tailscale":failure.getMessage();
            }
            final String failure=error;
            app.main.post(()->{
                if(!failure.isEmpty()){
                    app.getPreferences(0).edit().putBoolean(KEY_ENABLED,false).apply();
                    Toast.makeText(app,failure,Toast.LENGTH_LONG).show();
                }
                refreshRow(app);
                if(sheetRefresh!=null)sheetRefresh.run();
            });
        });
    }

    static void observe(Main app){
        boolean fresh=observed!=app;
        observed=app;observing=true;
        app.main.removeCallbacks(watch);
        if(fresh){wasRunning=false;runningSince=0;meshRetries=0;}
        else if(!wasRunning){
            JSONObject status=status();
            wasRunning=status.optBoolean("enabled")&&"Running".equals(status.optString("state"));
        }
        app.main.postDelayed(watch,300);
    }

    static void pause(Main app){
        observing=false;
        app.main.removeCallbacks(watch);
    }

    static void release(Main app){
        if(observed==app){
            observing=false;
            app.main.removeCallbacks(watch);
            summaryRow=null;
            sheetRefresh=null;
            observed=null;
        }
    }

    static void reconnect(Main app){
        app.video.execute(app.direct::close);
        if(app.watching())app.start();
    }

    static void show(Main app,TextView row){
        summaryRow=row;
        StationSheet sheet=new StationSheet(app,"内置 Tailscale");
        sheet.navigationPage("内置 Tailscale");
        LinearLayout main=sheet.group();
        Switch toggle=sheet.toggle(main,"使用内置 Tailscale",app.getPreferences(0).getBoolean(KEY_ENABLED,false)||status().optBoolean("enabled"));
        app.rowIcon(toggle,"tailnet",0xff343436);
        LinearLayout info=sheet.group();
        TextView state=sheet.action(info,"状态    未开启",0xff171719,()->{});
        TextView network=sheet.action(info,"Tailnet 名    —",0xff171719,()->{});
        TextView ipv4=sheet.action(info,"节点地址    —",0xff171719,()->{});
        TextView ipv6=sheet.action(info,"IPv6 地址    —",0xff171719,()->{});
        TextView device=sheet.action(info,"设备名称    —",0xff171719,()->{});
        TextView expiry=sheet.action(info,"到期时间    —",0xff171719,()->{});
        TextView magic=sheet.action(info,"MagicDNS 域名    —",0xff171719,()->{});
        LinearLayout routing=sheet.group();
        LinearLayout login=sheet.group();
        LinearLayout actions=sheet.group();
        sheet.action(actions,"退出登录并移除节点",0xffb63c34,()->StationSheet.confirm(app,"退出内置 Tailscale？","将停止内嵌节点并清除本机保存的节点状态，下次需要重新登录。正在使用内置 Tailscale 的连接会回退到其他线路。","退出登录",true,()->logout(app),null));
        TextView problem=app.text("",13);problem.setGravity(Gravity.START);problem.setPadding(app.dp(16),0,app.dp(16),app.dp(8));problem.setTextColor(0xffb63c34);
        sheet.body.addView(problem);
        TextView tip=app.text("",13);tip.setGravity(Gravity.START);tip.setPadding(app.dp(16),app.dp(12),app.dp(16),app.dp(16));
        sheet.body.addView(tip);
        final boolean[] syncing={false};
        final boolean[] routeSyncing={false};
        final boolean[] lanSyncing={false};
        final Runnable[] renderRef=new Runnable[1];
        final TextView exitRow=sheet.action(routing,"Exit Node    未选择",0xff171719,()->chooseExitNode(app,renderRef[0]));
        final Switch lanToggle=sheet.toggle(routing,"允许访问 Exit Node 局域网",false);
        final Switch routesToggle=sheet.toggle(routing,"接受子网路由",false);
        final TextView routesRow=sheet.action(routing,"已学习子网路由    未开启",0xff171719,()->showRoutes(app));
        sheet.action(routing,"查看 tailnet 设备",0xff171719,()->showDevices(app));
        sheet.action(routing,"解析 MagicDNS 名称",0xff171719,()->askResolveName(app));
        final TextView openRow=sheet.action(login,"在浏览器中打开登录链接",0xff1476d9,()->openLogin(app));
        final TextView copyRow=sheet.action(login,"复制登录链接",0xff171719,()->copyLogin(app));
        final TextView keyRow=sheet.action(login,"使用 Auth Key 登录",0xff171719,()->askAuthKey(app,renderRef[0]));
        final TextView linkRow=sheet.action(login,"重新生成登录链接",0xff171719,()->launchBrowserLogin(app,renderRef[0]));
        final Runnable render=new Runnable(){
            public void run(){
                JSONObject status=status();
                boolean wanted=app.getPreferences(0).getBoolean(KEY_ENABLED,false);
                boolean on=status.optBoolean("enabled")||wanted;
                String stateValue=status.optString("state","");
                boolean needsLogin="NeedsLogin".equals(stateValue);
                String loginUrl=status.optString("loginUrl");
                boolean hasLink=!loginUrl.isEmpty();
                syncing[0]=true;toggle.setChecked(on);syncing[0]=false;
                state.setText("状态    "+stateTitle(status,wanted));
                String tailnet=status.optString("tailnet");
                network.setVisibility(on?View.VISIBLE:View.GONE);network.setText("Tailnet 名    "+(tailnet.isEmpty()?"—":tailnet));
                String v4=status.optString("ip4"),v6=status.optString("ip6");
                info.setVisibility(on||!v4.isEmpty()||!v6.isEmpty()?View.VISIBLE:View.GONE);
                ipv4.setVisibility(v4.isEmpty()?View.GONE:View.VISIBLE);ipv4.setText("节点地址    "+v4);
                ipv6.setVisibility(v6.isEmpty()?View.GONE:View.VISIBLE);ipv6.setText("IPv6 地址    "+v6);
                String host=status.optString("hostname");
                if(host.isEmpty())host=app.getPreferences(0).getString(KEY_HOST,"");
                device.setVisibility(on?View.VISIBLE:View.GONE);device.setText("设备名称    "+(host.isEmpty()?"—":host));
                String expires=status.optString("keyExpiry");
                String expiryText=status.optBoolean("expired")?"已过期，请重新登录":expires.isEmpty()?"—":expires.length()>=10?expires.substring(0,10):expires;
                expiry.setVisibility(on?View.VISIBLE:View.GONE);expiry.setText("到期时间    "+expiryText);
                String suffix=status.optString("magicDnsSuffix");
                magic.setText("MagicDNS 域名    "+(suffix.isEmpty()?"—":suffix));
                boolean connected=on&&"Running".equals(stateValue);
                routing.setVisibility(connected?View.VISIBLE:View.GONE);
                String exitId=status.optString("exitNodeId"),exitName=status.optString("exitNodeName");
                exitRow.setText("Exit Node    "+(exitId.isEmpty()?"未选择":exitName.isEmpty()?exitId:exitName));
                boolean hasExit=!exitId.isEmpty();
                lanToggle.setEnabled(hasExit);lanToggle.setAlpha(hasExit?1f:.45f);
                if(!routeSyncing[0]){routeSyncing[0]=true;routesToggle.setChecked(status.optBoolean("acceptRoutes"));routeSyncing[0]=false;}
                if(!lanSyncing[0]){lanSyncing[0]=true;lanToggle.setChecked(hasExit&&status.optBoolean("exitNodeAllowLan"));lanSyncing[0]=false;}
                JSONArray routes=status.optJSONArray("subnetRoutes");
                int routeCount=routes==null?0:routes.length();
                routesRow.setText("已学习子网路由    "+(status.optBoolean("acceptRoutes")?routeCount+" 条":"未开启"));
                openRow.setVisibility(hasLink?View.VISIBLE:View.GONE);
                copyRow.setVisibility(hasLink?View.VISIBLE:View.GONE);
                keyRow.setVisibility(needsLogin?View.VISIBLE:View.GONE);
                linkRow.setVisibility(needsLogin?View.VISIBLE:View.GONE);
                login.setVisibility(hasLink||needsLogin?View.VISIBLE:View.GONE);
                StringBuilder issues=new StringBuilder();
                String error=status.optString("error");
                if(!error.isEmpty())issues.append(error);
                JSONArray health=status.optJSONArray("health");
                if(health!=null)for(int i=0;i<health.length();i++){
                    String item=health.optString(i,"");
                    if(item.isEmpty())continue;
                    if(issues.length()>0)issues.append('\n');
                    issues.append(item);
                }
                problem.setVisibility(issues.length()>0?View.VISIBLE:View.GONE);problem.setText(issues.toString());
                actions.setVisibility(on?View.VISIBLE:View.GONE);
                tip.setText(on?ON_TIP:OFF_TIP);
                refreshRow(app);
            }
        };
        renderRef[0]=render;
        routesToggle.setOnCheckedChangeListener((v,checked)->{
            if(routeSyncing[0])return;
            routeSyncing[0]=true;
            worker.execute(()->{
                String failure="";
                try{Peer.setTailnetAcceptRoutes(checked);}catch(Exception e){failure=cleanError(e,"无法更新子网路由设置");}
                final String error=failure;
                app.main.post(()->{
                    routeSyncing[0]=false;
                    if(!error.isEmpty()){
                        routeSyncing[0]=true;routesToggle.setChecked(!checked);routeSyncing[0]=false;
                        Toast.makeText(app,error,Toast.LENGTH_LONG).show();
                    }else Toast.makeText(app,checked?"已开启子网路由":"已停止接受子网路由",Toast.LENGTH_SHORT).show();
                    render.run();
                });
            });
        });
        lanToggle.setOnCheckedChangeListener((v,checked)->{
            if(lanSyncing[0])return;
            lanSyncing[0]=true;
            worker.execute(()->{
                String failure="";
                try{Peer.setTailnetExitNodeAllowLan(checked);}catch(Exception e){failure=cleanError(e,"无法更新 Exit Node 局域网设置");}
                final String error=failure;
                app.main.post(()->{
                    lanSyncing[0]=false;
                    if(!error.isEmpty()){
                        lanSyncing[0]=true;lanToggle.setChecked(!checked);lanSyncing[0]=false;
                        Toast.makeText(app,error,Toast.LENGTH_LONG).show();
                    }else Toast.makeText(app,checked?"允许访问 Exit Node 局域网":"已关闭 Exit Node 局域网访问",Toast.LENGTH_SHORT).show();
                    render.run();
                });
            });
        });
        toggle.setOnCheckedChangeListener((v,checked)->{
            if(syncing[0])return;
            if(checked){
                syncing[0]=true;toggle.setChecked(false);syncing[0]=false;
                if(new File(dir(app),"tailscaled.state").exists())launch(app,"",render);
                else activate(app,render);
            }else{
                syncing[0]=true;toggle.setChecked(true);syncing[0]=false;
                StationSheet.confirm(app,"关闭内置 Tailscale？","关闭后内嵌虚拟网卡会下线，正在使用内置 Tailscale 建立的连接会回退到其他线路。节点登录状态会保留，可随时重新开启。","关闭",true,()->disable(app,render),render::run);
            }
        });
        sheetRefresh=render;
        sheet.setOnDismissListener(d->{
            if(sheetRefresh==render)sheetRefresh=null;
            refreshRow(app);
        });
        render.run();
        sheet.show();
    }

    private static void activate(Main app,Runnable after){
        StationSheet picker=new StationSheet(app,"启用内置 Tailscale");
        picker.navigationPage("启用内置 Tailscale");
        LinearLayout group=picker.group();
        picker.action(group,"使用 Auth Key 登录",Color.BLACK,()->{picker.dismiss();askAuthKey(app,after);});
        picker.action(group,"浏览器登录",Color.BLACK,()->{picker.dismiss();launchBrowserLogin(app,after);});
        TextView hint=app.text("Auth Key 在 tailnet 管理后台创建。它只用于本次登录，不会保存到设置，也不会发送给 Sharkode 服务器。\n\n浏览器登录会生成一次性登录链接，完成授权后自动连接。",13);
        hint.setGravity(Gravity.START);
        hint.setPadding(app.dp(16),app.dp(12),app.dp(16),app.dp(16));
        picker.body.addView(hint);
        picker.show();
    }

    private static void askAuthKey(Main app,Runnable after){
        StationSheet edit=new StationSheet(app,"Auth Key 登录");
        TextView hint=app.text("粘贴 tailnet 管理后台生成的 Auth Key。它只用于本次登录，不会保存。",13);
        hint.setGravity(Gravity.START);
        hint.setPadding(app.dp(16),app.dp(4),app.dp(16),app.dp(10));
        edit.body.addView(hint);
        EditText field=app.field(edit.body,"tskey-auth-…",InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_PASSWORD);
        field.setSingleLine(true);
        field.setImeOptions(EditorInfo.IME_ACTION_DONE);
        field.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        final Runnable submit=()->{
            String key=field.getText().toString().trim();
            if(key.isEmpty()){field.setError("请输入 Auth Key");return;}
            edit.dismiss();
            launch(app,key,after);
        };
        edit.done.setText("登录");
        edit.done.setOnClickListener(v->submit.run());
        field.setOnEditorActionListener((v,actionId,event)->{
            if(actionId==EditorInfo.IME_ACTION_DONE){submit.run();return true;}
            return false;
        });
        edit.show();
    }

    private static void launch(Main app,String authKey,Runnable after){
        String dir=dir(app),host=deviceHost(app);
        app.getPreferences(0).edit().putBoolean(KEY_ENABLED,true).putString(KEY_HOST,host).apply();
        worker.execute(()->{
            boolean started=false;
            String message="无法启动内置 Tailscale";
            try{Peer.startAndroidTailnet(dir,host,"",authKey);started=true;}
            catch(Exception error){if(error.getMessage()!=null&&!error.getMessage().isEmpty())message=error.getMessage();}
            final boolean ok=started;final String failure=message;
            app.main.post(()->{
                if(!ok){
                    app.getPreferences(0).edit().putBoolean(KEY_ENABLED,false).apply();
                    Toast.makeText(app,failure,Toast.LENGTH_LONG).show();
                }
                if(after!=null)after.run();
                refreshRow(app);
            });
        });
    }

    private static void launchBrowserLogin(Main app,Runnable after){
        Toast.makeText(app,"正在生成登录链接…",Toast.LENGTH_SHORT).show();
        launch(app,"",()->{browserLoginPending=true;lastBrowserLoginUrl="";if(after!=null)after.run();});
    }

    private static void maybeOpenBrowserLogin(Main app){
        if(!browserLoginPending)return;
        if(!app.getPreferences(0).getBoolean(KEY_ENABLED,false)){browserLoginPending=false;return;}
        JSONObject status=status();
        String url=status.optString("loginUrl");
        if(url.isEmpty()||url.equals(lastBrowserLoginUrl))return;
        browserLoginPending=false;lastBrowserLoginUrl=url;
        openLoginUrl(app,url);
    }

    private static void disable(Main app,Runnable after){
        worker.execute(()->{
            try{Peer.stopAndroidTailnet();}catch(Exception ignored){}
            app.main.post(()->{
                app.getPreferences(0).edit().putBoolean(KEY_ENABLED,false).apply();
                wasRunning=false;
                if(after!=null)after.run();
                refreshRow(app);
                reconnect(app);
            });
        });
    }

    private static void logout(Main app){
        final String dir=dir(app);
        worker.execute(()->{
            String failure="";
            try{Peer.logoutAndroidTailnet();}
            catch(Exception error){
                try{Peer.stopAndroidTailnet();}catch(Exception ignored){}
                if(error.getMessage()!=null&&!error.getMessage().isEmpty())failure=error.getMessage();
                else failure="logout failed";
            }
            deleteTree(new File(dir));
            final boolean unconfirmed=!failure.isEmpty();
            app.main.post(()->{
                app.getPreferences(0).edit().putBoolean(KEY_ENABLED,false).apply();
                wasRunning=false;
                Toast.makeText(app,unconfirmed?"已清除本地节点状态，但未能通知 tailnet 服务器":"已退出内置 Tailscale",unconfirmed?Toast.LENGTH_LONG:Toast.LENGTH_SHORT).show();
                if(sheetRefresh!=null)sheetRefresh.run();
                refreshRow(app);
                reconnect(app);
            });
        });
    }

    private static String cleanError(Exception error,String fallback){
        String message=error==null?null:error.getMessage();
        return message==null||message.trim().isEmpty()?fallback:message.trim();
    }

    private static void copyText(Main app,String text,String label){
        if(text==null||text.isEmpty())return;
        app.getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("Sharkode",text));
        Toast.makeText(app,"已复制"+label,Toast.LENGTH_SHORT).show();
    }

    private static String firstIp(JSONObject peer){
        JSONArray ips=peer.optJSONArray("ips");
        if(ips==null)return "";
        for(int i=0;i<ips.length();i++){
            String ip=ips.optString(i,"");
            if(!ip.isEmpty())return ip;
        }
        return "";
    }

    private static void chooseExitNode(Main app,Runnable after){
        worker.execute(()->{
            String data=null,error="";
            try{data=Peer.tailnetPeers();}
            catch(Exception e){error=cleanError(e,"无法读取 tailnet 设备");}
            final String raw=data,failure=error;
            app.main.post(()->{
                if(!failure.isEmpty()){Toast.makeText(app,failure,Toast.LENGTH_LONG).show();return;}
                try{
                    JSONObject root=new JSONObject(raw);
                    JSONArray peers=root.optJSONArray("peers");
                    String current=root.optString("exitNodeId","");
                    StationSheet picker=new StationSheet(app,"Exit Node");
                    picker.navigationPage("Exit Node");
                    LinearLayout group=picker.group();
                    picker.action(group,"不使用 Exit Node",0xff171719,()->{picker.dismiss();setExitNode(app,"",after);});
                    int count=0;
                    if(peers!=null)for(int i=0;i<peers.length();i++){
                        JSONObject peer=peers.optJSONObject(i);
                        if(peer==null||peer.optBoolean("self")||!peer.optBoolean("exitNodeOption"))continue;
                        String id=peer.optString("id"),name=peer.optString("name","未命名"),ip=firstIp(peer);
                        String label=(id.equals(current)?"✓ ":"")+name+(ip.isEmpty()?"":" · "+ip)+(peer.optBoolean("online")?"":" · 离线");
                        picker.action(group,label,0xff171719,()->{picker.dismiss();setExitNode(app,id,after);});
                        count++;
                    }
                    if(count==0){
                        TextView hint=app.text("当前 tailnet 没有已批准为 Exit Node 的设备。请在 tailnet 管理后台为设备开启 Exit Node 并完成审批。",13);
                        hint.setGravity(Gravity.START);hint.setPadding(app.dp(16),app.dp(12),app.dp(16),app.dp(16));
                        picker.body.addView(hint);
                    }
                    picker.show();
                }catch(Exception e){Toast.makeText(app,cleanError(e,"设备列表格式错误"),Toast.LENGTH_LONG).show();}
            });
        });
    }

    private static void setExitNode(Main app,String id,Runnable after){
        worker.execute(()->{
            String failure="";
            try{Peer.setTailnetExitNode(id);}catch(Exception e){failure=cleanError(e,"无法设置 Exit Node");}
            final String error=failure;
            app.main.post(()->{
                Toast.makeText(app,error.isEmpty()?(id.isEmpty()?"已停止使用 Exit Node":"已选择 Exit Node"):error,error.isEmpty()?Toast.LENGTH_SHORT:Toast.LENGTH_LONG).show();
                if(after!=null)after.run();
                refreshRow(app);
            });
        });
    }

    private static void showDevices(Main app){
        worker.execute(()->{
            String data=null,error="";
            try{data=Peer.tailnetPeers();}
            catch(Exception e){error=cleanError(e,"无法读取 tailnet 设备");}
            final String raw=data,failure=error;
            app.main.post(()->{
                if(!failure.isEmpty()){Toast.makeText(app,failure,Toast.LENGTH_LONG).show();return;}
                try{
                    JSONObject root=new JSONObject(raw);
                    JSONArray peers=root.optJSONArray("peers");
                    StationSheet sheet=new StationSheet(app,"tailnet 设备");
                    sheet.navigationPage("tailnet 设备");
                    LinearLayout group=sheet.group();
                    int count=0,online=0;
                    if(peers!=null)for(int i=0;i<peers.length();i++){
                        JSONObject peer=peers.optJSONObject(i);
                        if(peer==null)continue;
                        StringBuilder label=new StringBuilder(peer.optString("name","未命名"));
                        if(peer.optBoolean("self"))label.append(" · 本机");
                        label.append(peer.optBoolean("online")?" · 在线":" · 离线");
                        String ip=firstIp(peer),dns=peer.optString("dnsName"),os=peer.optString("os");
                        if(!ip.isEmpty()||!dns.isEmpty()||!os.isEmpty()){
                            label.append('\n');
                            boolean first=true;
                            if(!ip.isEmpty()){label.append(ip);first=false;}
                            if(!os.isEmpty()){if(!first)label.append(" · ");label.append(os);first=false;}
                            if(!dns.isEmpty()){if(!first)label.append(" · ");label.append(dns);}
                        }
                        JSONArray routes=peer.optJSONArray("routes");
                        if(routes!=null&&routes.length()>0){
                            label.append("\n子网路由    ");
                            for(int j=0;j<routes.length();j++){if(j>0)label.append("、");label.append(routes.optString(j,""));}
                        }
                        if(peer.optBoolean("exitNodeOption"))label.append("\n可作为 Exit Node");
                        final String copy=!ip.isEmpty()?ip:dns;
                        final String copyLabel=!ip.isEmpty()?"节点地址":"MagicDNS 名称";
                        sheet.action(group,label.toString(),0xff171719,()->copyText(app,copy,copyLabel));
                        count++;
                        if(peer.optBoolean("online"))online++;
                    }
                    if(count==0)sheet.action(group,"暂无 tailnet 设备",0xff171719,()->{});
                    TextView hint=app.text(count+" 台设备，"+online+" 台在线。点击设备可复制节点地址或 MagicDNS 名称；列表来自 tailnet 控制面缓存。",13);
                    hint.setGravity(Gravity.START);hint.setPadding(app.dp(16),app.dp(4),app.dp(16),app.dp(14));
                    sheet.body.addView(hint);
                    LinearLayout refresh=sheet.group();
                    sheet.action(refresh,"刷新设备列表",0xff1476d9,()->{sheet.dismiss();showDevices(app);});
                    sheet.show();
                }catch(Exception e){Toast.makeText(app,cleanError(e,"设备列表格式错误"),Toast.LENGTH_LONG).show();}
            });
        });
    }

    private static void showRoutes(Main app){
        JSONObject status=status();
        JSONArray routes=status.optJSONArray("subnetRoutes");
        StationSheet sheet=new StationSheet(app,"子网路由");
        sheet.navigationPage("子网路由");
        LinearLayout group=sheet.group();
        int count=routes==null?0:routes.length();
        boolean added=false;
        if(routes!=null)for(int i=0;i<routes.length();i++){
            final String prefix=routes.optString(i,"");
            if(prefix.isEmpty())continue;
            sheet.action(group,prefix,0xff171719,()->copyText(app,prefix,"子网路由"));
            added=true;
        }
        if(!added)sheet.action(group,"暂无已学习的子网路由",0xff171719,()->{});
        TextView hint=app.text(status.optBoolean("acceptRoutes")?"子网路由由 tailnet 中的子网路由器广播；点击可复制网段。":"请先开启“接受子网路由”。当前已学习的网段数量："+count+"。",13);
        hint.setGravity(Gravity.START);hint.setPadding(app.dp(16),app.dp(4),app.dp(16),app.dp(14));
        sheet.body.addView(hint);
        sheet.show();
    }

    private static void askResolveName(Main app){
        String suffix=status().optString("magicDnsSuffix");
        StationSheet edit=new StationSheet(app,"MagicDNS 解析");
        TextView hint=app.text(suffix.isEmpty()?"输入 tailnet 设备名或完整 MagicDNS 域名。":"输入 tailnet 设备名或完整 MagicDNS 域名，例如 sharkode-pc 或 sharkode-pc."+suffix+"。",13);
        hint.setGravity(Gravity.START);hint.setPadding(app.dp(16),app.dp(4),app.dp(16),app.dp(10));
        edit.body.addView(hint);
        EditText field=app.field(edit.body,"设备名或 MagicDNS 域名",InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_URI);
        field.setSingleLine(true);
        field.setImeOptions(EditorInfo.IME_ACTION_DONE);
        field.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        TextView result=app.text("",14);
        result.setGravity(Gravity.START);result.setPadding(app.dp(16),app.dp(10),app.dp(16),app.dp(10));
        result.setTextIsSelectable(true);result.setVisibility(View.GONE);
        edit.body.addView(result);
        final Runnable submit=()->{
            String name=field.getText().toString().trim();
            if(name.isEmpty()){field.setError("请输入 MagicDNS 名称");return;}
            result.setVisibility(View.VISIBLE);result.setTextColor(0xff171719);result.setText("正在解析 "+name+"…");
            worker.execute(()->{
                String data=null,error="";
                try{data=Peer.resolveTailnetName(name);}catch(Exception e){error=cleanError(e,"解析失败");}
                final String raw=data,failure=error;
                app.main.post(()->{
                    if(!failure.isEmpty()){result.setTextColor(0xffb63c34);result.setText(failure);return;}
                    try{
                        JSONObject obj=new JSONObject(raw);
                        StringBuilder out=new StringBuilder(obj.optString("name",name));
                        JSONArray addrs=obj.optJSONArray("addresses");
                        if(addrs!=null)for(int i=0;i<addrs.length();i++){
                            String ip=addrs.optString(i,"");
                            if(!ip.isEmpty())out.append('\n').append(ip);
                        }
                        result.setTextColor(0xff171719);result.setText(out.toString());
                    }catch(Exception e){result.setTextColor(0xffb63c34);result.setText("解析结果格式错误");}
                });
            });
        };
        edit.done.setText("解析");
        edit.done.setOnClickListener(v->submit.run());
        field.setOnEditorActionListener((v,actionId,event)->{
            if(actionId==EditorInfo.IME_ACTION_DONE){submit.run();return true;}
            return false;
        });
        edit.show();
    }

    private static void deleteTree(File file){
        if(file==null||!file.exists())return;
        File[] children=file.listFiles();
        if(children!=null)for(File child:children)deleteTree(child);
        file.delete();
    }

    private static void openLogin(Main app){
        openLoginUrl(app,status().optString("loginUrl"));
    }

    private static void openLoginUrl(Main app,String url){
        if(url.isEmpty())return;
        try{app.startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse(url)));}
        catch(Exception e){Toast.makeText(app,"未找到浏览器，可复制链接后手动打开",Toast.LENGTH_LONG).show();}
    }

    private static void copyLogin(Main app){
        String url=status().optString("loginUrl");
        if(url.isEmpty())return;
        app.getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("Sharkode",url));
        Toast.makeText(app,"已复制登录链接",Toast.LENGTH_SHORT).show();
    }
}