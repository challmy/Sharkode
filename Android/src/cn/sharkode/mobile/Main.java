package cn.sharkode.mobile;

import android.app.*;
import android.os.*;
import android.graphics.*;
import android.graphics.drawable.GradientDrawable;
import android.view.*;
import android.widget.*;
import android.content.Intent;
import android.speech.RecognizerIntent;
import org.json.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicReference;
import android.util.Base64;

public class Main extends Activity {
    final DesktopSpeaker speaker=new DesktopSpeaker(this);
    final Fullscreen fullscreen=new Fullscreen(this);
    boolean pointerPad,rightDrag,restoreFullscreen;
    boolean alertsAvailable;
    Runnable refreshAlertCheck;
    private final ReleaseReminder releases=new ReleaseReminder(this);
    private int releaseBuild;
    volatile HostClient host=new HostClient(); final DeviceShelf devices=new DeviceShelf();
    final ExecutorService inputLane=Executors.newSingleThreadExecutor(), network=Executors.newSingleThreadExecutor(), video=Executors.newSingleThreadExecutor(task->new Thread(()->{
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_DISPLAY);
        task.run();
    },"Sharkode-video-input"));
    final Handler main=new Handler(Looper.getMainLooper());
    final StreamMeter meter=new StreamMeter();
    final DirectPreview direct=new DirectPreview(meter);
    final AvcViewer avc=new AvcViewer(meter);
    final WindowWave wave=new WindowWave(this); RemoteStage stage; TextView selectedWindow,selectedComputer; LinearLayout root, lower; RemoteViewport display; ImageView still;SurfaceView screenLayer;
    volatile Surface surface; OceanPane ocean;TextView message;
    String lastWindowName="";String target="desktop",computer="连接电脑",email=""; volatile String instance="",frame=""; volatile int generation,w=640,h=480;
    boolean commandCapable,fluidScroll,inputEnabled,paired, keyboard, windowsHost, windowsKeys; volatile boolean paused=true; JSONArray windows=new JSONArray();
    interface Job{JSONObject run() throws Exception;}
    interface Result{void accept(JSONObject result)throws Exception;}
    static JSONObject obj(Object... fields)throws JSONException{JSONObject o=new JSONObject();for(int i=0;i<fields.length;i+=2)o.put((String)fields[i],fields[i+1]);return o;}
    void task(Job job,Result result){network.execute(()->{try{JSONObject response=job.run();main.post(()->{if(isDestroyed())return;try{result.accept(response);}catch(Exception e){note(e.getMessage());}});}catch(Exception e){main.post(()->note(e.getMessage()));}});}
    int dp(float v){return Math.round(getResources().getDisplayMetrics().density*v);}
    GradientDrawable rounded(int color,int radius){GradientDrawable d=new GradientDrawable();d.setColor(color);d.setCornerRadius(dp(radius));return d;}
    private int noticeSerial;
    void temporaryNote(String value){
        note(value);
        int id=noticeSerial;
        TextView current=message;
        current.setClickable(true);
        current.setOnClickListener(v->{if(id==noticeSerial)note("");});
        current.postDelayed(()->{if(message==current&&id==noticeSerial)note("");},4200);
    }
    void note(String value){if(opening!=null&&value!=null&&!value.isEmpty())opening.card.dismiss();noticeSerial++;if(message!=null){message.setOnClickListener(null);message.setClickable(false);message.setText(value);message.setVisibility(value==null || value.isEmpty()?View.GONE:View.VISIBLE);}}
    TextView text(String s,int size){TextView v=new TextView(this);v.setText(s);v.setIncludeFontPadding(false);v.setTextSize(size);v.setTextColor(0xff181818);v.setGravity(17);return v;}
    TextView button(LinearLayout row,String s,Runnable action){TextView b=text(s,16);b.setBackground(rounded(0xffeeede9,20));b.setPadding(dp(7),0,dp(7),0);row.addView(b,new LinearLayout.LayoutParams(-2,dp(42)));b.setOnClickListener(v->action.run());return b;}
    View iconButton(LinearLayout row,String image,String label,Runnable action){
        ImageButton button=new ImageButton(this){
            @Override protected void drawableStateChanged(){
                super.drawableStateChanged();
                if(!isAttachedToWindow())return;
                float size=isPressed()?.85f:1f;
                animate().scaleX(size).scaleY(size).alpha(isPressed()?.58f:1f)
                    .setDuration(isPressed()?65:175).setInterpolator(new android.view.animation.DecelerateInterpolator()).start();
            }
        };
        button.setContentDescription(label);button.setImageResource(drawableId(image));
        button.setBackground(StationSheet.chip(this,0,22));button.setPadding(0,0,0,0);
        button.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
        boolean top=row.getParent()==root;
        row.addView(button,new LinearLayout.LayoutParams(dp(top?38:44),dp(44)));
        button.setOnClickListener(v->{haptic(v,HapticFeedbackConstants.VIRTUAL_KEY);action.run();});return button;
    }
    TextView selector(LinearLayout row,String label,boolean device,Runnable action){
        TextView b=text(label,14);b.setSingleLine(true);b.setEllipsize(android.text.TextUtils.TruncateAt.END);
        b.setTypeface(Typeface.create("sans-serif-medium",0));b.setMaxWidth(getResources().getDisplayMetrics().widthPixels*2/5);
        GradientDrawable shell=rounded(device?0x0d151511:0x00ffffff,22);if(!device)shell.setStroke(dp(.75f),0x30252523);
        b.setBackground(shell);b.setPadding(dp(10),0,dp(9),0);
        b.setCompoundDrawablesRelativeWithIntrinsicBounds(drawableId(device?"laptop":"monitor"),0,drawableId(device?"down":"select"),0);
        b.setCompoundDrawablePadding(dp(5));row.addView(b,new LinearLayout.LayoutParams(-2,dp(34)));b.setOnClickListener(v->action.run());return b;
    }
    int drawableId(String name){return getResources().getIdentifier(name,"drawable",getPackageName());}
    LinearLayout column(){LinearLayout l=new LinearLayout(this);l.setOrientation(1);return l;}
    LinearLayout row(LinearLayout parent){LinearLayout l=new LinearLayout(this);l.setGravity(Gravity.CENTER_VERTICAL);parent.addView(l);return l;}
    void fill(LinearLayout row){row.addView(new View(this),new LinearLayout.LayoutParams(0,1,1));}
    private final PreviewRoute<android.net.Network> route=new PreviewRoute<>();
    private PreviewRequest currentPreview=new PreviewRequest();
    private int retainedEpoch=-1;
    volatile long routeRevision;
    private long networkChangedAt;
    private final Runnable resumeRoute=()->{
        if(paused||isDestroyed()||video.isShutdown()||!watching()){route.settle();return;}
        if(route.offline()){
            if(retainedEpoch==generation)disconnectRoute();
            return;
        }
        if(!route.settle())return;
        if(retainedEpoch!=generation||!direct.canHandover(host)){start();return;}
        long changed=networkChangedAt, revision=routeRevision;
        int epoch=generation;
        HostClient destination=host;
        video.execute(()->{
            if(revision==routeRevision&&epoch==generation&&!paused&&host==destination)direct.pathChanged(this,destination,changed);
        });
    };
    private final android.net.ConnectivityManager.NetworkCallback routeChange=new android.net.ConnectivityManager.NetworkCallback(){
        @Override public void onLinkPropertiesChanged(android.net.Network n,android.net.LinkProperties properties){
            java.util.TreeSet<String> keys=new java.util.TreeSet<>();
            for(android.net.LinkAddress link:properties.getLinkAddresses()){
                java.net.InetAddress ip=link.getAddress();
                if(ip.isLoopbackAddress()||ip.isLinkLocalAddress()||ip.isAnyLocalAddress())continue;
                byte[] raw=ip.getAddress();
                // Ignore rotating IPv6 privacy identifiers on the same /64.
                keys.add(java.util.Arrays.toString(raw.length==16?java.util.Arrays.copyOf(raw,8):raw));
            }
            if(!keys.isEmpty()&&route.addresses(n,properties.getInterfaceName()+keys.toString())){
                if(!paused&&watching()&&!direct.canHandover(host)&&!video.isShutdown()){
                    route.settle();
                    int epoch=generation;
                    video.execute(()->{if(epoch==generation)direct.refreshDiscovery();});
                }else routeChanged();
            }
        }
        @Override public void onLost(android.net.Network n){if(route.lost(n))routeChanged();}
        @Override public void onAvailable(android.net.Network n){if(route.available(n))routeChanged();}
    };
    private void routeChanged(){
        routeRevision++;
        if(isDestroyed()||video.isShutdown())return;
        main.removeCallbacks(resumeRoute);
        retainedEpoch=-1;
        if(paused){route.settle();video.execute(direct::close);return;}
        if(watching()&&direct.canHandover(host)){
            retainedEpoch=generation;
            networkChangedAt=SystemClock.elapsedRealtime();
            if(!route.offline())direct.recheckNetwork(host);
            // onLost(old) often precedes onAvailable(new) by just a few ms.
            // Do not black out the last valid picture in between callbacks.
            main.postDelayed(resumeRoute,route.offline()?500:1250);
            return;
        }
        if(!route.offline())main.postDelayed(resumeRoute,350);
        if(!paused&&watching())disconnectRoute();
    }
    private void disconnectRoute(){
        retainedEpoch=-1;
        dismissConnectionSheet();
        invalidatePreview();
        frame="";inputEnabled=false;
        releaseCommand();wave.clear();
        video.execute(()->{avc.close();direct.close();});
        showRouteStatus();
    }
    private void showRouteStatus(){
        note(route.offline()?"网络已断开，恢复后自动重连":"网络切换中…");
    }
    volatile OpeningTrace opening;
    private boolean resuming;
    private Runnable startOnSurface;
    volatile RelayIdle relayIdle=new RelayIdle(SystemClock.elapsedRealtime());
    private Runnable wakeRelay;
    private AlertDialog idlePrompt;
    @Override public void onUserInteraction(){
        super.onUserInteraction();
        if(paused||!watching())return;
        if(relayIdle.touch(SystemClock.elapsedRealtime())){
            HostClient destination=host;
            String device=destination.deviceId();
            CompletableFuture.runAsync(()->{
                if(!device.equals(destination.deviceId()))return;
                try{destination.post("routes/"+device+"/"+UUID.randomUUID()+"/interaction",new JSONObject());}
                catch(Exception ignored){}
            });
        }
        if(wakeRelay!=null){main.removeCallbacks(wakeRelay);wakeRelay.run();}
    }
    private void idleWait(int epoch,Runnable fetch,int delay){
        if(epoch!=generation||paused)return;
        if(!relayIdle.slow(SystemClock.elapsedRealtime())){fetch.run();return;}
        if(delay<0){
            releaseCommand();controls.clear();frame="";inputEnabled=false;
            idlePrompt=new AlertDialog.Builder(this).setTitle("中转画面已暂停")
                .setMessage("已连续 15 分钟没有操作。任务提醒设置保持不变。")
                .setPositiveButton("恢复画面",(dialog,which)->{if(epoch==generation&&!paused)start();})
                .setNegativeButton("返回主页",(dialog,which)->{if(epoch==generation)chooseWindow("");})
                .setCancelable(false).show();
            return;
        }
        wakeRelay=()->{wakeRelay=null;if(epoch==generation&&!paused)fetch.run();};
        main.postDelayed(wakeRelay,delay);
    }
    private void invalidatePreview(){
        if(idlePrompt!=null){idlePrompt.dismiss();idlePrompt=null;}
        if(wakeRelay!=null){main.removeCallbacks(wakeRelay);wakeRelay=null;}
        relayIdle=new RelayIdle(SystemClock.elapsedRealtime());
        startOnSurface=null;
        OpeningTrace trace=opening;opening=null;meter.presentation=null;
        if(trace!=null){trace.card.dismiss();trace.finish();}
        sky.pause();generation++;
        currentPreview.cancel();
        controls.clear();pendingTextEpoch=-1;
    }
    private boolean observingNetwork;
    @Override public void onBackPressed(){if(!fullscreen.back())super.onBackPressed();}
    @Override protected void onSaveInstanceState(Bundle out){
        super.onSaveInstanceState(out);
        if(fullscreen.active())out.putBoolean("restoreFullscreen",true);
    }
    public void onCreate(Bundle state){super.onCreate(state);
        if(!PrivacyEntry.agreed(this)){
            startActivity(new Intent(this,PrivacyEntry.class));
            finish();
            return;
        }
        restoreFullscreen=state!=null&&state.getBoolean("restoreFullscreen");
        try{
            android.content.pm.PackageInfo info=getPackageManager().getPackageInfo(getPackageName(),0);
            releaseBuild=info.versionCode;
            ExitReport.install(this,info.versionName);
            HostClient.routeClient="Android/"+info.versionName+"/"+info.versionCode;
        }catch(android.content.pm.PackageManager.NameNotFoundException ignored){}
        try{
            android.net.ConnectivityManager cm=getSystemService(android.net.ConnectivityManager.class);
            cm.registerDefaultNetworkCallback(routeChange,main);observingNetwork=true;
            route.initialize(cm.getActiveNetwork());
        }
        catch(RuntimeException ignored){}
        FriendPage.start(this);
        boolean intro=state==null&&android.animation.ValueAnimator.areAnimatorsEnabled()&&getIntent().getData()==null&&android.content.Intent.ACTION_MAIN.equals(getIntent().getAction());
        if(Build.VERSION.SDK_INT>=31&&intro)getSplashScreen().setOnExitAnimationListener(view->{
            view.remove();
            BrandArrival.show(this);
        });
        try{JSONObject saved=Session.read(this);if(saved!=null){host.restore(saved);devices.restore(saved);email=saved.getString("email");lastWindowName=saved.optString("windowName");windowsHost=saved.optBoolean("windowsHost");computer=saved.optString("computer");target=saved.optString("target","desktop");paired=!saved.optString("device").isEmpty();}}catch(Exception ignored){}layout();notificationRoute(getIntent());if(intro&&Build.VERSION.SDK_INT<31)BrandArrival.show(this);}
    @Override public void onWindowFocusChanged(boolean focused){
        super.onWindowFocusChanged(focused);
        if(!focused)sky.stop();
        if(focused&&!email.isEmpty())requestAlertsOnce();
        if(focused&&Build.VERSION.SDK_INT>=30){
            WindowInsetsController controller=getWindow().getInsetsController();
            int appearance=WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS|WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
            if(controller!=null)controller.setSystemBarsAppearance(appearance,appearance);
        }
    }
    private StationSheet connectionSheet;
    private void dismissConnectionSheet(){
        if(connectionSheet!=null){connectionSheet.dismiss();connectionSheet=null;}
    }
    LinearLayout coreHeader;
    CanvasDialog canvas;
    String canvasTarget="";
    boolean canvasArrival;
    void openCanvas(){
        if(!paired||canvas!=null)return;
        pauseRemote();
        getPreferences(0).edit().putBoolean("canvas",true).apply();
        canvas=new CanvasDialog(this,canvasTarget,canvasArrival);canvasArrival=false;canvasTarget="";
        canvas.show();
    }
    void layout(){if(canvas!=null){canvas.dismiss();canvas=null;}speaker.stop();sky.reset();fullscreen.exit();dismissConnectionSheet();releaseCommand();invalidatePreview();
        Window window=getWindow();
        if(Build.VERSION.SDK_INT>=30)window.setDecorFitsSystemWindows(false);
        window.setNavigationBarDividerColor(Color.TRANSPARENT);window.setStatusBarColor(Color.TRANSPARENT);window.setNavigationBarColor(Color.TRANSPARENT);
        if(Build.VERSION.SDK_INT>=29){window.setNavigationBarContrastEnforced(false);window.setStatusBarContrastEnforced(false);}
        window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE|View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN|
            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION|View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR|View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
        root=column();root.setClipToPadding(false);root.setClipChildren(false);root.setBackgroundColor(0xfff8f7f3);
        root.setOnApplyWindowInsetsListener((v,i)->{
            int left=i.getSystemWindowInsetLeft(),top=i.getSystemWindowInsetTop(),right=i.getSystemWindowInsetRight(),bottom=i.getSystemWindowInsetBottom();
            if(Build.VERSION.SDK_INT>=30){
                Insets safe=i.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout()|(stage!=null&&stage.editing()?WindowInsets.Type.ime():0));
                left=safe.left;top=safe.top;right=safe.right;bottom=safe.bottom;
            }else if(i.getDisplayCutout()!=null){
                DisplayCutout cut=i.getDisplayCutout();left=Math.max(left,cut.getSafeInsetLeft());top=Math.max(top,cut.getSafeInsetTop());
                right=Math.max(right,cut.getSafeInsetRight());bottom=Math.max(bottom,cut.getSafeInsetBottom());
            }
            if(v==root && stage!=null && stage.editing()){
                int bar=Build.VERSION.SDK_INT>=30?i.getInsets(WindowInsets.Type.systemBars()).bottom:i.getStableInsetBottom();
                stage.keyboardInset(Math.max(0,bottom-bar),false);
                bottom=bar;
            }
            if(fullscreen.active()){
                if(Build.VERSION.SDK_INT>=30){
                    Insets cut=i.getInsets(WindowInsets.Type.displayCutout());
                    v.setPadding(cut.left,cut.top,cut.right,cut.bottom);
                }else v.setPadding(left,top,right,bottom);
            }else v.setPadding(dp(12)+left,top,dp(12)+right,bottom);
            return i;
        });
        setContentView(root);root.requestApplyInsets();
        LinearLayout bar=row(root);coreHeader=bar;bar.setMinimumHeight(dp(44));int headerInset=dp(email.isEmpty()?12:8);bar.setPadding(headerInset,0,dp(4),0);brand(bar,"brand_fin",29,29);bar.addView(new View(this),dp(6),1);brand(bar,"wordmark.png",email.isEmpty()?106:Math.min(106,Math.max(65,getResources().getConfiguration().screenWidthDp-247)),25);fill(bar);
        if(!email.isEmpty()){if(watching())iconButton(bar,"keys","切换虚拟键盘和触摸板",()->{sky.stop();voiceDock.cancelRecording();stage.switchMode();});iconButton(bar,"history","发送记录",()->SentHistory.show(this));iconButton(bar,"scan","扫描配对二维码",this::scanPair);iconButton(bar,"gear","设置",this::settings);}
        if(!email.isEmpty())root.post(this::requestAlertsOnce);
        message=text("",14);message.setVisibility(View.GONE);message.setTextColor(-1);message.setBackground(rounded(0xec171718,19));
        message.setPadding(dp(16),dp(10),dp(16),dp(10));message.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        if(!email.isEmpty()){
            LinearLayout pick=row(root);pick.setPadding(dp(8),dp(12),dp(8),dp(11));
            selectedWindow=selector(pick,targetName(),false,this::list);selectedWindow.setVisibility(paired?View.VISIBLE:View.GONE);
            windowIcon();fill(pick);selectedComputer=selector(pick,paired?devices.displayName(host.deviceId(),computer):"我的电脑",true,()->devices.show(this));
        }
        surface=null;still=new ImageView(this);screenLayer=new SurfaceView(this);
        display=new RemoteViewport(this,screenLayer,still);if(!watching())display.setVisibility(View.GONE);
        SurfaceView layer=screenLayer;
        layer.getHolder().addCallback(new SurfaceHolder.Callback(){
            public void surfaceCreated(SurfaceHolder holder){
                if(screenLayer==layer){
                    surface=holder.getSurface();
                    if(Build.VERSION.SDK_INT>=30)try{
                        Display display=layer.getDisplay();
                        float hz=60f;
                        if(display!=null){
                            Display.Mode current=display.getMode();
                            for(Display.Mode mode:display.getSupportedModes())
                                if(mode.getPhysicalWidth()==current.getPhysicalWidth()&&mode.getPhysicalHeight()==current.getPhysicalHeight()&&mode.getRefreshRate()<=120.5f)
                                    hz=Math.max(hz,mode.getRefreshRate());
                        }
                        meter.requestedHz=Math.round(hz);
                        surface.setFrameRate(hz,Surface.FRAME_RATE_COMPATIBILITY_DEFAULT);
                    }catch(IllegalArgumentException|IllegalStateException ignored){}
                    if(startOnSurface!=null){
                        Runnable begin=startOnSurface;
                        startOnSurface=null;
                        begin.run();
                    }
                }
            }
            public void surfaceChanged(SurfaceHolder holder,int format,int width,int height){}
            public void surfaceDestroyed(SurfaceHolder holder){
                if(surface!=holder.getSurface())return;
                surface=null;
                // The holder owns its Surface. Never release a replacement from this callback.
                // onPause already queued the hold on the same worker. Losing
                // the Surface releases its codec, not a parked transport.
                if(!video.isShutdown())video.execute(()->{
                    avc.close();
                    if(!direct.parked())direct.close();
                });
            }
        });
        ocean=new OceanPane(this);ocean.prioritizeVideo(watching()&&"responsive".equals(getPreferences(0).getString("remoteVideoQuality","auto")));ocean.setVisibility(getPreferences(0).getBoolean("swimming",true)?View.VISIBLE:View.INVISIBLE);
        lower=column();stage=new RemoteStage(this,display,ocean,lower);root.addView(stage,new LinearLayout.LayoutParams(-1,0,1));dock();if(Build.VERSION.SDK_INT>=30)stage.followKeyboard(root);
        if(paired){
            for(int i=0;i<3;i++){View mark=bar.getChildAt(i);mark.setOnClickListener(v->{canvasArrival=true;openCanvas();});mark.setContentDescription("切换到 Canvas");}
            if(getPreferences(0).getBoolean("canvas",false))openCanvas();else{
                if(!getPreferences(0).getBoolean("canvasTip",false)){
                    getPreferences(0).edit().putBoolean("canvasTip",true).apply();
                    Toast.makeText(this,"轻点左上角标志切换 Canvas 系统",Toast.LENGTH_LONG).show();
                }
                start();
            }
        }
    }
    void settings(){
        StationSheet sheet=new StationSheet(this,"设置");sheet.navigationPage("设置");
        LinearLayout profile=sheet.group();
        settingsIcon(sheet.action(profile,"Pro 会员",0xff161616,()->MembershipCard.open(this)),"card");
        FriendPage.install(this,sheet,profile);
        LinearLayout bannerTop=SettingsBanner.slot(sheet);
        LinearLayout categories=sheet.group();
        settingsIcon(sheet.action(categories,"用户偏好",0xff171719,this::userPreferences),"gear");
        settingsIcon(sheet.action(categories,"连接与画质",0xff171719,this::connectionPreferences),"network");
        settingsIcon(sheet.action(categories,"通知与语音",0xff171719,this::noticePreferences),"voice_wave");
        LinearLayout bannerBottom=SettingsBanner.slot(sheet);
        LinearLayout legal=sheet.group();
        settingsIcon(sheet.action(legal,"隐私政策",0xff171719,()->PrivacyEntry.policy(this)),"privacy");
        settingsIcon(sheet.action(legal,"QQ 即时客服",0xff171719,()->PrivacyEntry.support(this)),"support");
        settingsIcon(sheet.action(legal,"支持与联系",0xff171719,()->visit("support")),"support");
        String versionName="";
        try{versionName=getPackageManager().getPackageInfo(getPackageName(),0).versionName;}catch(android.content.pm.PackageManager.NameNotFoundException ignored){}
        LinearLayout about=sheet.group();TextView version=text("当前版本     "+versionName,16);version.setPadding(dp(16),dp(14),dp(16),dp(14));version.setGravity(Gravity.START);about.addView(version);
        sheet.action(about,"检查更新",0xff1476d9,releases::manualCheck);
        sheet.action(about,"提交反馈",0xff1476d9,feedback::open);
        LinearLayout accounts=sheet.group();TextView account=text(email,16);account.setPadding(dp(16),0,dp(16),0);account.setGravity(Gravity.START|Gravity.CENTER_VERTICAL);accounts.addView(account,-1,dp(48));settingsIcon(account,"new_account");
        sheet.action(accounts,"撤回隐私同意",0xff171719,()->PrivacyEntry.withdraw(this));
        sheet.action(accounts,"退出登录",0xffb63c34,()->StationSheet.confirm(this,"退出当前账号？",null,"退出登录",true,()->{
            sheet.dismiss();VivoRoute.disconnect(this);stopService(new Intent(this,TaskAlerts.class));getSystemService(NotificationManager.class).cancelAll();
            getSharedPreferences("sharkode",0).edit().clear().commit();recreate();
        },null));
        TextView filing=text("Community",11);filing.setTextColor(0xff777772);filing.setPadding(0,dp(18),0,dp(12));sheet.body.addView(filing);
        SettingsBanner.load(this,sheet,bannerTop,bannerBottom);
        sheet.show();
    }
    void refreshDirectAddress(){
        video.execute(direct::close);
        if(watching())start();
    }
    private void connectionPreferences(){
        StationSheet sheet=new StationSheet(this,"连接与画质");
        sheet.navigationPage("连接与画质");
        LinearLayout content=sheet.group();
        TextView connection=sheet.action(content,"连接方式    "+ConnectionPreference.selected(this).title,0xff171719,()->{});
        settingsIcon(connection,"network");
        connection.setOnClickListener(v->chooseConnection(connection));
        settingsIcon(sheet.action(content,"高级直连设置",0xff171719,()->DirectAddressSettings.show(this)),"network");
        settingsIcon(sheet.action(content,"私有中转",0xff171719,()->PrivateRelaySettings.show(this,"")),"network");
        TextView background=sheet.action(content,"后台断开时间    "+BackgroundConnection.selected(getPreferences(0)).title,0xff171719,()->{});
        settingsIcon(background,"history");
        background.setOnClickListener(v->{
            StationSheet picker=new StationSheet(this,"后台断开时间");
            LinearLayout group=picker.group();
            BackgroundConnection current=BackgroundConnection.selected(getPreferences(0));
            for(BackgroundConnection option:BackgroundConnection.values()){
                picker.action(group,option.title+(current==option?"    ✓":""),Color.BLACK,()->{
                    getPreferences(0).edit().putInt(BackgroundConnection.KEY,option.seconds).apply();
                    background.setText("后台断开时间    "+option.title);
                    picker.dismiss();
                });
            }
            picker.show();
        });
        TextView quality=sheet.action(content,"画质偏好",0xff171719,()->{});
        int initial=Math.max(0,Arrays.asList(qualities).indexOf(getPreferences(0).getString("remoteVideoQuality","auto")));
        settingsIcon(quality,"monitor");quality.setText("画质偏好    "+qualityLabels[initial]);
        quality.setOnClickListener(v->showQuality(quality));
        sheet.show();
    }
    private static final String[] qualities={"auto","responsive","smooth","hd","original"};
    private static final String[] qualityLabels={"自动","帧率优先","流畅","高清","原画"};
    String activeQuality(){
        int i=Arrays.asList(qualities).indexOf(getPreferences(0).getString("remoteVideoQuality","auto"));
        return qualityLabels[Math.max(i,0)];
    }
    void showQuality(TextView quality){
        StationSheet picker=new StationSheet(this,"画质偏好");
        LinearLayout group=picker.group();
        String current=getPreferences(0).getString("remoteVideoQuality","auto");
        for(int i=0;i<qualityLabels.length;i++){
            final int index=i;
            picker.action(group,qualityLabels[i]+(current.equals(qualities[i])?"    ✓":""),Color.BLACK,()->{
                picker.dismiss();
                if(current.equals(qualities[index]))return;
                getPreferences(0).edit().putString("remoteVideoQuality",qualities[index]).apply();
                if(quality!=null)quality.setText("画质偏好    "+qualityLabels[index]);
                ocean.prioritizeVideo(watching()&&"responsive".equals(qualities[index]));
                if(paired)start();
            });
        }
        TextView hint=text("帧率优先会在查看电脑时暂停鲨鱼动画，优先保证画面跟手。原画最长边 4096 像素。实际帧率受电脑采集、网络和手机解码能力影响。",13);
        hint.setPadding(dp(16),dp(12),dp(16),dp(16));picker.body.addView(hint);
        picker.show();
    }
    private void userPreferences(){
        StationSheet sheet=new StationSheet(this,"用户偏好");
        sheet.navigationPage("用户偏好");
        LinearLayout content=sheet.group();
        Switch landscape=sheet.toggle(content,"全屏自动横屏",getPreferences(0).getBoolean("fullscreenLandscape",true));
        settingsIcon(landscape,"monitor");
        landscape.setOnCheckedChangeListener((v,on)->getPreferences(0).edit().putBoolean("fullscreenLandscape",on).apply());
        Switch lens=sheet.toggle(content,"长按局部放大",getPreferences(0).getBoolean("loupe",false));
        settingsIcon(lens,"monitor");
        lens.setOnCheckedChangeListener((v,on)->getPreferences(0).edit().putBoolean("loupe",on).apply());
        Switch sharks=sheet.toggle(content,"鲨鱼动画",getPreferences(0).getBoolean("swimming",true));
        sharks.setOnCheckedChangeListener((v,on)->{getPreferences(0).edit().putBoolean("swimming",on).apply();if(ocean!=null){ocean.setVisibility(on?View.VISIBLE:View.INVISIBLE);if(on)ocean.onResume();else ocean.onPause();}});
        TextView sensitivity=sheet.action(content,"触摸板灵敏度",0xff171719,()->{});
        sensitivity.setOnClickListener(v->showSensitivity(sensitivity));sensitivity.setText("触摸板灵敏度    "+getPreferences(0).getInt("pointerGain",55)+"%");
        settingsIcon(sensitivity,"hand");settingsIcon(sharks,"brand_fin");
        content=sheet.group();
        String[] effects={"冷白字符","琥珀光点","经典语音球"};
        TextView effect=sheet.action(content,"语音动效",0xff171719,()->{});
        settingsIcon(effect,"voice_wave");
        effect.setText("语音动效    "+effects[getPreferences(0).getInt("voiceEffect",0)]);
        effect.setOnClickListener(v->{
            StationSheet picker=new StationSheet(this,"语音动效");
            LinearLayout group=picker.group();
            for(int i=0;i<effects.length;i++){
                final int n=i;
                picker.action(group,effects[i]+(getPreferences(0).getInt("voiceEffect",0)==i?"    ✓":""),Color.BLACK,()->{
                    getPreferences(0).edit().putInt("voiceEffect",n).apply();
                    effect.setText("语音动效    "+effects[n]);
                    picker.dismiss();dock();fullscreen.updateControls();
                });
            }
            picker.show();
        });
        Switch glow=sheet.toggle(content,"录音光晕",getPreferences(0).getBoolean("voiceLight",true));glow.setOnCheckedChangeListener((v,on)->getPreferences(0).edit().putBoolean("voiceLight",on).apply());
        Switch ripple=sheet.toggle(content,"全屏光波",getPreferences(0).getBoolean("windowWave",true));
        settingsIcon(glow,"voice_wave");settingsIcon(ripple,"water_lines");
        ripple.setOnCheckedChangeListener((v,on)->getPreferences(0).edit().putBoolean("windowWave",on).apply());
        Switch send=sheet.toggle(content,"发送动效",getPreferences(0).getBoolean("sendMotion",true));settingsIcon(send,"send");
        send.setOnCheckedChangeListener((v,on)->getPreferences(0).edit().putBoolean("sendMotion",on).apply());
        Switch touch=sheet.toggle(content,"触感反馈",getPreferences(0).getBoolean("stationHaptics",true));settingsIcon(touch,"hand");
        touch.setOnCheckedChangeListener((v,on)->getPreferences(0).edit().putBoolean("stationHaptics",on).apply());
        sheet.show();
    }
    private void noticePreferences(){
        StationSheet sheet=new StationSheet(this,"通知与语音");
        sheet.navigationPage("通知与语音");
        LinearLayout content=sheet.group();
        Switch voiceToggle=sheet.toggle(content,"AI 语音转文字",getPreferences(0).getBoolean("voiceConsent",false));
        settingsIcon(voiceToggle,"voice_wave");
        voiceToggle.setOnCheckedChangeListener((v,on)->{
            if(!on){getPreferences(0).edit().putBoolean("voiceConsent",false).apply();return;}
            StationSheet.confirm(this,"AI 语音转文字","按住说话时，录音将通过 Sharkode 发送至阿里云实时转写。","允许",false,
                ()->getPreferences(0).edit().putBoolean("voiceConsent",true).apply(),()->voiceToggle.setChecked(false));
        });
        sheet.action(sheet.group(),"锁屏与任务提醒",0xff171719,()->AlertCheck.show(this));
        sheet.show();
    }
    private void visit(String page){startActivity(new Intent(Intent.ACTION_VIEW,android.net.Uri.parse("https://gateway.example.invalid/"+page+"/")));}
    void haptic(View v,int kind){if(getPreferences(0).getBoolean("stationHaptics",true))v.performHapticFeedback(kind);}
    private void chooseConnection(TextView row){
        StationSheet picker=new StationSheet(this,"连接方式");
        LinearLayout group=picker.group();
        ConnectionPreference current=ConnectionPreference.selected(this);
        for(ConnectionPreference option:ConnectionPreference.values()){
            picker.action(group,option.title+(current==option?"    ✓":""),Color.BLACK,()->{
                picker.dismiss();
                if(current==option)return;
                getPreferences(0).edit().putString(ConnectionPreference.KEY,option.value).apply();
                row.setText("连接方式    "+option.title);
                // Close on the video worker before start queues the next offer.
                video.execute(direct::close);
                if(watching())start();
            });
        }
        TextView hint=text("全自动会根据延迟和稳定性选择线路。手机和电脑均更新后，连接中也能自动切换。\n\n选择 Tailscale 优先时，请在手机和电脑上开启 Tailscale，并确保两端可以互访。首选线路不可用时会自动尝试其他方式。",13);
        hint.setPadding(dp(16),dp(12),dp(16),dp(16));
        picker.body.addView(hint);
        picker.show();
    }
    private void settingsIcon(TextView row,String name){rowIcon(row,name,0xff343436);}
    void rowIcon(TextView row,String name,int color){
        android.graphics.drawable.Drawable icon=getDrawable(drawableId(name)).mutate();icon.setTint(color);
        icon.setBounds(0,0,dp(21),dp(21));row.setCompoundDrawablesRelative(icon,null,null,null);row.setCompoundDrawablePadding(dp(12));
    }
    private void showSensitivity(TextView summary){
        StationSheet sheet=new StationSheet(this,"触摸板灵敏度");
        LinearLayout group=sheet.group();group.setPadding(dp(14),dp(14),dp(14),dp(16));int gain=getPreferences(0).getInt("pointerGain",55);
        TextView label=text(gain+"%",18);group.addView(label);
        SeekBar bar=new SeekBar(this);bar.setMax(125);bar.setProgress(gain-25);bar.setProgressTintList(android.content.res.ColorStateList.valueOf(0xff181818));
        bar.setThumbTintList(android.content.res.ColorStateList.valueOf(0xff6a6a6b));group.addView(bar,-1,dp(48));
        bar.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener(){
            public void onProgressChanged(SeekBar s,int value,boolean user){
                if(!user)return;int gain=value+25;label.setText(gain+"%");summary.setText("触摸板灵敏度    "+gain+"%");
                getPreferences(0).edit().putInt("pointerGain",gain).apply();
            }
            public void onStartTrackingTouch(SeekBar s){}public void onStopTrackingTouch(SeekBar s){}
        });sheet.show();
    }
    void brand(LinearLayout bar,String asset,int width,int height){
        ImageView image=new ImageView(this);
        if(asset.equals("brand_fin"))image.setImageResource(drawableId("brand_fin"));else try(java.io.InputStream in=getAssets().open(asset)){image.setImageBitmap(BitmapFactory.decodeStream(in));}catch(java.io.IOException ignored){}
        image.setScaleType(ImageView.ScaleType.FIT_CENTER);
        bar.addView(image,new LinearLayout.LayoutParams(dp(width),dp(height)));
    }
    boolean save(){try{JSONObject state=host.session(email,computer,target).put("windowName",targetName()).put("windowsHost",windowsHost);devices.remember(state);Session.save(this,state.put("computers",devices.all()));return true;}catch(Exception e){note("无法保存本机登录状态");return false;}}
    boolean watching(){return paired&&!target.isEmpty();}
    String targetName(){if(target.isEmpty())return "选择窗口";for(int i=0;i<windows.length();i++){JSONObject o=windows.optJSONObject(i);if(target.equals(o.optString("id")))return o.optString("app");}return target.equals("desktop")?"整块主屏幕":lastWindowName.isEmpty()?"工作窗口":lastWindowName;}
    void dock(){stage.balloon(null);lower.removeAllViews();if(email.isEmpty()){AccountEntry.mount(this,lower);return;}
        if(!paired){
            lower.setPadding(dp(16),0,dp(16),dp(24));
            TextView title=text("连接你的电脑",34);title.setGravity(Gravity.START);title.setTypeface(Typeface.create("sans-serif-medium",0));lower.addView(title);
            TextView hint=text("选择账号中的电脑，或扫码添加新电脑。",17);hint.setGravity(Gravity.START);hint.setTextColor(0xff686866);hint.setPadding(0,dp(12),0,dp(16));lower.addView(hint);
            TextView scan=button(lower,"选择电脑",this::pair);scan.setTextColor(-1);scan.setBackground(StationSheet.chip(this,0xff1b1b1b,25));scan.setLayoutParams(new LinearLayout.LayoutParams(dp(128),dp(50)));return;
        }
        lower.setPadding(0,0,0,0);if(!watching())return;voiceDock.restore();
        if(!keyboard){if(sky.enabled)sky.mount(lower);else voiceDock.mount(lower);return;}
        lower.addView(new InputDeck(this,windowsHost,this::gesture),new LinearLayout.LayoutParams(-1,0,1));
    }
    void manualInput(){stage.editOnPhone();}
    void windowIcon(){
        android.graphics.drawable.Drawable icon=getDrawable(drawableId("monitor"));
        for(int i=0;i<windows.length();i++){
            JSONObject item=windows.optJSONObject(i);if(item==null||!target.equals(item.optString("id"))||item.optString("icon").isEmpty())continue;
            try{byte[] data=Base64.decode(item.getString("icon"),0);Bitmap b=BitmapFactory.decodeByteArray(data,0,data.length);if(b!=null)icon=new android.graphics.drawable.BitmapDrawable(getResources(),b);}catch(Exception ignored){}
            break;
        }
        icon.setBounds(0,0,dp(20),dp(20));selectedWindow.setCompoundDrawablesRelative(icon,null,selectedWindow.getCompoundDrawablesRelative()[2],null);
    }
    void mini(TextView b){b.setTextSize(12);b.setPadding(dp(9),0,dp(9),0);b.setLayoutParams(new LinearLayout.LayoutParams(-2,dp(26)));b.setBackground(StationSheet.chip(this,0x10181818,18));}
    EditText field(LinearLayout l,String hint,int type){EditText t=new EditText(this);
        t.setSingleLine((type&android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE)==0);t.setInputType(type);t.setTextSize(16);t.setHint(hint);
        t.setTextColor(0xff171719);t.setHintTextColor(0xff797980);t.setMinHeight(dp(49));t.setBackground(rounded(0xf7ffffff,14));
        t.setPadding(dp(15),dp(10),dp(15),dp(10));LinearLayout.LayoutParams lp=new LinearLayout.LayoutParams(-1,-2);
        lp.bottomMargin=dp(8);l.addView(t,lp);return t;}
    final VoiceDock voiceDock=new VoiceDock(this);
    final SkyTalk sky=new SkyTalk(this);
    boolean allowVoice(){
        if(getPreferences(0).getBoolean("voiceConsent",false))return microphone();
        StationSheet.confirm(this,"开启 AI 语音转文字？","按住说话时，音频将发送至 Sharkode 的阿里云实时识别服务。转写后可编辑并确认发送。","开启",false,
            ()->{getPreferences(0).edit().putBoolean("voiceConsent",true).apply();microphone();},null);
        return false;
    }
    boolean microphone(){if(checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)==android.content.pm.PackageManager.PERMISSION_GRANTED)return true;requestPermissions(new String[]{android.Manifest.permission.RECORD_AUDIO},8);return false;}
    Bitmap friendPoster;
    protected void onActivityResult(int request,int result,Intent data){super.onActivityResult(request,result,data);
        if(request==CanvasDialog.EXPORT){if(canvas!=null)canvas.exported(result==RESULT_OK?data:null);return;}
        if(request==CanvasFiles.PICK){if(canvas!=null)canvas.files.picked(result==RESULT_OK?data:null);return;}
        if(request==71){
            Bitmap poster=friendPoster;friendPoster=null;
            if(result==RESULT_OK&&poster!=null&&data!=null&&data.getData()!=null)network.execute(()->{
                try(java.io.OutputStream out=getContentResolver().openOutputStream(data.getData())){
                    if(!poster.compress(Bitmap.CompressFormat.PNG,100,out))throw new java.io.IOException();
                    main.post(()->note("邀请海报已保存"));
                }catch(Exception e){main.post(()->note("海报保存失败，请重试"));}
            });
            return;
        }
        if(request==7 && result==RESULT_OK)feedback.picked(data);
        if(request==85&&result==RESULT_OK&&data!=null){
            String raw=data.getStringExtra("pair");
            if(raw!=null&&raw.startsWith("sharkode-relay:"))PrivateRelaySettings.show(this,raw.substring("sharkode-relay:".length()));
            return;
        }
        if(request==5 && result==RESULT_OK && data!=null && data.hasExtra("pair"))connectPair(data.getStringExtra("pair"));
        if(request==4)attachments.picked(result==RESULT_OK&&data!=null?data.getData():null);
    }
    final Feedback feedback=new Feedback(this);
    final Attachments attachments=new Attachments(this);
    final PrivacyScreen privacyScreen=new PrivacyScreen(this);
    Runnable refreshMembership;
    AlipayCheckout checkout;
    static boolean isDisplay(String id){return "desktop".equals(id)||id.startsWith("$display-");}
    private boolean checkingFiles;
    void files(){
        if(frame.isEmpty()){attachments.open();return;}
        if(checkingFiles)return;
        checkingFiles=true;
        HostClient current=host;String window=target;
        network.execute(()->{
            try{
                JSONObject policy=current.post("commerce/status",obj());
                main.post(()->{
                    checkingFiles=false;
                    if(isDestroyed()||paused||host!=current||!target.equals(window))return;
                    if(ProBenefits.restricted(policy,"FileUploadProOnly"))ProBenefits.show(this,policy);
                    else { attachments.remaining=policy.optInt("FileUploadRemaining",-1);attachments.open(); }
                });
            }catch(Exception ex){main.post(()->{checkingFiles=false;if(!isDestroyed()&&host==current)note(ex.getMessage());});}
        });
    }
    void pair(){
        StationSheet sheet=new StationSheet(this,"选择电脑");
        devices.directory(this,sheet);
        TextView hint=text("添加新电脑时，请在电脑端打开「绑定设备」。",15);
        hint.setTextColor(0xff4d4d50);hint.setPadding(dp(8),dp(16),dp(8),dp(16));sheet.group().addView(hint,-1,-2);
        TextView scan=button(sheet.body,"扫描二维码",()->{sheet.dismiss();scanPair();});
        scan.setBackground(StationSheet.chip(this,0xff191919,26));scan.setTextColor(-1);
        scan.setLayoutParams(new LinearLayout.LayoutParams(-1,dp(52)));
        sheet.body.addView(new View(this),1,dp(14));
        rowIcon(sheet.action(sheet.group(),"粘贴配对链接",0xff242425,()->{
            sheet.dismiss();
            manualPair();
        }),"laptop",0xff303030);
        sheet.show();
    }
    void manualPair(){
            StationSheet manual=new StationSheet(this,"配对链接");
            EditText link=field(manual.body,"粘贴电脑端配对链接",android.text.InputType.TYPE_TEXT_VARIATION_URI|android.text.InputType.TYPE_CLASS_TEXT);
            manual.commit("连接",()->connectPair(link.getText().toString()));manual.show();
    }
    void scanPair(){
        if(checkSelfPermission(android.Manifest.permission.CAMERA)==android.content.pm.PackageManager.PERMISSION_GRANTED)
            startActivityForResult(new Intent(this,PairScanner.class),5);
        else requestPermissions(new String[]{android.Manifest.permission.CAMERA},9);
    }
    private void requestAlertsOnce(){
        if(isDestroyed()||isFinishing()||Build.VERSION.SDK_INT<33||!hasWindowFocus())return;
        if(checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)==android.content.pm.PackageManager.PERMISSION_GRANTED||getPreferences(0).getBoolean("askedTaskNotifications",false))return;
        getPreferences(0).edit().putBoolean("askedTaskNotifications",true).apply();
        requestPermissions(new String[]{android.Manifest.permission.POST_NOTIFICATIONS},12);
    }
    public void onRequestPermissionsResult(int request,String[] permissions,int[] results){
        super.onRequestPermissionsResult(request,permissions,results);
        if(request==11&&results.length>0&&results[0]==0)TaskAlerts.configure(this);
        if(request==85&&results.length>0&&results[0]==0)PrivateRelaySettings.scan(this);
        if(request==9){if(results.length>0 && results[0]==0)scanPair();else note("可在绑定电脑中粘贴配对链接");}
    }
    private boolean pairing;
    void connectPair(String value){connectDevice(value,null,null);}
    void connectAccountDevice(String id,String name){connectDevice(null,id,name);}
    private void connectDevice(String value,String accountDevice,String name){
        if(pairing)return;
        pairing=true;
        HostClient previous=host,candidate=new HostClient();
        String token=previous.voiceToken();
        note(accountDevice==null?"正在验证绑定码…":"正在连接电脑…");
        network.execute(()->{
            try{
                candidate.restore(obj("token",token));
                if(accountDevice!=null)candidate.joinAccount(accountDevice);
                else candidate.handle("pair",obj("link",value));
            }catch(Exception e){
                main.post(()->{pairing=false;if(host==previous)note(e.getMessage());});
                return;
            }
            main.post(()->{
                pairing=false;
                if(isDestroyed()||host!=previous||!token.equals(host.voiceToken()))return;
                invalidatePreview();
                video.execute(direct::close);
                host=candidate;
                instance="";frame="";windowsHost=false;windowsKeys=false;computer=name==null||name.isEmpty()?"已绑定电脑":name;
                windows=new JSONArray();paired=true;target="desktop";lastWindowName="";
                // Persist before any preview requests or asynchronous PixelCopy transition.
                boolean stored=save();
                wave.connected();
                if(stored)note(accountDevice==null?"绑定成功，正在连接电脑…":"正在连接电脑…");
                else android.widget.Toast.makeText(this,"电脑已绑定，但手机未能保存。请检查可用存储空间。",android.widget.Toast.LENGTH_LONG).show();
            });
        });
    }
    protected void onNewIntent(Intent intent){super.onNewIntent(intent);setIntent(intent);notificationRoute(intent);}
    private void notificationRoute(Intent intent){
        if(intent==null||!"cn.sharkode.TASK".equals(intent.getAction())||email.isEmpty()||!email.equals(intent.getStringExtra("owner"))||!TaskAlerts.install(this).equals(intent.getStringExtra("install")))return;
        String device=intent.getStringExtra("device"),window=intent.getStringExtra("window");if(window==null||window.isEmpty())return;
        for(int i=0;i<devices.all().length();i++){JSONObject entry=devices.all().optJSONObject(i);
            if(entry==null||!entry.optString("device").equals(device))continue;
            try{
                if(!device.equals(host.deviceId())){
                    HostClient next=new HostClient();next.restore(new JSONObject(entry.toString()).put("token",host.voiceToken()));host=next;windows=new JSONArray();instance="";video.execute(direct::close);
                }
                boolean chat=window.startsWith("chat/");
                canvasTarget=chat?window:"";getPreferences(0).edit().putBoolean("canvas",chat).apply();
                computer=entry.optString("computer");target=chat?"desktop":window;lastWindowName=intent.getStringExtra("source");windowsHost=entry.optBoolean("windowsHost");paired=true;save();layout();intent.setAction(null);
            }catch(Exception ex){note("请重新选择电脑窗口");}
            break;
        }
    }
    private DirectPreview.Capabilities selectedCapabilities;
    void list(){
        if(!paired){pair();return;}
        WindowSheet sheet=new WindowSheet(this);
        sheet.show(target,id->chooseWindow(id,sheet.capabilities));
    }
    private void chooseWindow(String id){chooseWindow(id,null);}
    private void chooseWindow(String id,DirectPreview.Capabilities capabilities){speaker.stop();fullscreen.exit();if(target.equals(id)&&(!frame.isEmpty()||id.isEmpty()))return;wave.change(getPreferences(0).getBoolean("windowWave",true),()->{boolean rebuild=target.isEmpty()||id.isEmpty();
        sky.reset();voiceDock.cancelRecording();releaseCommand();stage.resetTarget();target=id;selectedCapabilities=id.isEmpty()?null:capabilities;keyboard=false;stage.requestLayout();
        if(rebuild){
            privacyScreen.stop();controls.clear();inputEnabled=false;frame="";
            video.execute(()->{avc.close();direct.close();});save();layout();return;
        }selectedWindow.setText(targetName());windowIcon();still.setImageDrawable(null);still.setVisibility(View.VISIBLE);note("正在连接窗口");save();dock();start();});}
    final PointerQueue controls=new PointerQueue();
    volatile boolean sendingControl;
    private volatile int controlBarrier;
    private String commandId="",commandFrame="",commandInstance="";
    private HostClient commandHost;
    private final Runnable renewCommand=new Runnable(){
        public void run(){
            if(commandId.isEmpty())return;
            if(paused||!commandCapable||!inputEnabled||frame.isEmpty()||commandHost!=host){releaseCommand();return;}
            gesture("manualKey","command.keep."+commandId);
            main.postDelayed(this,1600);
        }
    };
    boolean commandLocked(){return !commandId.isEmpty();}
    void toggleCommand(){
        if(commandLocked()){releaseCommand();return;}
        if(!inputEnabled||frame.isEmpty()||paused){note("请先连接并开启远程控制");return;}
        commandId=UUID.randomUUID().toString();commandFrame=frame;commandInstance=instance;commandHost=host;
        gesture("manualKey","command.down."+commandId);
        main.postDelayed(renewCommand,1600);
    }
    void releaseCommand(){
        if(commandId.isEmpty())return;
        main.removeCallbacks(renewCommand);
        String id=commandId,oldFrame=commandFrame,oldInstance=commandInstance;
        HostClient oldHost=commandHost;
        commandHost=null;commandId="";
        controlBarrier++; // Let the queued Command-up run before later gestures.
        controls.removeLease(id);
        if(lower!=null&&lower.getChildAt(0) instanceof InputDeck)((InputDeck)lower.getChildAt(0)).renderKeys();
        if(inputLane.isShutdown())return;
        // An up event must remain addressed to the original Mac, even after a target change.
        inputLane.execute(()->{
            try{
                JSONObject action=obj("id",UUID.randomUUID().toString(),"instance",oldInstance,"frame",oldFrame,
                    "gesture",obj("manualKey",obj("_0","command.up."+id)));
                if(!direct.control(oldHost,action))oldHost.handle("remote",obj("control",obj("_0",action)));
            }catch(Exception ignored){ /* host releases an expired lease */ }
        });
    }
    private int pendingTextEpoch=-1;
    void gesture(String kind,Object... args){
        if(frame.isEmpty()||instance.isEmpty()||paused)return;
        if(kind.equals("manualText")){
            if(pendingTextEpoch==generation){note("上一次输入正在发送，请稍后再试");return;}
            pendingTextEpoch=generation;
        }
        OpeningTrace trace=opening;if(trace!=null)trace.interacted();
        if("padRelative".equals(kind) && display!=null) {
            PointerQueue.Entry e=display.project(args);
            controls.add(e);
        }else controls.add(kind,args);
        drainControls();
    }
    void drainControls(){
        if(sendingControl||isDestroyed())return;
        if(inputLane.isShutdown())return;
        int epoch=generation;
        HostClient destination=host;
        String currentInstance=instance;
        int barrier=controlBarrier;
        long revision=controls.revision();
        sendingControl=true;
        inputLane.execute(()->{
          // Drain in order without waiting for a UI render between pointer samples.
          while(true){
            final PointerQueue.Entry entry;
            synchronized(controls){
                if(barrier!=controlBarrier||revision!=controls.revision()||epoch!=generation||destination!=host||!currentInstance.equals(instance)){
                    sendingControl=false;
                    main.post(this::drainControls);
                    return;
                }
                entry=controls.take();
                if(entry==null){sendingControl=false;return;}
            }
            String currentFrame=frame;
            String problem=null;
            try{
                if(revision!=controls.revision()||epoch!=generation||destination!=host||!currentInstance.equals(instance)||currentFrame.isEmpty())continue;
                JSONObject params=obj();
                for(int i=0;i<entry.args.length;i++)params.put("_"+i,entry.args[i]);
                JSONObject action=obj("id",entry.id,"instance",currentInstance,"frame",currentFrame,"gesture",obj(entry.kind,params));
                boolean p2p=direct.control(destination,action);
                if(revision!=controls.revision()||epoch!=generation||destination!=host||!currentInstance.equals(instance))continue;
                if(!p2p)destination.handle("remote",obj("control",obj("_0",action)));
            }catch(Exception e){problem=e.getMessage()==null?"操作发送失败":e.getMessage();}
            if(problem!=null){
                final String error=problem;
                main.post(()->{
                    sendingControl=false;
                    if(revision==controls.revision()&&epoch==generation&&destination==host&&currentInstance.equals(instance)){
                        pendingTextEpoch=-1;controls.clear();releaseCommand();
                        if(error.contains("共享已变更")){
                            video.execute(direct::close);
                            start();
                            if(entry.kind.equals("manualText"))Toast.makeText(this,"共享已刷新，请确认后重新发送",Toast.LENGTH_LONG).show();
                        }else note(error);
                    }else drainControls();
                });
                return;
            }
            if(entry.kind.equals("manualText"))main.post(()->{
                if(revision==controls.revision()&&epoch==generation&&destination==host&&currentInstance.equals(instance)){
                    pendingTextEpoch=-1;
                    stage.textAccepted((String)entry.args[0]);
                }
            });
          }
        });
    }
    void start(){
        if(canvas!=null)return;
        DirectPreview.Capabilities hint=selectedCapabilities;
        selectedCapabilities=null;
        dismissConnectionSheet();
        if(!watching())return;
        String kind=resuming?"resume":opening==null?"open":"switch";
        releaseCommand();commandCapable=false;fluidScroll=false;invalidatePreview();
        meter.reset();int epoch=generation;frame="";inputEnabled=false;
        if(paused)return;
        if(!route.ready()){showRouteStatus();return;}
        PreviewRequest preview=currentPreview=new PreviewRequest();
        OpeningTrace trace=opening=new OpeningTrace(this,host,releaseBuild,kind,direct.streaming());
        meter.presentation=trace::output;
        String win=target;
        note("");
        HostClient destination=host;
        video.execute(()->{
            if(epoch!=generation||paused||destination!=host)return;
            avc.switchStream(surface);
            boolean startVideo=false;
            try{
                startVideo=direct.discover(this,destination,preview,trace,win,hint);
            }catch(HostClient.AccessDenied denied){
                if(epoch==generation)accessDenied(epoch,denied);
                return;
            }catch(HostClient.UpgradeRequired required){
                if(epoch==generation)upgradeRequired(epoch);
                return;
            }catch(Exception unavailable){
                // A transient status failure does not prove the host lacks ICE.
                startVideo=!destination.deviceId().isEmpty();
            }
            if(epoch!=generation||destination!=host||paused||preview.cancelled())return;
            // onResume may precede surfaceCreated. A warm connection can
            // return the only IDR on a quiet desktop within that interval.
            if(startVideo&&surface==null){
                main.post(()->{
                    if(epoch!=generation||paused||preview.cancelled())return;
                    Runnable begin=()->video.execute(()->fetch(epoch,win,0,true,preview));
                    if(surface==null)startOnSurface=begin;else begin.run();
                });
                return;
            }
            fetch(epoch,win,0,startVideo,preview);
        });
    }
    // The Surface receives codec output independently. When the UI thread is busy,
    // keep only the latest video metadata for the active run, never a backlog of payloads.
    private AtomicReference<Runnable> pendingVideoUi=
        new AtomicReference<>();
    private void postFrame(boolean live,Runnable update){
        if(!live){
            pendingVideoUi=new AtomicReference<>();
            main.post(update);
        }else{
            AtomicReference<Runnable> batch=pendingVideoUi;
            if(batch.getAndSet(update)!=null)return;
            main.post(()->{
                Runnable latest=batch.getAndSet(null);
                if(latest!=null)latest.run();
            });
        }
    }
    private void upgradeRequired(int epoch){
        avc.close();direct.close();pendingVideoUi=new AtomicReference<>();
        main.post(()->{
            if(epoch!=generation||paused)return;
            if(opening!=null)opening.mark("denied");
            frame="";inputEnabled=false;releaseCommand();controls.clear();wave.clear();
            note("需要更新 Sharkode 才能连接 · 点此重新检查");
            message.setOnClickListener(v->releases.manualCheck());
            releases.checkGate();
        });
    }
    private void accessDenied(int epoch,HostClient.AccessDenied denied){
        pendingVideoUi=new AtomicReference<>();avc.close();direct.close();
        main.post(()->{
            if(generation!=epoch)return;
            if(opening!=null)opening.mark("denied");
            releaseCommand();controls.clear();inputEnabled=false;frame="";instance="";
            still.setImageDrawable(null);still.setVisibility(View.VISIBLE);
            fullscreen.exit();wave.clear();note(denied.getMessage());
            message.setOnClickListener(v->{if(denied.status==401)settings();else devices.show(this);});
        });
    }
    // Only the video worker updates the retry counter. Changing targets starts a new run.
    private int retryEpoch=-1,retryCount;
    private void showVideo(){
        display.refresh();
        wave.frameAvailable();
        if(still.getVisibility()!=View.INVISIBLE){still.setVisibility(View.INVISIBLE);display.fit();}
    }
    void fetch(int epoch,String win,double cursor,boolean motion,PreviewRequest preview){
        if(epoch!=generation||paused)return;
        if(retryEpoch!=epoch){retryEpoch=epoch;retryCount=0;}
        double next=cursor;boolean use=motion;int delay=65,idleDelay=0;
        RelayIdle idle=relayIdle;
        try{
            JSONObject req=motion?obj("videoWindow",obj("_0",win.equals("desktop")?"$main-display":win,"_1",cursor)):DirectPreview.snapshot(win);
            if(motion){
                req.put("relayAfter",avc.relayAfter(surface,cursor));
                String quality=getPreferences(0).getString("remoteVideoQuality","auto");
                req.put("relayQuality","responsive".equals(quality)?"smooth":quality);
            }
            if(!motion&&opening!=null)opening.card.relay(2);
            if(!motion)idle.hint(req);
            JSONObject s=motion?direct.fetch(this,host,req,preview):host.handle("remote",req,preview);if(epoch!=generation)return;
            if(s.has("hostPlatform"))preview.hostMode.observe(s.optString("hostPlatform"),s.optBoolean("supportsPeer",preview.hostMode.canConnect()));
            JSONObject f=s.optJSONObject("frame");
            if(motion&&direct.lastDirect())idle.direct();
            else if((!motion||direct.lastRelay())&&f!=null){
                idle.restore(f);
                idleDelay=idle.receive(SystemClock.elapsedRealtime(),f.optString("jpeg"));
            }
            if(!motion&&f==null)throw new java.io.IOException("电脑暂未返回画面，请检查屏幕录制权限");
            if(f!=null){
                OpeningTrace trace=opening;
                if(trace!=null&&generation==epoch&&!s.optBoolean("_openingStill")){
                    trace.source(motion&&direct.lastDirect(),direct.packetAge(),f.optLong("_arrivalUs",System.nanoTime()/1000));
                    if(!f.has("avcPayload"))trace.mark("renderUnknown");
                }
                boolean drawn;
                try {drawn=avc.renderSnapshot(s,surface);}
                catch(Exception e){if(trace!=null)trace.mark("decodeError");throw e;}
                String image=f.optString("jpeg");Bitmap bitmap=null;
                if(!drawn&&!image.isEmpty()){byte[] data=Base64.decode(image,0);bitmap=BitmapFactory.decodeByteArray(data,0,data.length);}
                if(!motion&&!drawn&&bitmap==null)throw new java.io.IOException("无法解码电脑返回的画面");
                if(drawn||bitmap!=null)retryCount=0;
                final boolean fromPeer=motion&&(direct.lastDirect()||s.optBoolean("_openingStill"));
                final Bitmap bmp=bitmap;
                final boolean moving=drawn,encoded=f.has("avcPayload");
                final int sourceW=bmp!=null?bmp.getWidth():encoded?avc.width():0;
                final int sourceH=bmp!=null?bmp.getHeight():encoded?avc.height():0;
                String frameId=f.optString("id");
                JSONObject pointer=f.optJSONObject("pointer");
                s.remove("frame");s.remove("motionFrames");
                postFrame(moving&&bmp==null&&motion,()->{if(epoch!=generation)return;boolean isWindowsHost=s.has("hostPlatform") ? "windows".equals(s.optString("hostPlatform")) : s.optBoolean("supportsManualInput") && !s.optBoolean("supportsMacGestures");
                boolean extra=isWindowsHost && s.optBoolean("supportsWindowsKeys");
                boolean changeLayout=windowsHost!=isWindowsHost || windowsKeys!=extra;
                windowsHost=isWindowsHost;windowsKeys=extra;
                if(changeLayout && keyboard) dock();
                if(!instance.equals(s.optString("instance"))){controls.clear();pendingTextEpoch=-1;rightDrag=false;}instance=s.optString("instance");boolean first=frame.isEmpty();
                if(display!=null&&(moving||bmp!=null))display.receivePointer(pointer,first);
                String name=s.optString("computer");
                if(first&&!name.isEmpty()&&!name.equals(computer)){
                    computer=name;selectedComputer.setText(devices.displayName(host.deviceId(),name));save();
                }
                if(!commandId.isEmpty()&&!commandInstance.equals(instance))releaseCommand();
                commandCapable=s.optBoolean("supportsCommandHold",commandCapable);
                fluidScroll=s.optBoolean("supportsFluidScroll",fluidScroll);frame=frameId;privacyScreen.frame();inputEnabled=s.optBoolean("inputEnabled");if(first)note("");
                pointerPad=s.optBoolean("supportsPointerPad",pointerPad);
                rightDrag=s.optBoolean("supportsRightDrag",rightDrag);
                sky.observe(s.optString("hostPlatform"),s.optBoolean("remoteMicrophone"),s.optBoolean("remotePilot"));fullscreen.updateControls();
                if(restoreFullscreen&&!frame.isEmpty()){restoreFullscreen=false;if(fullscreen.available())fullscreen.request();}
                if(sourceW>0&&sourceH>0&&(w!=sourceW||h!=sourceH)){
                    w=sourceW;h=sourceH;stage.requestLayout();
                }
                if((bmp!=null||moving)&&trace!=null)trace.card.complete(fromPeer);
                if(bmp!=null){still.setImageBitmap(bmp);still.setVisibility(View.VISIBLE);display.refresh();wave.frameAvailable();}
                if(moving)showVideo();});
                if(encoded&&!drawn&&sourceW>0){
                    avc.onFirstDisplay(()->main.post(()->{
                        if(epoch==generation&&!paused&&avc.hasDisplayed()){if(trace!=null)trace.card.complete(fromPeer);showVideo();}
                    }));
                }
                next=f.optDouble("sampledAt",cursor);
            }
            use=preview.hostMode.canConnect()||(s.optBoolean("supportsVideo")&&(!isDisplay(win)||s.optBoolean("displayVideo")));
            if(use&&!motion&&s.optBoolean("supportsPeer")){direct.observeCapabilities(host,s);direct.prepare(this,host);}
            delay=use?(direct.streaming()?0:12):120;
            if(preview.hostMode.windows()&&f!=null&&!f.has("avcPayload")&&!f.optString("jpeg").isEmpty())delay=direct.stillPeer()?80:200;
        }catch(HostClient.UpgradeRequired required){
            upgradeRequired(epoch);
            return;
        }catch(DirectPreview.CaptureFailure capture){
            if(epoch!=generation||paused)return;
            if(opening!=null){opening.mark("captureError");opening.finish();}
            avc.close();direct.close();pendingVideoUi=new AtomicReference<>();
            main.post(()->{
                if(epoch!=generation||paused)return;
                releaseCommand();controls.clear();frame="";inputEnabled=false;wave.clear();
                fullscreen.exit();note(capture.getMessage()+" · 点此重试");
                message.setOnClickListener(v->{if(epoch==generation&&!paused)start();});
            });
            return;
        }catch(HostClient.RelayDenied denied){
            if(epoch!=generation||paused)return;
            if(opening!=null)opening.card.relay(5);
            if(direct.negotiating()){
                main.postDelayed(()->{if(epoch==generation&&!paused)video.execute(()->fetch(epoch,win,cursor,true,preview));},150);
                return;
            }
            if(opening!=null){opening.mark("denied");opening.finish();}
            avc.close();direct.close();pendingVideoUi=new AtomicReference<>();
            main.post(()->{
                if(epoch!=generation||paused)return;
                releaseCommand();controls.clear();frame="";inputEnabled=false;wave.clear();
                note("暂时无法直连电脑 · 点此重试");
                message.setOnClickListener(v->start());
                dismissConnectionSheet();
                StationSheet sheet=new StationSheet(this,"暂时无法直连电脑");
                connectionSheet=sheet;
                sheet.setOnDismissListener(dialog->{if(connectionSheet==sheet)connectionSheet=null;});
                LinearLayout group=sheet.group();
                TextView tip=new TextView(this);
                tip.setText("请确认电脑在线，尝试切换 Wi-Fi 或蜂窝网络后重试。"+(denied.pro?"Pro 会员可在直连失败时使用智能中转。":""));
                tip.setTextSize(15);tip.setTextColor(0xff555559);tip.setPadding(dp(16),dp(16),dp(16),dp(16));group.addView(tip);
                sheet.action(group,"重新尝试直连",0xff161616,()->{sheet.dismiss();if(epoch==generation)start();});
                sheet.action(group,"返回主页",0xff161616,()->{sheet.dismiss();if(epoch==generation)chooseWindow("");});
                if(denied.pro)sheet.action(group,"查看 Pro 会员",0xff161616,()->{sheet.dismiss();MembershipCard.open(this);});
                sheet.show();
            });
            return;
        }catch(HostClient.AccessDenied denied){
            accessDenied(epoch,denied);
            return;
        }catch(Exception e){
            if(e instanceof HostClient.Rejected&&preview.hostMode.missingTarget(win,e.getMessage())){
                avc.close();direct.close();pendingVideoUi=new AtomicReference<>();
                main.post(()->{
                    if(epoch!=generation||paused)return;
                    frame="";inputEnabled=false;releaseCommand();controls.clear();pendingTextEpoch=-1;wave.clear();
                    still.setImageDrawable(null);still.setVisibility(View.VISIBLE);
                    fullscreen.exit();note("电脑已连接，原窗口或显示器不可用 · 点此重新选择");
                    message.setOnClickListener(v->list());
                    list();
                });
                return;
            }
            pendingVideoUi=new AtomicReference<>();next=0;
            use=motion;
            delay=500<<Math.min(retryCount,3);
            retryCount=Math.min(3,retryCount+1);
            avc.close();if(direct.streaming())direct.close();
            String reason=e instanceof java.net.SocketTimeoutException?"网络连接超时":
                e instanceof java.net.UnknownHostException?"无法访问连接服务，请检查手机网络":
                e.getMessage()==null?"未收到有效画面":e.getMessage();
            main.post(()->{if(generation==epoch){frame="";inputEnabled=false;controls.clear();pendingTextEpoch=-1;releaseCommand();note("正在重连 · "+reason+" · 点此立即重试");
                message.setOnClickListener(v->{if(generation==epoch&&!paused)start();});}});
        }
        final double n=next;final boolean m=use;
        if(idleDelay!=0){
            final int wait=idleDelay;
            main.post(()->idleWait(epoch,()->video.execute(()->fetch(epoch,win,0,m,preview)),wait));
            return;
        }
        if(delay==0){
            if(epoch==generation&&!paused)try{video.execute(()->fetch(epoch,win,n,m,preview));}
            catch(RejectedExecutionException stopped){if(!video.isShutdown())throw stopped;}
            return;
        }
        main.postDelayed(()->{if(epoch==generation&&!paused)video.execute(()->fetch(epoch,win,n,m,preview));},delay);
    }
    private final Runnable expireBackground=()->{
        if(paused&&!video.isShutdown())video.execute(direct::close);
    };
    private AlertDialog suspension;
    private int accessEpoch;
    private final Runnable accessPoll=()->checkAccount(false);
    private String accessKey(){return "access.v1."+email;}
    private void showSuspension(JSONObject data){
        String message=data.optString("reason","此账号目前无法使用 Sharkode。如有疑问，请联系支持。");
        long until=data.optLong("until");
        if(until>0)message+="\n预计恢复时间 "+java.text.DateFormat.getDateTimeInstance().format(new Date(until*1000L));
        if(suspension!=null){suspension.setMessage(message);return;}
        if(canvas!=null)canvas.sleep();
        pauseRemote();sky.close();stopService(new Intent(this,TaskAlerts.class));
        suspension=new AlertDialog.Builder(this).setTitle("账号已停用").setMessage(message).setCancelable(false)
            .setPositiveButton("重新检查",null).setNegativeButton("联系支持",null)
            .setNeutralButton("退出登录",(dialog,which)->{
                accessEpoch++;main.removeCallbacks(accessPoll);
                VivoRoute.disconnect(this);getSystemService(NotificationManager.class).cancelAll();
                getSharedPreferences("sharkode",0).edit().clear().commit();recreate();
            }).show();
        suspension.getButton(-1).setOnClickListener(v->checkAccount(true));
        suspension.getButton(-2).setOnClickListener(v->{
            try{startActivity(new Intent(Intent.ACTION_VIEW,android.net.Uri.parse("https://gateway.example.invalid/support/")));}
            catch(Exception unavailable){Toast.makeText(this,"gateway.example.invalid/support/",Toast.LENGTH_LONG).show();}
        });
    }
    private void checkAccount(boolean manual){
        main.removeCallbacks(accessPoll);
        HostClient current=host;
        String token=current.voiceToken();
        if(email.isEmpty()||token==null||token.isEmpty())return;
        int epoch=++accessEpoch;
        if(suspension!=null)suspension.getButton(-1).setEnabled(false);
        network.execute(()->{
            JSONObject result=null;String failure="暂时无法检查，请稍后重试";
            try{result=current.post("commerce/access",new JSONObject());}
            catch(Exception e){if(e.getMessage()!=null&&e.getMessage().startsWith("登录已过期"))failure=e.getMessage();}
            JSONObject data=result;String error=failure;
            main.post(()->{
                if(epoch!=accessEpoch||isFinishing()||isDestroyed())return;
                main.postDelayed(accessPoll,60000);
                if(suspension!=null)suspension.getButton(-1).setEnabled(true);
                if(!token.equals(host.voiceToken()))return;
                String state=data==null?"":data.optString("state");
                if("account_disabled".equals(state)){
                    getSharedPreferences("sharkode",0).edit().putString(accessKey(),data.toString()).apply();
                    showSuspension(data);
                }else if("active".equals(state)){
                    if(suspension!=null){
                        getSharedPreferences("sharkode",0).edit().remove(accessKey()).commit();
                        suspension.dismiss();suspension=null;recreate();
                    }
                }else if(manual)Toast.makeText(this,error,Toast.LENGTH_LONG).show();
            });
        });
    }
    protected void onPause(){
        accessEpoch++;main.removeCallbacks(accessPoll);
        if(canvas!=null)canvas.sleep();speaker.stop();super.onPause();releases.pause();
        if(!releases.required)pauseRemote(watching()&&!isFinishing()&&!frame.isEmpty()
            ?BackgroundConnection.selected(getPreferences(0)):BackgroundConnection.NOW);
    }
    // Mandatory upgrade and revocation always tear down immediately.
    void pauseRemote(){pauseRemote(BackgroundConnection.NOW);}
    private void pauseRemote(BackgroundConnection option){
        main.removeCallbacks(expireBackground);
        speaker.stop();dismissConnectionSheet();privacyScreen.pause(option.seconds>0);wave.clear();voiceDock.cancelRecording();releaseCommand();
        fullscreen.cancelInput();
        paused=true;invalidatePreview();
        long at=SystemClock.elapsedRealtime(),revision=routeRevision;
        HostClient current=host;
        video.execute(()->{
            avc.close();
            direct.pause(current,option,at,revision);
        });
        if(option.seconds>0)main.postDelayed(expireBackground,option.seconds*1000L);
        if(ocean!=null)ocean.onPause();
    }
    protected void onResume(){super.onResume();if(isFinishing()||!PrivacyEntry.agreed(this))return;if(refreshAlertCheck!=null)refreshAlertCheck.run();releases.resume(releaseBuild);
        if(!email.isEmpty()){
            String cached=getSharedPreferences("sharkode",0).getString(accessKey(),null);
            if(cached!=null)try{showSuspension(new JSONObject(cached));}catch(JSONException ignored){}
            checkAccount(false);
        }
        if(!releases.required&&suspension==null)resumeRemote();}
    void resumeRemote(){if(suspension!=null)return;if(canvas!=null){canvas.wake();TaskAlerts.resume(this);return;}main.removeCallbacks(expireBackground);if(checkout!=null)checkout.resume();if(refreshMembership!=null)refreshMembership.run();if(!email.isEmpty()){TaskAlerts.resume(this);if(stage!=null)stage.glyphs();}resuming=paused;if(resuming)route.settle();paused=false;if(ocean!=null&&ocean.getVisibility()==View.VISIBLE)ocean.onResume();if(paired)start();resuming=false;}
    protected void onDestroy(){accessEpoch++;main.removeCallbacks(accessPoll);if(suspension!=null)suspension.dismiss();if(canvas!=null){canvas.dismiss();canvas=null;}main.removeCallbacks(expireBackground);sky.close();releases.close();if(observingNetwork)getSystemService(android.net.ConnectivityManager.class).unregisterNetworkCallback(routeChange);privacyScreen.close();main.removeCallbacks(resumeRoute);invalidatePreview();network.shutdownNow();inputLane.shutdown();video.execute(()->{avc.close();direct.close();});video.shutdown();super.onDestroy();}
}
