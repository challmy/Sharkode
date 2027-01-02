package cn.sharkode.mobile;

import android.app.*;
import android.content.*;
import android.os.Bundle;
import android.text.Html;
import android.text.method.LinkMovementMethod;
import android.view.Gravity;
import android.widget.*;
import java.io.*;
import java.nio.charset.StandardCharsets;

/** Launcher boundary: don't construct the remote client before consent. */
public final class PrivacyEntry extends Activity {
    private static final int REVISION=2026122801;
    static final String QQ="000000000";
    private static SharedPreferences prefs(Context c){return c.getSharedPreferences("privacy",MODE_PRIVATE);}
    static boolean agreed(Context c){return prefs(c).getInt("revision",0)==REVISION;}
    private AlertDialog prompt;

    @Override public void onCreate(Bundle state){
        super.onCreate(state);
        if(agreed(this)){enter();return;}
        prompt=new AlertDialog.Builder(this)
            .setTitle("Sharkode 隐私声明")
            .setMessage("开发者：迟皓\n\n为登录、配对和远程控制，我们需要处理账号、设备标识、网络地址和连接记录，并在手机与电脑间传输画面和操作指令。\n\n扫码、语音和任务提醒会在使用时申请相机、麦克风和通知权限。云端转写会将语音发送至阿里云。您可以拒绝可选权限。\n\n请先阅读《隐私政策》。同意后开始使用，拒绝将退出应用。")
            .setNeutralButton("隐私政策",null)
            .setNegativeButton("拒绝",(d,w)->finishAndRemoveTask())
            .setPositiveButton("同意",null).setCancelable(false).create();
        prompt.show();
        prompt.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(v->policy(this));
        prompt.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v->{
            v.setEnabled(false);
            prefs(this).edit().putInt("revision",REVISION).apply();
            enter();
        });
    }
    private void enter(){
        startActivity(new Intent(this,Main.class).setAction(Intent.ACTION_MAIN)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP|Intent.FLAG_ACTIVITY_SINGLE_TOP));
        finish();
    }
    @Override protected void onDestroy(){
        if(prompt!=null)prompt.dismiss();
        super.onDestroy();
    }
    static void policy(Activity app){
        StringBuilder html=new StringBuilder();
        try(BufferedReader reader=new BufferedReader(new InputStreamReader(app.getAssets().open("privacy.html"),StandardCharsets.UTF_8))){
            String line;
            while((line=reader.readLine())!=null)html.append(line).append('\n');
        }catch(IOException e){
            Toast.makeText(app,"无法读取本地政策，请访问 gateway.example.invalid/privacy/android/",Toast.LENGTH_LONG).show();
            return;
        }
        TextView content=new TextView(app);
        int pad=Math.round(22*app.getResources().getDisplayMetrics().density);
        content.setPadding(pad,pad,pad,pad);
        content.setTextSize(15);
        content.setLineSpacing(0,1.23f);
        content.setTextColor(0xff1b1b1b);
        content.setText(Html.fromHtml(html.toString(),Html.FROM_HTML_MODE_COMPACT));
        content.setMovementMethod(LinkMovementMethod.getInstance());
        ScrollView scroll=new ScrollView(app);
        scroll.addView(content);
        AlertDialog dialog=new AlertDialog.Builder(app).setView(scroll)
            .setPositiveButton("返回",null).create();
        dialog.show();
    }
    static void withdraw(Main app){
        StationSheet.confirm(app,"撤回隐私同意？","将断开远控、关闭任务提醒并退出登录。下次使用前需要重新同意。此操作不会注销账号。","撤回并退出",true,()->{
            VivoRoute.disconnect(app);
            prefs(app).edit().clear().apply();
            app.stopService(new Intent(app,TaskAlerts.class));
            app.getSystemService(NotificationManager.class).cancelAll();
            app.getSharedPreferences("sharkode",0).edit().clear().apply();
            app.finishAndRemoveTask();
        },null);
    }
    static void support(Activity app){
        new AlertDialog.Builder(app).setTitle("QQ 即时客服")
            .setMessage("客服 QQ："+QQ+"\n\n在 QQ 搜索该号码并添加好友，可咨询充值、会员权益和连接问题。请勿发送密码、验证码或配对码。")
            .setNegativeButton("关闭",null)
            .setPositiveButton("复制 QQ 号",(d,w)->{
                app.getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("Sharkode 客服",QQ));
                Toast.makeText(app,"已复制客服 QQ 号",Toast.LENGTH_SHORT).show();
            }).show();
    }
}
