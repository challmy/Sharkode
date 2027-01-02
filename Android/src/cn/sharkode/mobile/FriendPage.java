package cn.sharkode.mobile;

import android.content.*;
import android.graphics.*;
import android.graphics.drawable.GradientDrawable;
import android.os.SystemClock;
import android.provider.Settings;
import android.view.*;
import android.widget.*;
import org.json.*;
import java.util.*;
import java.security.MessageDigest;

final class FriendPage {
    final Main app;
    final HostClient owner;
    final StationSheet page;
    private String phone;
    static String key(Main a){return "invite."+a.email.hashCode();}
    static void install(Main app,StationSheet settings,LinearLayout group){
        HostClient host=app.host;
        if(host==null||app.email.isEmpty())return;
        app.network.execute(()->{
            try{
                JSONObject data=host.post("commerce/friends",Main.obj());
                app.main.post(()->{
                    if(app.host!=host||app.isDestroyed())return;
                    remember(app,data);
                    if(settings.isShowing()&&data.optJSONObject("Rules").optBoolean("Enabled"))
                        settings.action(group,"邀请好友",0xff161616,()->new FriendPage(app,host));
                });
            }catch(Exception ignored){}
        });
    }
    static void remember(Main a,JSONObject data){
        a.getPreferences(0).edit().putBoolean(key(a),"待验证".equals(data.optString("State"))).apply();
    }
    static void start(Main a){
        a.main.postDelayed(new Runnable(){
            public void run(){
                if(a.isDestroyed())return;
                a.main.postDelayed(this,20000);
                if(a.paused||!a.paired||a.frame.isEmpty()||!a.inputEnabled||!a.getPreferences(0).getBoolean(key(a),false))return;
                HostClient h=a.host;String device=h.deviceId();
                a.network.execute(()->{
                    try{
                        JSONObject data=h.post("commerce/friends",Main.obj("Device",device));
                        if(!data.optBoolean("Pending",true))a.main.post(()->{if(h==a.host)a.getPreferences(0).edit().remove(key(a)).apply();});
                    }catch(Exception ignored){}
                });
            }
        },20000);
    }
    FriendPage(Main a,HostClient h){
        app=a;owner=h;
        page=new StationSheet(a,"邀请好友");page.navigationPage("邀请好友");
        page.show();load("");
    }
    TextView line(LinearLayout box,String value,int sp){
        TextView t=app.text(value,sp);int inset=app.dp(16);t.setPadding(inset,inset,inset,inset);
        box.addView(t,-1,-2);return t;
    }
    void load(String code){
        page.body.removeAllViews();line(page.body,"正在读取邀请…",15);
        app.network.execute(()->{
            try{
                if(phone==null){
                    String id=Settings.Secure.getString(app.getContentResolver(),Settings.Secure.ANDROID_ID);
                    if(id==null)throw new IllegalStateException();
                    phone=android.util.Base64.encodeToString(MessageDigest.getInstance("SHA-256").digest(("sharkode.invite."+id).getBytes("UTF-8")),2);
                }
                JSONObject data=owner.post("commerce/friends",Main.obj("Phone",phone,"Code",code));
                app.main.post(()->{if(page.isShowing()&&app.host==owner)draw(data);});
            }catch(Exception e){app.main.post(()->{
                if(!page.isShowing())return;
                page.body.removeAllViews();page.action(page.group(),"未能读取，点此刷新",Color.BLACK,()->load(""));
            });}
        });
    }
    void draw(JSONObject d){
        remember(app,d);page.body.removeAllViews();
        JSONObject p=d.optJSONObject("Rules");
        if(!d.optString("Message").isEmpty())line(page.body,d.optString("Message"),15);
        if(p==null||!p.optBoolean("Enabled"))return;
        String code=d.optString("Code");
        LinearLayout card=page.group();
        GradientDrawable bg=new GradientDrawable(GradientDrawable.Orientation.TL_BR,new int[]{0xff101114,0xff222737,0xff465380,0xff9adce7});
        bg.setCornerRadius(app.dp(24));card.setBackground(bg);
        line(card,"Sharkode",18).setTextColor(Color.WHITE);
        TextView tag=line(card,code,32);tag.setTypeface(Typeface.MONOSPACE);tag.setLetterSpacing(.12f);tag.setTextColor(Color.WHITE);
        line(card,"好友邀请码                         gateway.example.invalid",13).setTextColor(Color.WHITE);
        LinearLayout actions=page.group();
        page.action(actions,"复制邀请码",Color.BLACK,()->{
            app.getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("Sharkode",code));
            Toast.makeText(app,"已复制",Toast.LENGTH_SHORT).show();
        });
        page.action(actions,"分享给好友",Color.BLACK,()->app.startActivity(Intent.createChooser(new Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT,"一起用 Sharkode 远程操作电脑。邀请码 "+code+"  https://gateway.example.invalid/invite/#"+code),"邀请好友")));
        page.action(actions,"保存邀请海报",Color.BLACK,()->{
            if(card.getWidth()==0||card.getHeight()==0)return;
            float scale=984f/card.getWidth();
            Bitmap poster=Bitmap.createBitmap(1080,(int)(scale*card.getHeight())+144,Bitmap.Config.ARGB_8888);
            Canvas canvas=new Canvas(poster);canvas.drawColor(0xfff6f6f2);canvas.translate(48,72);canvas.scale(scale,scale);card.draw(canvas);
            app.friendPoster=poster;
            try{app.startActivityForResult(new Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("image/png").putExtra(Intent.EXTRA_TITLE,"Sharkode-"+code+".png"),71);}
            catch(ActivityNotFoundException e){app.friendPoster=null;app.note("未找到文件保存工具");}
        });
        line(actions,"有效邀请 "+d.optInt("Count")+" 人     累计获得 "+d.optInt("Total")+" 天",15);
        String state=d.optString("State");
        if(!state.isEmpty()){
            line(page.group(),state+("待验证".equals(state)?" · 已观看 "+d.optInt("Seconds")/60+" / "+p.optInt("Minutes")+" 分钟":""),16);
        }else if(d.optLong("Deadline")>d.optLong("Now")){
            LinearLayout form=page.group();
            TextView time=line(form,"",15);
            EditText entry=new EditText(app);entry.setSingleLine(true);entry.setHint("输入好友的 8 位邀请码");entry.setTextColor(Color.BLACK);
            entry.setFilters(new android.text.InputFilter[]{new android.text.InputFilter.LengthFilter(8),new android.text.InputFilter.AllCaps()});
            form.addView(entry,-1,-2);
            page.action(form,"确认填写",Color.BLACK,()->{
                String value=entry.getText().toString().trim();
                if(value.length()!=8){entry.setError("请输入 8 位邀请码");return;}
                load(value);
            });
            long end=SystemClock.elapsedRealtime()+1000L*(d.optLong("Deadline")-d.optLong("Now"));
            time.post(new Runnable(){public void run(){
                if(!time.isAttachedToWindow())return;
                long n=(end-SystemClock.elapsedRealtime())/1000;
                if(n<=0){form.setVisibility(View.GONE);return;}
                time.setText(String.format(Locale.ROOT,"剩余 %02d:%02d:%02d",n/3600,n/60%60,n%60));time.postDelayed(this,1000);
            }});
        }
        line(page.group(),"注册后 "+p.optInt("Hours")+" 小时内限填一次。绑定电脑并成功发送一条指令，累计观看 "+p.optInt("Minutes")+" 分钟后，新人获 "+p.optInt("Guest")+" 天 Pro，邀请人获 "+p.optInt("Host")+" 天，好友首次付费再奖 "+p.optInt("Bonus")+" 天。邀请人数和累计奖励天数不限。每台手机限领一次，重复电脑需复核，永久会员不累加天数。",14);
        LinearLayout log=page.group();line(log,"邀请记录",17);
        JSONArray rows=d.optJSONArray("History");
        if(rows!=null)for(int i=0;i<rows.length();i++){
            JSONObject x=rows.optJSONObject(i);
            line(log,android.text.format.DateFormat.format("yyyy-MM-dd",x.optLong("At")*1000L)+"   "+x.optString("State")+"   +"+x.optInt("Days")+" 天",14);
        }
        page.action(log,"刷新记录",Color.BLACK,()->load(""));
    }
}
