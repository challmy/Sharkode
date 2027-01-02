package cn.sharkode.mobile;

import android.animation.ValueAnimator;
import android.app.Dialog;
import android.content.Intent;
import android.graphics.Typeface;
import android.net.Uri;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.widget.*;

final class AccountEntry {
    static void mount(Main app, LinearLayout parent) {
        int inset = app.dp(12);
        parent.setPadding(inset,0,inset,0);
        parent.addView(new FocusTitle(app));
        method(app,parent,"邮箱登录",true,()->open(app));
        method(app,parent,"使用邮箱注册",false,()->new EmailCredentials(app).showRegister());
        LinearLayout links=app.row(parent);
        links.setGravity(Gravity.CENTER);
        link(app,links,"隐私政策","privacy");
        link(app,links,"QQ 客服","qq");
        link(app,links,"支持与联系","support");
        if(ValueAnimator.areAnimatorsEnabled()){
            for(int i=1;i<=2;i++){View method=parent.getChildAt(i);method.setTranslationY(app.dp(135));
                method.animate().translationY(0).setDuration(520).setInterpolator(new android.view.animation.OvershootInterpolator(.35f)).start();}

        }
    }

    private static LinearLayout method(Main app,LinearLayout parent,String name,boolean primary,Runnable action){
        LinearLayout row=new LinearLayout(app);row.setGravity(Gravity.CENTER);row.setContentDescription(name);row.setFocusable(true);
        LinearLayout.LayoutParams size=new LinearLayout.LayoutParams(-1,app.dp(44));size.topMargin=app.dp(primary?18:12);
        parent.addView(row,size);row.setBackground(StationSheet.chip(app,primary?0xff080809:0xffe6e5e1,12));row.setOnClickListener(v->action.run());
        ImageView mark=new ImageView(app);mark.setImageResource(app.drawableId(primary?"mail":"new_account"));
        row.addView(mark,app.dp(19),app.dp(16));TextView label=app.text(name,17);
        label.setTextColor(primary?-1:0xff141414);label.setTypeface(Typeface.create("sans-serif-medium",0));label.setPadding(app.dp(10),0,0,0);row.addView(label);
        return row;
    }
    private static void link(Main app,LinearLayout row,String title,String path){
        TextView link=app.text(title,13);
        link.setPadding(app.dp(9),app.dp(8),app.dp(9),app.dp(8));
        link.setTextColor(0xff656560);
        row.addView(link);
        if("privacy".equals(path))link.setOnClickListener(v->PrivacyEntry.policy(app));
        else if("qq".equals(path))link.setOnClickListener(v->PrivacyEntry.support(app));
        else link.setOnClickListener(v->app.startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse("https://gateway.example.invalid/"+path+"/"))));
    }

    static void open(Main app){new EmailCredentials(app).show();}
}
