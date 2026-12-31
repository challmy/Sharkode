package cn.sharkode.mobile;

import android.graphics.Typeface;
import android.os.SystemClock;
import android.view.*;
import android.widget.*;
import org.json.JSONObject;

// One instance per opening. Only the main thread owns the rows.
final class ConnectionCard extends LinearLayout {
    private static final String[] KEYS={"lan","v6","v4","mesh","private","relay"};
    private static final String[] LABELS={"局域网直连","IPv6 公网直连","IPv4 NAT 穿透直连","Tailscale 虚拟网络直连","私有中转","服务器中转"};
    private final Main app;
    private final TextView title;
    private final TextView[] names=new TextView[6];
    private final TextView[] labels=new TextView[6];
    private final int[] phases=new int[6],ms=new int[6];
    private final String initial;
    private volatile int probe;
    private volatile boolean finished;
    private long shown;
    ConnectionCard(Main app,String target){
        super(app);
        this.app=app;
        initial=Main.isDisplay(target)?"正在连接屏幕":"正在连接窗口";
        setOrientation(VERTICAL);
        setBackground(app.rounded(0xf21c1c1e,24));
        setElevation(app.dp(10));
        int pad=app.dp(17);
        setPadding(pad,pad,pad,app.dp(12));
        title=app.text(initial,16);
        title.setGravity(Gravity.START);title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(-1);
        title.setAccessibilityLiveRegion(ACCESSIBILITY_LIVE_REGION_POLITE);
        addView(title);
        View line=new View(app);line.setBackgroundColor(0x30ffffff);
        LayoutParams divider=new LayoutParams(-1,1);divider.setMargins(0,app.dp(12),0,app.dp(6));
        addView(line,divider);
        for(int i=0;i<6;i++){
            LinearLayout row=new LinearLayout(app);row.setGravity(Gravity.CENTER_VERTICAL);
            row.setMinimumHeight(app.dp(32));
            TextView name=app.text(LABELS[i],14);name.setTextColor(0xfff6f6f7);name.setGravity(Gravity.START);
            names[i]=name;row.addView(name,new LayoutParams(0,-2,1));
            labels[i]=app.text("",12);row.addView(labels[i],new LayoutParams(-2,-2));addView(row);
        }
        render();
        app.main.postDelayed(()->{
            if(finished||!current()||app.isFinishing()||app.isDestroyed())return;
            FrameLayout content=app.findViewById(android.R.id.content);
            int w=Math.min(app.dp(354),content.getWidth()-app.dp(36));
            if(w<=0)return;
            shown=SystemClock.elapsedRealtime();
            setAlpha(0);
            content.addView(this,new FrameLayout.LayoutParams(w,-2,Gravity.CENTER));
            animate().alpha(1).setDuration(160).start();
        },180);
    }
    private boolean current(){return app.opening!=null&&app.opening.card==this;}
    private void render(){
        String policy=app.host.privateRoute;
        boolean connected=false;
        for(int phase:phases)connected|=phase==4;
        title.setText(finished?"画面已连接":connected?"正在等待首帧":initial);
        for(int i=0;i<6;i++){
            int p=phases[i];
            if(i==3)((View)labels[i].getParent()).setVisibility(p==0?View.GONE:View.VISIBLE);
            String state=p==1?"×  未连通":p==2?"探测中…":p==3?"✓ 可用":p==4?"✓ 已连接":
                p==5?"不可用":i==5?(policy.equals("off")||policy.endsWith("+official")?"— 备用":"— 未启用"):
                i==4&&policy.equals("off")?"— 未启用":connected||finished?"— 未使用":
                i==4&&policy.startsWith("auto")?"— 备用":i!=4&&policy.equals("only")?"— 未使用":"— 待探测";
            labels[i].setText((ms[i]>0?ms[i]+" ms   ":"")+state);
            labels[i].setTextColor(p==1?0xffffae45:p==3||p==4?0xff58e4ce:p==2?0xffeeeeee:0xffaaaaae);
        }
    }
    boolean active(){return !finished;}
    synchronized int begin(){return ++probe;}
    boolean valid(int id){return !finished&&probe==id;}
    void sample(int id,String raw,boolean failed){
        if(!valid(id))return;
        app.main.post(()->{
            if(!valid(id)||!current())return;
            try{
                JSONObject report=new JSONObject(raw);
                for(int i=0;i<5;i++){
                    JSONObject value=report.optJSONObject(KEYS[i]);
                    int p=value==null?0:value.optInt("phase");
                    phases[i]=failed&&(p==2||p==4)?1:p;
                    names[i].setText(phases[i]==4&&value!=null&&value.optBoolean("manual")?"手动直连":LABELS[i]);
                    ms[i]=value==null||phases[i]<3?0:value.optInt("ms");
                }
                render();
            }catch(Exception ignored){}
        });
    }
    void relay(int p){
        if(finished)return;
        app.main.post(()->{if(!finished&&current()&&phases[5]!=p){phases[5]=p;render();}});
    }
    void complete(boolean direct){
        if(finished)return;
        finished=true;
        if(shown==0)return;
        for(int i=0;i<5;i++)if(phases[i]==2||(!direct&&phases[i]==4)){phases[i]=0;ms[i]=0;names[i].setText(LABELS[i]);}
        phases[5]=direct?0:4;
        render();
        animate().alpha(0).setStartDelay(SystemClock.elapsedRealtime()-shown>350?620:0)
                .setDuration(160).withEndAction(this::dismiss).start();
    }
    void dismiss(){
        finished=true;
        animate().cancel();
        if(getParent() instanceof ViewGroup)((ViewGroup)getParent()).removeView(this);
    }
}
