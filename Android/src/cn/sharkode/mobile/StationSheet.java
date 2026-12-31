package cn.sharkode.mobile;

import android.app.Dialog;
import android.content.res.ColorStateList;
import android.graphics.*;

import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.view.*;
import android.widget.*;

/** Shared grouped surface for sheets presented above the remote workspace. */
final class StationSheet extends Dialog {
    final Main app;
    final LinearLayout body;
    final TextView done;
    private final TextView heading;
    private final ScrollView scroll;
    private final LinearLayout shell;
    private final SheetMaterial material;
    private android.animation.ValueAnimator settling;
    private final boolean compact;
    private boolean outside=true;
    java.util.function.Consumer<Boolean> fitKeyboard;
    @Override public void setCancelable(boolean allowed){super.setCancelable(allowed);outside=allowed;}
    private int panelWidth(){
        android.util.DisplayMetrics metrics=app.getResources().getDisplayMetrics();
        int width=app.root.getWidth()>0?app.root.getWidth():metrics.widthPixels;
        return StageSizing.sheetWidth(width,metrics.density,compact);
    }
    private void motion(boolean centered){
        int style=app.getResources().getIdentifier(centered?"StationCenterMotion":"StationMotion","style",app.getPackageName());
        getWindow().setWindowAnimations(android.animation.ValueAnimator.areAnimatorsEnabled()?style:0);
    }
    private float heightLimit=.82f;
    private boolean collapsed;
    private android.animation.ValueAnimator expansion;
    void startHalfHeight(){collapsed=true;heightLimit=.41f;}
    private void expand(){
        if(!collapsed)return;
        collapsed=false;
        expansion=android.animation.ValueAnimator.ofFloat(heightLimit,.82f);
        expansion.setDuration(300);
        expansion.setInterpolator(new android.view.animation.DecelerateInterpolator(2));
        expansion.addUpdateListener(a->{heightLimit=(float)a.getAnimatedValue();scroll.requestLayout();});
        expansion.start();
    }
    @Override protected void onStop(){
        if(expansion!=null){expansion.cancel();expansion=null;}
        super.onStop();
    }


