package cn.sharkode.mobile;

import android.app.AlertDialog;
import android.graphics.Typeface;
import android.graphics.Color;
import android.view.*;
import android.widget.*;
import org.json.*;
import java.nio.charset.StandardCharsets;
import java.util.UUID;

final class VoiceDock {
    final Main app;
    private TextView talk;
    private TranscriptBalloon transcript;
    private String draft="", slot="", partial="";
    private JSONObject pending;
    private boolean sending, cancelOnRelease;
    private float startY;
    private boolean holding;
    private long capture;
    private LiveVoice recorder;

    VoiceDock(Main app){this.app=app;}
    String slot(){return "draft/"+app.email+"/"+app.host.deviceId()+"/"+app.target;}
    void restore(){
        if(slot.equals(slot()))return;
        cancelRecording();
        slot=slot();draft="";pending=null;sending=false;
        try{
            JSONObject stored=Session.read(app,slot);
            if(stored!=null){draft=stored.optString("text");pending=stored.optJSONObject("pending");}
        }catch(Exception e){app.note("无法读取窗口草稿");}
    }
    private boolean save(){
        try{Session.save(app,slot,Main.obj("text",draft,"pending",pending));return true;}
        catch(Exception e){app.note("无法保存窗口草稿");return false;}
    }
    void mount(LinearLayout parent){
        restore();
        transcript=new TranscriptBalloon(app,this::edit,this::discard);
        app.stage.balloon(transcript);
        transcript.show(draft,recorder==null);
        LinearLayout actions=app.row(parent);actions.setTransitionName("voice.actions");
        boolean split=!draft.isEmpty();
        int h=app.dp(app.getResources().getConfiguration().orientation==2?50:64);
        actions.setPadding(0,app.dp(7),0,app.dp(8));actions.setGravity(Gravity.CENTER);
        LinearLayout left=new LinearLayout(app);left.setGravity(Gravity.CENTER);
        left.setBackground(shell());
        actions.addView(left,new LinearLayout.LayoutParams(split?0:app.dp(h==app.dp(50)?148:188),h,split?1:0));
        talk=new TalkButton();talk.setText("按住说话");talk.setTextSize(18);talk.setIncludeFontPadding(false);
        talk.setGravity(Gravity.CENTER);talk.setTypeface(null,Typeface.BOLD);talk.setTextColor(-1);
        left.addView(talk,new LinearLayout.LayoutParams(0,h,1));
        talk.setTransitionName("voice.talk");bindMic(talk);
        if(split){
            View divider=new View(app);divider.setBackgroundColor(0x42ffffff);left.addView(divider,app.dp(1),app.dp(19));
            ImageButton edit=icon("keys","用键盘编辑");edit.setOnClickListener(v->edit());left.addView(edit,Math.max(app.dp(50),h-app.dp(2)),h);
            actions.addView(new View(app),Math.round(h*.23f),1);
            ImageButton send=icon("send",sending?"发送中":"发送");send.setBackground(shell());
            send.setTransitionName("voice.send");send.setOnClickListener(v->send());
            send.setAlpha(sending?.55f:1);actions.addView(send,Math.max(app.dp(74),Math.round(h*1.35f)),h);
        }
    }
    private android.graphics.drawable.Drawable shell(){
        android.graphics.drawable.GradientDrawable ink=new android.graphics.drawable.GradientDrawable(android.graphics.drawable.GradientDrawable.Orientation.TL_BR,new int[]{0xff171719,0xff09090a,0xff121213});
        ink.setCornerRadius(app.dp(34));ink.setStroke(app.dp(1),0x66ffffff);return ink;
    }
    private ImageButton icon(String name,String title){
        ImageButton b=new ImageButton(app);b.setImageResource(app.drawableId(name));b.setColorFilter(Color.WHITE);
        b.setBackground(null);b.setContentDescription(title);b.setEnabled(!sending);return b;
    }
    void bindMic(View mic){
        mic.setOnClickListener(v->{if(recorder==null)start(mic);else if(holding)release();});
        mic.setOnTouchListener((v,e)->{
            switch(e.getActionMasked()){
                case MotionEvent.ACTION_DOWN:
                    if(recorder==null){startY=e.getRawY();start(mic);}
                    return true;
                case MotionEvent.ACTION_MOVE:
                case MotionEvent.ACTION_UP:
                    if(!holding)return true;
                    boolean cancel=startY-e.getRawY()>app.dp(cancelOnRelease?32:48);
                    if(cancel!=cancelOnRelease){
                        cancelOnRelease=cancel;
                        feedback(cancel);
                        app.haptic(mic,HapticFeedbackConstants.CLOCK_TICK);
                    }
                    if(e.getActionMasked()==MotionEvent.ACTION_UP)release();
                    return true;
                case MotionEvent.ACTION_CANCEL:
                    if(holding)cancelRecording();
                    return true;
            }
            return true;
        });
    }
    String preview(){return recording()?partial:draft;}
    String hint(){return !holding?"正在转写…":cancelOnRelease?"松开取消":"正在听… · 上滑取消";}
    boolean sending(){return sending;}
    private void refresh(){
        if(app.fullscreen.active())app.fullscreen.voiceChanged();
        else app.dock();
    }
    private final class TalkButton extends TextView {
        private final android.graphics.Paint ink=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
        private final int[] idle={4,7,11,17,12,8,4};
        private final float[] recent=new float[7];private long last;
        TalkButton(){super(app);ink.setColor(-1);}
        private final VoiceGravity gravity=new VoiceGravity();
    private final int effect=appPref();
    private int appPref(){return ((Main)getContext()).getPreferences(0).getInt("voiceEffect",0);}
    @Override protected void onDraw(android.graphics.Canvas canvas){
            if(gravity.draw(this,canvas,getText().toString(),false,level(),holding,effect))return;
            super.onDraw(canvas);
            float scale=getResources().getDisplayMetrics().density*1.12f;
            float half=getPaint().measureText(getText().toString())/2;
            float offset=half+app.dp(draft.isEmpty()?12:9),bar=2.3f*scale,step=4.3f*scale;
            if(2*(offset+step*6+bar)>getWidth())return;
            long now=android.os.SystemClock.uptimeMillis();
            if(recorder!=null&&now-last>=45){System.arraycopy(recent,1,recent,0,6);recent[6]=level();last=now;}
            for(int n=0;n<7;n++){
                float h=(recorder==null?idle[n]:4+23*recent[n])*scale;
                for(int side=-1;side<=1;side+=2){
                    float mid=getWidth()*.5f+side*(offset+n*step+bar/2),y=getHeight()*.5f;
                    canvas.drawRoundRect(mid-bar/2,y-h/2,mid+bar/2,y+h/2,bar/2,bar/2,ink);
                }
            }
            if(recorder!=null&&android.animation.ValueAnimator.areAnimatorsEnabled())postInvalidateDelayed(45);
        }
    }
    boolean recording(){return holding||recorder!=null;}
    float level(){return recorder==null?0:recorder.level;}
    private void feedback(boolean cancel){
        if(app.fullscreen.active()){app.fullscreen.voiceChanged();return;}
        talk.setText(cancel?"松开取消":"上滑取消");
        if(talk.getParent() instanceof View)((View)talk.getParent()).setBackgroundTintList(android.content.res.ColorStateList.valueOf(cancel?0xffc03938:0xff292931));
        float scale=cancel?.94f:.97f;
        talk.animate().scaleX(scale).scaleY(scale).setDuration(120).start();
        app.stage.recording(true);
    }
    private void idle(){
        holding=false;cancelOnRelease=false;
        if(app.fullscreen.active()){app.fullscreen.voiceChanged();return;}
        if(talk==null)return;
        talk.setText("按住说话");if(talk.getParent() instanceof View)((View)talk.getParent()).setBackgroundTintList(null);
        talk.animate().scaleX(1f).scaleY(1f).setDuration(150).start();
        transcript.show(draft,!sending);
    }
    private void release(){
        if(cancelOnRelease){cancelRecording();return;}
        holding=false;app.stage.recording(false);recorder.finish();
        if(app.fullscreen.active())app.fullscreen.voiceChanged();else talk.setText("正在转写…");
    }
    void cancelRecording(){
        if(app.stage!=null)app.stage.recording(false);
        capture++;
        // Never remove the active touch target while ViewGroup is dispatching UP or CANCEL.
        if(recorder!=null){recorder.cancel();recorder=null;idle();}
    }
    private void start(View mic){
        if(sending||recorder!=null||!slot.equals(slot())||!app.allowVoice())return;
        app.speaker.stop();
        String original=draft,owner=slot;long id=++capture;
        recorder=new LiveVoice((text,done,error)->{
            if(capture!=id||!owner.equals(slot()))return;
            if(error){app.note(text);}
            else if(!text.isEmpty()){
                partial=original.isEmpty()?text:original+" "+text;
                if(app.fullscreen.active())app.fullscreen.voiceChanged();
                else transcript.listen(original,partial,talk);
            }
            if(done){
                app.stage.recording(false);recorder=null;holding=false;
                if(!error)animateActions();
                if(!error&&!text.isEmpty()){draft=partial;pending=null;save();}
                refresh();
            }
        });
        partial=original;holding=true;cancelOnRelease=false;feedback(false);app.haptic(mic,HapticFeedbackConstants.LONG_PRESS);
        if(!app.fullscreen.active())transcript.show(original.isEmpty()?"正在听…":original,false);
        recorder.start(app.host.voiceToken());
    }
    void use(String text){
        restore();if(sending)return;cancelRecording();draft=text;pending=null;save();app.keyboard=false;refresh();
    }
    private void animateActions(){
        if(app.fullscreen.active()||app.keyboard||!app.getPreferences(0).getBoolean("sendMotion",true)||!android.animation.ValueAnimator.areAnimatorsEnabled()||!app.lower.isLaidOut())return;
        android.transition.TransitionSet transition=new android.transition.TransitionSet();
        transition.addTransition(new android.transition.ChangeBounds()).addTransition(new android.transition.Fade());
        transition.setDuration(380);transition.setInterpolator(new android.view.animation.PathInterpolator(.2f,.82f,.26f,1));
        android.transition.TransitionManager.beginDelayedTransition(app.lower,transition);
    }
    void discard(){
        if(sending||recorder!=null||draft.isEmpty()||!slot.equals(slot()))return;
        try{
            SentHistory.append(app,app.email,UUID.randomUUID().toString(),draft,app.computer,app.targetName()+" · 已清除");
            Session.save(app,slot,Main.obj("text",""));
        }catch(Exception e){app.temporaryNote("未能存档，已保留草稿");return;}
        draft="";pending=null;animateActions();refresh();app.temporaryNote("草稿已清除，可在发送记录找回");
    }
    void edit(){
        if(sending||recorder!=null)return;
        StationSheet sheet=new StationSheet(app,"编辑指令");
        EditText input=app.field(sheet.body,"输入指令",android.text.InputType.TYPE_CLASS_TEXT|android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        input.setText(draft);input.setSelection(input.length());
        String owner=slot;
        sheet.commit("完成",()->{if(!owner.equals(slot)||!owner.equals(slot())||sending||recording())return;String edited=input.getText().toString().trim();if(!edited.equals(draft)){animateActions();draft=edited;pending=null;save();refresh();}});
        sheet.show();
    }
    void send(){
        if(sending||recording()||draft.isEmpty()||!slot.equals(slot()))return;
        if(draft.getBytes(StandardCharsets.UTF_8).length>12000){app.note("指令过长，请编辑后再发送");return;}
        if(app.frame.isEmpty()||app.paused||!app.inputEnabled){app.note("请等待电脑可接收输入后再发送");return;}
        HostClient destination=app.host;String owner=slot,body=draft,account=app.email,computer=app.computer,window=app.targetName();
        try{
            if(pending==null||!app.instance.equals(pending.optString("instance")))
                pending=Main.obj("id",UUID.randomUUID().toString(),"instance",app.instance,"frame",app.frame,
                    "gesture",Main.obj("type",Main.obj("_0",draft,"_1",true)));
            if(!save())return;
            JSONObject action=pending; sending=true;refresh();
            app.network.execute(()->{
                Exception error=null;
                try{destination.handle("remote",Main.obj("control",Main.obj("_0",action)));}
                catch(Exception e){error=e;}
                final Exception failure=error;
                app.main.post(()->{
                    if(app.isDestroyed())return;
                    boolean current=owner.equals(slot())&&owner.equals(slot);
                    try{
                        JSONObject stored=Session.read(app,owner);
                        if(stored!=null&&stored.optJSONObject("pending")!=null&&action.getString("id").equals(stored.getJSONObject("pending").optString("id"))){
                            if(failure==null){SentHistory.append(app,account,action.getString("id"),body,computer,window);stored.put("text","");stored.remove("pending");}
                            else if(failure instanceof HostClient.Rejected)stored.remove("pending");
                            Session.save(app,owner,stored);
                            if(current){draft=stored.optString("text",body);pending=stored.optJSONObject("pending");}
                        }
                    }catch(Exception e){if(current)app.note("无法保存指令回执");}
                    if(current){sending=false;if(failure==null){if(draft.isEmpty()&&transcript!=null&&!app.fullscreen.active()&&!app.keyboard)transcript.depart();animateActions();}refresh();if(failure!=null)app.note(failure instanceof HostClient.Rejected?failure.getMessage():"未收到电脑确认。草稿已保留，请先查看原窗口。");}
                });
            });
        }catch(Exception e){sending=false;app.note("无法准备发送，请重试");}
    }
}