    StationSheet(Main app,String title) {this(app,title,false);}
    StationSheet(Main app,String title,boolean compact) {
        super(app);
        this.app=app;this.compact=compact;
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        shell=app.column();
        android.graphics.drawable.ColorDrawable glass=new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT);
        Window win=getWindow();
        win.setBackgroundDrawable(glass);
        win.setNavigationBarColor(Color.TRANSPARENT);
        win.setNavigationBarDividerColor(Color.TRANSPARENT);
        if(Build.VERSION.SDK_INT>=29)win.setNavigationBarContrastEnforced(false);
        win.setDimAmount(compact?.16f:.28f);
        win.setGravity(Gravity.BOTTOM);
        win.setSoftInputMode(Build.VERSION.SDK_INT>=30?WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING:WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        int width=panelWidth();
        boolean floating=compact||width>0;
        material=new SheetMaterial(app,shell,floating);shell.setBackground(material);
        shell.setPadding(app.dp(18),app.dp(7),app.dp(18),app.dp(12));
        View grip=new View(app);grip.setBackground(app.rounded(0x49696970,3));
        LinearLayout.LayoutParams gp=new LinearLayout.LayoutParams(app.dp(36),app.dp(5));gp.gravity=Gravity.CENTER_HORIZONTAL;
        shell.addView(grip,gp);
        FrameLayout header=new FrameLayout(app);shell.addView(header,-1,app.dp(54));
        TextView label=app.text(title,17);heading=label;label.setTypeface(Typeface.create("sans-serif-medium",0));
        label.setSingleLine(true);label.setEllipsize(android.text.TextUtils.TruncateAt.END);
        FrameLayout.LayoutParams centered=new FrameLayout.LayoutParams(-1,-1);centered.setMargins(app.dp(65),0,app.dp(65),0);header.addView(label,centered);
        done=app.text("完成",15);done.setBackground(chip(app,0xecffffff,20));
        header.addView(done,new FrameLayout.LayoutParams(app.dp(59),app.dp(36),Gravity.END|Gravity.CENTER_VERTICAL));
        if(compact)header.setVisibility(View.GONE);
        done.setOnClickListener(v->dismiss());
        if(title.equals("添加附件")||title.equals("设置"))done.setVisibility(View.GONE);
        View.OnTouchListener drag=new View.OnTouchListener(){
            float start;
            public boolean onTouch(View v,MotionEvent e){
                if(e.getActionMasked()==MotionEvent.ACTION_DOWN){if(settling!=null)settling.cancel();start=e.getRawY()-shell.getTranslationY();return true;}
                if(e.getActionMasked()==MotionEvent.ACTION_MOVE && start-e.getRawY()>app.dp(12))expand();
                float delta=Math.max(0,e.getRawY()-start);
                if(e.getActionMasked()==MotionEvent.ACTION_MOVE)move(delta);
                if(e.getActionMasked()==MotionEvent.ACTION_UP||e.getActionMasked()==MotionEvent.ACTION_CANCEL){
                    settle(delta>app.dp(70)&&e.getActionMasked()==MotionEvent.ACTION_UP);
                }
                return true;
            }
        };
        if(!compact||"邮箱登录".equals(title)){header.setOnTouchListener(drag);shell.setOnTouchListener(drag);}
        scroll=new ScrollView(app){
            float downX,downY;
            boolean dragging,eligible,expanding;
            final int slop=ViewConfiguration.get(app).getScaledTouchSlop();
            @Override public boolean dispatchTouchEvent(MotionEvent event){
                int action=event.getActionMasked();
                if(action==MotionEvent.ACTION_DOWN){
                    dragging=false;expanding=false;
                    eligible=(!compact||"邮箱登录".equals(title))&&!canScrollVertically(-1);
                    downX=event.getRawX();downY=event.getRawY();
                }
                float dy=event.getRawY()-downY;
                if(expanding)return true;
                if(collapsed && action==MotionEvent.ACTION_MOVE && dy < -slop
                        && -dy>Math.abs(event.getRawX()-downX) && !dragging && event.getPointerCount()==1){
                    MotionEvent cancel=MotionEvent.obtain(event);
                    cancel.setAction(MotionEvent.ACTION_CANCEL);
                    super.dispatchTouchEvent(cancel);cancel.recycle();
                    expanding=true;expand();return true;
                }
                if(!dragging&&eligible&&action==MotionEvent.ACTION_MOVE){
                    if(dy < -slop||Math.abs(event.getRawX()-downX)>slop||event.getPointerCount()!=1)eligible=false;
                    if(eligible&&dy>slop){
                        MotionEvent cancel=MotionEvent.obtain(event);
                        cancel.setAction(MotionEvent.ACTION_CANCEL);
                        super.dispatchTouchEvent(cancel);cancel.recycle();
                        if(settling!=null)settling.cancel();
                        dragging=true;
                    }
                }
                if(!dragging)return super.dispatchTouchEvent(event);
                if(action==MotionEvent.ACTION_MOVE)move(Math.max(0,dy-slop));
                if(action==MotionEvent.ACTION_UP||action==MotionEvent.ACTION_CANCEL){
                    dragging=false;settle(action==MotionEvent.ACTION_UP&&dy>app.dp(70));
                }
                return true;
            }
            @Override protected void onMeasure(int w,int h){
                int cap=(int)((app.root.getHeight()>0?app.root.getHeight():app.getResources().getDisplayMetrics().heightPixels)*heightLimit);
                super.onMeasure(w,MeasureSpec.makeMeasureSpec(Math.min(MeasureSpec.getSize(h),cap),MeasureSpec.AT_MOST));
            }
        };
        scroll.setVerticalScrollBarEnabled(false);
        body=app.column();body.setPadding(0,app.dp(6),0,app.dp(12));scroll.addView(body);shell.addView(scroll);
        shell.setFocusableInTouchMode(true);
        FrameLayout bounds=new FrameLayout(app);
        int gap=floating?app.dp(8):0;
        boolean centerPanel=compact&&width>0;
        motion(centerPanel);
        shell.setClickable(true);
        bounds.setOnClickListener(v->{if(outside)cancel();});
        bounds.addView(shell,new FrameLayout.LayoutParams(width,-2,centerPanel?Gravity.CENTER:Gravity.BOTTOM|Gravity.CENTER_HORIZONTAL));
        bounds.setPadding(gap,gap,gap,gap);
        setContentView(bounds);
        win.setLayout(-1,-1);
        win.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS);
        win.setStatusBarColor(Color.TRANSPARENT);
        win.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR|View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
        if(Build.VERSION.SDK_INT>=30){
            win.setDecorFitsSystemWindows(false);
            WindowManager.LayoutParams params=win.getAttributes();
            params.setFitInsetsTypes(0);
            win.setAttributes(params);
            win.getDecorView().setOnApplyWindowInsetsListener((view,insets)->{
                android.graphics.Insets safe=insets.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout());
                int keyboard=insets.getInsets(WindowInsets.Type.ime()).bottom;
                int bottom=floating?Math.max(safe.bottom,keyboard):keyboard;
                bounds.setPadding(gap+safe.left,gap+safe.top,gap+safe.right,gap+bottom);
                boolean tight=fitKeyboard!=null&&keyboard>0&&app.root.getHeight()-keyboard-safe.top<app.dp(380);
                if(fitKeyboard!=null)grip.setVisibility(tight?View.GONE:View.VISIBLE);
                shell.setPadding(app.dp(18),app.dp(tight?3:7),app.dp(18),app.dp(tight?4:12)+(floating||keyboard>0?0:safe.bottom));
                if(fitKeyboard!=null)fitKeyboard.accept(tight);
                return insets;
            });
        }
    }

    private void move(float dy){
        shell.setTranslationY(dy);
        material.invalidateSelf();
        getWindow().setDimAmount((compact?.16f:.28f)*Math.max(0,1-dy/Math.max(1,shell.getHeight())));
    }
    private void settle(boolean close){
        if(close&&!outside)close=false;
        settling=android.animation.ValueAnimator.ofFloat(shell.getTranslationY(),close?((View)shell.getParent()).getHeight()-shell.getTop()+app.dp(12):0);
        settling.setDuration(close?200:320);
        settling.setInterpolator(close?new android.view.animation.AccelerateInterpolator(1.1f):
            new android.view.animation.PathInterpolator(.18f,.86f,.22f,1f));
        settling.addUpdateListener(a->move((float)a.getAnimatedValue()));
        if(close)settling.addListener(new android.animation.AnimatorListenerAdapter(){
            boolean cancelled;
            public void onAnimationCancel(android.animation.Animator a){cancelled=true;}
            public void onAnimationEnd(android.animation.Animator a){
                if(!cancelled&&isShowing()){getWindow().setWindowAnimations(0);dismiss();}
            }
        });
        settling.start();
    }
    @Override public void onAttachedToWindow(){
        super.onAttachedToWindow();
        getWindow().getDecorView().requestApplyInsets();
        shell.post(material::sample);
    }
    @Override public void onDetachedFromWindow(){
        if(settling!=null)settling.cancel();
        material.clear();
        super.onDetachedFromWindow();
    }
    private static StationSheet compact(Main app,String title,String message){
        StationSheet dialog=new StationSheet(app,title,true);
        dialog.shell.getChildAt(0).setVisibility(View.GONE);dialog.motion(true);
        int width=Math.min(app.dp(340),app.getResources().getDisplayMetrics().widthPixels-app.dp(20));
        dialog.shell.setLayoutParams(new FrameLayout.LayoutParams(width,-2,Gravity.CENTER));
        if(!title.isEmpty()){TextView label=app.text(title,17);label.setTypeface(null,Typeface.BOLD);label.setPadding(0,app.dp(10),0,app.dp(10));dialog.body.addView(label);}
        if(message!=null){TextView detail=app.text(message,15);detail.setPadding(app.dp(6),0,app.dp(6),app.dp(14));dialog.body.addView(detail);}
        return dialog;
    }
    private static float ease(float t){
        t=Math.min(1,Math.max(0,t));
        return t*t*(3-2*t);
    }
    private static void dissolveChoice(View item,boolean selected,float t,float blur){
        float haze=selected?ease((t-.52f)/.48f):ease(t/.69f);
        float scale=selected?1-.14f*ease(t/.26f)+.23f*ease((t-.26f)/.38f):1;
        item.setScaleX(scale);item.setScaleY(scale);item.setAlpha(1-haze);
        if(Build.VERSION.SDK_INT>=31 && haze>0 && haze<1){
            float radius=Math.max(.5f,haze*blur);
            item.setRenderEffect(RenderEffect.createBlurEffect(radius,radius,Shader.TileMode.DECAL));
        }
    }
    static void voiceModes(Main app,View source,java.util.function.BiConsumer<Boolean,PointF> select,Runnable cancel){
        Dialog dialog=new Dialog(app,android.R.style.Theme_Translucent_NoTitleBar);
        Window window=dialog.getWindow();
        window.setWindowAnimations(0);
        window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
        window.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS);
        window.setStatusBarColor(Color.TRANSPARENT);
        window.setNavigationBarColor(Color.TRANSPARENT);
        if(Build.VERSION.SDK_INT>=29){
            window.setNavigationBarContrastEnforced(false);
            window.setStatusBarContrastEnforced(false);
        }
        window.getDecorView().setSystemUiVisibility(app.getWindow().getDecorView().getSystemUiVisibility());
        FrameLayout stage=new FrameLayout(app);
        int size=Math.min(app.dp(90),Math.min(app.getResources().getDisplayMetrics().widthPixels*235/1000,
            app.getResources().getDisplayMetrics().heightPixels*23/100));
        int span=Math.min(app.dp(170),app.getResources().getDisplayMetrics().widthPixels*43/100);
        View halo=new View(app);
        SheetMaterial mist=new SheetMaterial(app,halo,true);
        mist.useVoiceMask();
        halo.setBackground(mist);
        dialog.setOnDismissListener(d->mist.clear());
        dialog.setOnShowListener(d->mist.sample());
        stage.addView(halo,new FrameLayout.LayoutParams(Math.round(span*3.2f),Math.round(size*3.65f),Gravity.CENTER));
        dialog.setOnCancelListener(d->cancel.run());
        stage.setOnClickListener(v->dialog.cancel());
        LinearLayout row=new LinearLayout(app);
        row.setGravity(Gravity.CENTER);
        stage.addView(row,new FrameLayout.LayoutParams(-2,-2,Gravity.CENTER));
        row.setClipChildren(false);
        stage.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob)->{
            row.setTranslationY((b-t)*.13f);
            halo.setTranslationY((b-t)*.13f);
        });
        for(boolean isPilot:new boolean[]{false,true}){
            LinearLayout button=new LinearLayout(app);
            button.setOrientation(LinearLayout.VERTICAL);button.setGravity(Gravity.CENTER);
            VoiceMark medal=new VoiceMark(app,isPilot,size);
            button.setOnClickListener(v->{
                app.haptic(v,HapticFeedbackConstants.CLOCK_TICK);
                // Capture the symbol, not the label, before the dialog window disappears.
                PointF badge=WindowWave.centerInRoot(medal,app.root);
                Runnable finish=()->{
                    if(!dialog.isShowing())return;
                    dialog.dismiss();
                    select.accept(isPilot,badge);
                };
                if(!android.animation.ValueAnimator.areAnimatorsEnabled()){finish.run();return;}
                long deadline=android.os.SystemClock.uptimeMillis()+160;
                stage.setOnClickListener(null);
                stage.setClickable(false);
                dialog.setCancelable(false);
                halo.animate().cancel();
                for(int i=0;i<row.getChildCount();i++){
                    View item=row.getChildAt(i);
                    item.setClickable(false);
                    item.setOnClickListener(null);
                    item.animate().cancel();
                }
                android.animation.ValueAnimator exit=android.animation.ValueAnimator.ofFloat(0,1);
                exit.setDuration(140);
                exit.setInterpolator(new android.view.animation.LinearInterpolator());
                exit.addUpdateListener(anim->{
                    float t=anim.getAnimatedFraction();
                    halo.setAlpha(1-t);
                    for(int i=0;i<row.getChildCount();i++){
                        View item=row.getChildAt(i);
                        dissolveChoice(item,item==v,t,app.dp(12));
                    }
                });
                exit.start();
                app.main.postAtTime(finish,deadline);
            });
            medal.setCameraDistance(size/0.38f);
            button.setClipChildren(false);
            button.addView(medal,size,size);
            TextView name=app.text(isPilot?"Pilot":"SkyDive",16);
            name.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));
            name.setTextColor(Color.WHITE);name.setPadding(0,app.dp(12),0,0);
            name.setShadowLayer(app.dp(3),0,app.dp(1),0x77000000);
            name.setSingleLine();name.setAutoSizeTextTypeUniformWithConfiguration(11,16,1,android.util.TypedValue.COMPLEX_UNIT_SP);
            name.setGravity(Gravity.CENTER);button.addView(name,-1,app.dp(34));
            row.addView(button,span,-2);
        }
        if(android.animation.ValueAnimator.areAnimatorsEnabled()){
            stage.getViewTreeObserver().addOnPreDrawListener(new ViewTreeObserver.OnPreDrawListener(){
                public boolean onPreDraw(){
                    stage.getViewTreeObserver().removeOnPreDrawListener(this);
                    int[] start=new int[2],end=new int[2];
                    source.getLocationOnScreen(start);
                    float x=start[0]+source.getWidth()*.5f,y=start[1]+source.getHeight()*.5f;
                    android.view.animation.Interpolator ease=new android.view.animation.PathInterpolator(.18f,.61f,.28f,1.035f);
                    halo.getLocationOnScreen(end);
                    float baseline=halo.getTranslationY();
                    halo.setTranslationX(x-end[0]-halo.getWidth()*.5f);
                    halo.setTranslationY(baseline+y-end[1]-halo.getHeight()*.5f);
                    halo.setScaleX(.21f);halo.setScaleY(.21f);halo.setAlpha(0);
                    halo.animate().translationX(0).translationY(baseline).scaleX(1).scaleY(1).alpha(1)
                        .setDuration(640).setInterpolator(ease);
                    for(int i=0;i<2;i++){
                        LinearLayout button=(LinearLayout)row.getChildAt(i);
                        View logo=button.getChildAt(0),name=button.getChildAt(1);
                        logo.getLocationOnScreen(end);
                        button.setPivotX(button.getWidth()*.5f);button.setPivotY(size*.5f);
                        button.setTranslationX(x-end[0]-size*.5f);button.setTranslationY(y-end[1]-size*.5f);
                        button.setScaleX(.21f);button.setScaleY(.21f);
                        button.animate().translationX(0).translationY(0).scaleX(1).scaleY(1).setDuration(640).setInterpolator(ease);
                        VoiceMark mark=(VoiceMark)logo;
                        float angle=i==0?360:-360;
                        mark.turn(angle);
                        android.animation.ValueAnimator rotation=android.animation.ValueAnimator.ofFloat(angle,0);
                        rotation.setDuration(640);rotation.setInterpolator(ease);
                        rotation.addUpdateListener(anim->mark.turn((float)anim.getAnimatedValue()));
                        rotation.start();
                        name.setAlpha(0);name.animate().alpha(1).setDuration(640).setInterpolator(ease);
                    }
                    return true;
                }
            });
        }
        dialog.setContentView(stage);
        dialog.show();
    }
    static void confirm(Main app,String title,String message,String accept,boolean destructive,Runnable action,Runnable cancel){
        StationSheet dialog=compact(app,title,message);
        LinearLayout buttons=app.row(dialog.body);buttons.setGravity(Gravity.CENTER);
        TextView back=app.text("取消",16);back.setBackground(chip(app,0xaeffffff,22));buttons.addView(back,new LinearLayout.LayoutParams(0,app.dp(44),1));back.setOnClickListener(v->dialog.cancel());
        buttons.addView(new View(app),app.dp(8),1);
        TextView yes=app.text(accept,16);yes.setTextColor(destructive?0xffb53530:-1);yes.setBackground(chip(app,destructive?0xaeffffff:0xff171718,22));
        buttons.addView(yes,new LinearLayout.LayoutParams(0,app.dp(44),1));yes.setOnClickListener(v->{dialog.dismiss();action.run();});
        if(cancel!=null)dialog.setOnCancelListener(d->cancel.run());
        dialog.show();
    }
    void hideHeader(){((View)heading.getParent()).setVisibility(View.GONE);}
    void search(String hint,java.util.function.Consumer<String> filter){
        hideHeader();
        EditText input=new EditText(app);
        input.setHint(hint);input.setTextSize(16);input.setTextColor(0xff191919);
        input.setHintTextColor(0xff737376);input.setSingleLine(true);
        input.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_SEARCH);
        input.setOnEditorActionListener((v,id,e)->{
            if(id!=android.view.inputmethod.EditorInfo.IME_ACTION_SEARCH)return false;
            app.getSystemService(android.view.inputmethod.InputMethodManager.class).hideSoftInputFromWindow(input.getWindowToken(),0);return true;
        });
        input.setPadding(app.dp(13),0,app.dp(13),0);
        input.setBackground(app.rounded(0x13767680,17));app.rowIcon(input,"magnify",0xff747476);
        LinearLayout.LayoutParams size=new LinearLayout.LayoutParams(-1,app.dp(42));
        size.setMargins(0,app.dp(16),0,app.dp(9));shell.addView(input,2,size);
        input.setOnFocusChangeListener((v,on)->{if(on)expand();});
        input.addTextChangedListener(new android.text.TextWatcher(){
            public void beforeTextChanged(CharSequence s,int start,int count,int after){}
            public void onTextChanged(CharSequence s,int start,int before,int count){}
            public void afterTextChanged(android.text.Editable s){
                filter.accept(s.toString().trim().toLowerCase(java.util.Locale.ROOT));scroll.scrollTo(0,0);
            }
        });
        shell.requestFocus();
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN|(Build.VERSION.SDK_INT>=30?WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING:WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE));
    }
    void navigationPage(String title){
        if(!title.equals("设置")){
        TextView large=app.text(title,32);large.setGravity(Gravity.START);large.setTypeface(Typeface.create("sans-serif",Typeface.BOLD));
        large.setPadding(app.dp(5),0,0,app.dp(12));body.addView(large,0);
        }else ((View)heading.getParent()).getLayoutParams().height=app.dp(30);
        heading.setAlpha(0);
        scroll.setOnScrollChangeListener((View v,int x,int y,int ox,int oy)->heading.setAlpha(Math.max(0,Math.min(1,(y-app.dp(12))/(float)app.dp(24)))));
    }
    void commit(String title,Runnable action){
        done.setText(title);done.setOnClickListener(v->{dismiss();action.run();});
    }
    static RippleDrawable chip(Main app,int color,int radius){
        return new RippleDrawable(ColorStateList.valueOf(0x19181718),app.rounded(color,radius),null);
    }
    LinearLayout group(){
        LinearLayout g=app.column();g.setBackground(app.rounded(0xdfffffff,18));g.setClipToOutline(true);
        LinearLayout.LayoutParams lp=new LinearLayout.LayoutParams(-1,-2);lp.bottomMargin=app.dp(13);
        body.addView(g,lp);return g;
    }
    void divide(LinearLayout g){
        View line=new View(app);line.setBackgroundColor(0x25585860);
        LinearLayout.LayoutParams lp=new LinearLayout.LayoutParams(-1,1);lp.leftMargin=app.dp(16);g.addView(line,lp);
    }
    TextView action(LinearLayout group,String title,int color,Runnable callback){
        if(group.getChildCount()>0)divide(group);
        TextView row=app.text(title,16);row.setTextColor(color);row.setGravity(Gravity.START|Gravity.CENTER_VERTICAL);
        row.setPadding(app.dp(16),app.dp(10),app.dp(16),app.dp(10));row.setMinHeight(app.dp(48));row.setBackground(chip(app,Color.TRANSPARENT,0));
        group.addView(row,-1,-2);row.setOnClickListener(v->callback.run());return row;
    }
    Switch toggle(LinearLayout group,String title,boolean checked){
        if(group.getChildCount()>0)divide(group);
        Switch s=new Switch(app);s.setText(title);s.setTextSize(16);s.setTextColor(0xff171719);s.setMinHeight(app.dp(49));
        s.setPadding(app.dp(16),0,app.dp(14),0);s.setSwitchMinWidth(app.dp(50));s.setSplitTrack(false);
        GradientDrawable track=app.rounded(-1,16);track.setSize(app.dp(48),app.dp(30));
        GradientDrawable thumb=app.rounded(-1,15);thumb.setSize(app.dp(26),app.dp(26));thumb.setStroke(1,0x22000000);
        s.setTrackDrawable(track);s.setThumbDrawable(new android.graphics.drawable.InsetDrawable(thumb,app.dp(2)));
        s.setTrackTintList(null);s.setThumbTintList(null);track.setTintList(new ColorStateList(new int[][]{{android.R.attr.state_checked},{}},new int[]{0xff34c759,0xffd7d7db}));
        s.setChecked(checked);group.addView(s,-1,-2);return s;
    }
}
