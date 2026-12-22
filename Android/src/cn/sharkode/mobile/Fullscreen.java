package cn.sharkode.mobile;

import android.graphics.Color;
import android.os.Build;
import android.view.*;
import android.widget.*;

/** Keep the Surface and the current peer attached while changing the workspace geometry. */
final class Fullscreen {
    private final Main app;
    private FrameLayout overlay;
    private InputDeck keys;
    private View keyboardButton,phoneButton,qualityButton;
    boolean available(){return app.target!=null&&!app.target.isEmpty();}
    private boolean canControl(){return app.inputEnabled&&app.pointerPad&&!app.frame.isEmpty();}
    private LinearLayout buttons,bubble,actions;
    private View microphone;
    private TextView more;
    private PopupMenu menu;
    void speakerChanged(){
        if(more!=null)more.setTextColor(!app.speaker.enabled()?0xff191919:app.speaker.ready()?0xff5856d6:0xffb46f10);
    }
    private void showMore(){
        if(!active()||app.voiceDock.recording()||app.sky.active)return;
        menu=new PopupMenu(app,more);
        Menu items=menu.getMenu();
        items.add(0,1,0,"文件传输");
        items.add(0,2,1,"手机输入法").setEnabled(canControl());
        if(app.sky.available())items.add(0,3,2,app.sky.title()).setEnabled(canControl());
        items.add(0,4,3,app.speaker.enabled()?"关闭电脑声音":"收听电脑声音");
        menu.setOnMenuItemClickListener(item->{
            if(!active())return true;
            if(item.getItemId()==3||item.getItemId()==4)app.haptic(more,HapticFeedbackConstants.CLOCK_TICK);
            switch(item.getItemId()){
                case 1:app.files();break;
                case 2:if(keys!=null)closeKeys();app.stage.editOnPhone();voiceChanged();break;
                case 3:app.sky.toggle(more);break;
                case 4:app.speaker.toggle();break;
            }
            return true;
        });
        menu.setOnDismissListener(popup->menu=null);
        menu.show();
    }
    private TextView preview,hint,send;
    private ScrollView scroll;
    private float dockX,dockY;
    private boolean skyMode;
    void updateControls(){
        if(!active())return;
        if(skyMode!=app.sky.enabled)mountMic();
        boolean enabled=canControl();
        int visibility=enabled?View.VISIBLE:View.GONE;
        if(keyboardButton.getVisibility()!=visibility){
            keyboardButton.setVisibility(visibility);
            phoneButton.setVisibility(visibility);
            microphone.setVisibility(visibility);
            if(!enabled){
                if(keys!=null)toggleKeys();
                app.voiceDock.cancelRecording();
                app.sky.stop();
            }
            voiceChanged();
        }
    }
    private android.graphics.drawable.GradientDrawable glass(int radius){
        android.graphics.drawable.GradientDrawable surface=new android.graphics.drawable.GradientDrawable(
            android.graphics.drawable.GradientDrawable.Orientation.TL_BR,new int[]{0xf4ffffff,0xd7edf2f8,0xf2fafaf9});
        surface.setCornerRadius(app.dp(radius));
        surface.setStroke(app.dp(1),0xd0ffffff);
        return surface;
    }
    private View handle(){
        View grip=new View(app){
            final android.graphics.Paint dots=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
            protected void onDraw(android.graphics.Canvas c){
                dots.setColor(0xaa17191a);
                for(int i=-1;i<=1;i++)for(int j:new int[]{-1,1})
                    c.drawCircle(getWidth()*.5f+j*app.dp(4),getHeight()*.5f+i*app.dp(7),app.dp(2),dots);
            }
        };
        grip.setContentDescription("移动工具栏");
        grip.setOnTouchListener(new View.OnTouchListener(){
            float offsetX,offsetY,originalX,originalY;
            public boolean onTouch(View v,MotionEvent e){
                if(!active())return false;
                switch(e.getActionMasked()){
                    case MotionEvent.ACTION_DOWN:
                        offsetX=e.getRawX()-buttons.getX();offsetY=e.getRawY()-buttons.getY();
                        originalX=dockX;originalY=dockY;return true;
                    case MotionEvent.ACTION_CANCEL:
                        dockX=originalX;dockY=originalY;place();return true;
                    case MotionEvent.ACTION_MOVE:
                    case MotionEvent.ACTION_UP:
                        dockX=FloatingPlacement.fraction(e.getRawX()-offsetX,overlay.getWidth(),buttons.getWidth(),app.dp(10));
                        dockY=FloatingPlacement.fraction(e.getRawY()-offsetY,overlay.getHeight(),buttons.getHeight(),app.dp(10));
                        place();
                        if(e.getActionMasked()==MotionEvent.ACTION_UP)
                            app.getPreferences(0).edit().putFloat("fullscreen.dock.x",dockX).putFloat("fullscreen.dock.y",dockY).apply();
                }
                return true;
            }
        });
        return grip;
    }
    private void mountMic(){
        if(microphone!=null)buttons.removeView(microphone);
        skyMode=app.sky.enabled;
        if(skyMode)microphone=app.sky.floating();
        else{
            ImageButton mic=new ImageButton(app);
            mic.setImageResource(app.drawableId("voice_wave"));mic.setContentDescription("按住说话");
            mic.setBackground(app.rounded(0xff161618,24));mic.setPadding(0,0,0,0);
            mic.setScaleType(ImageView.ScaleType.CENTER_INSIDE);
            app.voiceDock.bindMic(mic);microphone=mic;
        }
        buttons.addView(microphone,1,new LinearLayout.LayoutParams(app.dp(48),app.dp(48)));
        microphone.setVisibility(canControl()?View.VISIBLE:View.GONE);
        voiceChanged();
    }
    private TextView action(String label,Runnable handler){
        TextView button=app.text(label,15);button.setOnClickListener(v->handler.run());
        actions.addView(button,new LinearLayout.LayoutParams(0,app.dp(42),1));
        return button;
    }
    private void mountReview(){
        bubble=new LinearLayout(app);bubble.setOrientation(LinearLayout.VERTICAL);bubble.setClickable(true);
        bubble.setBackground(glass(20));bubble.setElevation(app.dp(5));
        int inset=app.dp(12);bubble.setPadding(inset,inset,inset,inset);
        hint=app.text("",13);hint.setGravity(Gravity.START);hint.setTextColor(0xff5e6064);
        bubble.addView(hint,-1,app.dp(24));
        scroll=new ScrollView(app);preview=app.text("",16);preview.setGravity(Gravity.START);
        scroll.addView(preview,-1,-2);bubble.addView(scroll,new LinearLayout.LayoutParams(-1,0,1));
        actions=new LinearLayout(app);bubble.addView(actions,-1,-2);
        action("不发送",app.voiceDock::discard);action("编辑",app.voiceDock::edit);
        send=action("发送",app.voiceDock::send);send.setBackground(app.rounded(0xff171717,22));send.setTextColor(Color.WHITE);
        overlay.addView(bubble,new FrameLayout.LayoutParams(-2,-2,Gravity.LEFT|Gravity.TOP));
    }
    void voiceChanged(){
        if(!active())return;
        VoiceDock voice=app.voiceDock;
        boolean busy=voice.recording();
        if(busy&&keys!=null)closeKeys();
        phoneButton.setEnabled(!busy);qualityButton.setEnabled(!busy);
        keyboardButton.setEnabled(!busy);more.setEnabled(!busy);
        String text=voice.preview();
        boolean visible=canControl()&&!skyMode&&keys==null&&(busy||!text.isEmpty());
        bubble.setVisibility(visible?View.VISIBLE:View.GONE);
        if(!skyMode){
            microphone.setBackgroundTintList(android.content.res.ColorStateList.valueOf(busy?0xffc73436:0xff161618));
            microphone.setEnabled(!voice.sending());
        }
        if(!visible)return;
        hint.setVisibility(busy?View.VISIBLE:View.GONE);
        if(busy)hint.setText(voice.hint());
        actions.setVisibility(busy?View.GONE:View.VISIBLE);
        for(int i=0;i<actions.getChildCount();i++)actions.getChildAt(i).setEnabled(!voice.sending());
        send.setText(voice.sending()?"发送中":"发送");
        if(!text.contentEquals(preview.getText())){
            preview.setText(text);
            ScrollView current=scroll;
            current.post(()->current.fullScroll(View.FOCUS_DOWN));
        }
    }
    private void place(){
        int w=overlay.getWidth(),h=overlay.getHeight(),dw=buttons.getWidth(),dh=buttons.getHeight();
        FloatingPlacement dock=FloatingPlacement.dock(dockX,dockY,w,h,dw,dh,app.dp(10));
        int margin=app.dp(10),size=qualityButton.getWidth();
        int x=FloatingPlacement.qualityLeft(w,h,size,qualityButton.getHeight(),margin,dock.x,dock.y,dw);
        boolean show=x>=0&&keys==null&&!app.stage.editing()&&bubble.getVisibility()!=View.VISIBLE;
        qualityButton.setVisibility(show?View.VISIBLE:View.INVISIBLE);
        if(show){qualityButton.setX(x);qualityButton.setY(margin);}
        buttons.setX(dock.x);buttons.setY(dock.y);
        View panel=keys!=null?keys:bubble;
        if(panel.getVisibility()!=View.VISIBLE||panel.getWidth()==0||panel.getHeight()==0)return;
        FloatingPlacement p=dock.panel(w,h,dw,dh,panel.getWidth(),panel.getHeight(),app.dp(8));
        panel.setPivotX(0);panel.setPivotY(0);panel.setScaleX(p.scale);panel.setScaleY(p.scale);
        panel.setX(p.x);panel.setY(p.y);
    }
    private final class ToolsLayer extends FrameLayout {
        ToolsLayer(){super(app);}
        @Override protected void onMeasure(int width,int height){
            super.onMeasure(width,height);
            int available=Math.max(1,getMeasuredWidth()-app.dp(16));
            if(keys!=null)keys.measure(MeasureSpec.makeMeasureSpec(Math.min(available,app.dp(460)),MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(0,MeasureSpec.UNSPECIFIED));
            if(bubble.getVisibility()==VISIBLE)bubble.measure(MeasureSpec.makeMeasureSpec(Math.min(available,app.dp(340)),MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(app.dp(app.voiceDock.recording()?94:146),MeasureSpec.EXACTLY));
        }
        @Override protected void onLayout(boolean changed,int l,int t,int r,int b){
            super.onLayout(changed,l,t,r,b);
            if(this==overlay)place();
        }
    }
    private boolean checking;
    private int previousUi;
    private Integer previousOrientation;
    Fullscreen(Main app){this.app=app;}
    boolean active(){return overlay!=null;}
    private boolean ready(){
        return available()&&app.watching()&&!app.paused&&!app.frame.isEmpty()&&!app.stage.editing()&&!app.voiceDock.recording();
    }
    void request(){
        if(checking||active())return;
        if(!ready()){Toast.makeText(app,"请等待画面连接，并结束录音或输入",Toast.LENGTH_SHORT).show();return;}
        int run=app.generation;
        HostClient client=app.host;
        checking=true;
        app.network.execute(()->{
            try{
                org.json.JSONObject status=client.post("commerce/status",Main.obj());
                app.main.post(()->{
                    checking=false;
                    if(run!=app.generation||client!=app.host||!ready()||active())return;
                    if(ProBenefits.restricted(status,"FullscreenProOnly")){ProBenefits.show(app,status);return;}
                    enter();
                });
            }catch(Exception e){app.main.post(()->{
                checking=false;
                if(run==app.generation&&!app.paused)app.temporaryNote("无法检查全屏权限，请稍后重试");
            });}
        });
    }
    private void enter(){
        app.sky.stop();app.releaseCommand();
        app.wave.clear();
        app.voiceDock.restore();
        dockX=app.getPreferences(0).getFloat("fullscreen.dock.x",1);
        dockY=app.getPreferences(0).getFloat("fullscreen.dock.y",1);
        overlay=new ToolsLayer();
        // A single transparent trackpad spans video and letterboxing, including
        // the space around the floating keyboard. Never fall through to absolute taps.
        overlay.addView(new InputDeck.Pad(app,app.windowsHost,(kind,args)->{
            if(canControl())app.gesture(kind,args);
        },true),-1,-1);
        mountReview();
        buttons=new LinearLayout(app);buttons.setGravity(Gravity.CENTER_VERTICAL);buttons.setClickable(true);
        buttons.setBackground(glass(29));buttons.setElevation(app.dp(6));
        int inset=app.dp(5);buttons.setPadding(inset,inset,inset,inset);
        buttons.addView(handle(),app.dp(36),app.dp(48));
        phoneButton=app.iconButton(buttons,"keys","手机输入法",()->{
            if(!canControl()||app.voiceDock.recording())return;
            if(keys!=null)closeKeys();
            app.stage.editOnPhone();voiceChanged();
        });
        TextView shortcuts=app.text(app.windowsHost?"Ctrl":"⌘",app.windowsHost?14:22);
        shortcuts.setContentDescription("电脑快捷键");shortcuts.setOnClickListener(v->toggleKeys());
        buttons.addView(shortcuts,app.dp(44),app.dp(48));keyboardButton=shortcuts;
        qualityButton=app.text("画质",14);qualityButton.setBackground(glass(22));
        qualityButton.setOnClickListener(v->app.showQuality(null));
        overlay.addView(qualityButton,new FrameLayout.LayoutParams(app.dp(68),app.dp(44),Gravity.LEFT|Gravity.TOP));
        app.iconButton(buttons,"collapse_view","退出全屏",this::exit);
        more=app.text("•••",16);more.setContentDescription("更多操作");
        more.setOnClickListener(v->showMore());buttons.addView(more,app.dp(42),app.dp(48));speakerChanged();
        overlay.addView(buttons,new FrameLayout.LayoutParams(-2,app.dp(58),Gravity.LEFT|Gravity.TOP));
        mountMic();
        updateControls();
        app.stage.fullscreen(overlay);
        if(app.getPreferences(0).getBoolean("fullscreenLandscape",true) && !app.isInMultiWindowMode()){
            previousOrientation=app.getRequestedOrientation();
            app.setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE);
        }
        for(int i=0;i<app.root.getChildCount();i++){
            View child=app.root.getChildAt(i);
            if(child!=app.stage)child.setVisibility(View.GONE);
        }
        app.root.setBackgroundColor(Color.BLACK);
        app.display.fullscreen(true);
        Window window=app.getWindow();
        previousUi=window.getDecorView().getSystemUiVisibility();
        if(Build.VERSION.SDK_INT>=30){
            WindowInsetsController bars=window.getInsetsController();
            if(bars!=null){
                bars.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
                bars.hide(WindowInsets.Type.systemBars());
            }
        }else window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY|
            View.SYSTEM_UI_FLAG_FULLSCREEN|View.SYSTEM_UI_FLAG_HIDE_NAVIGATION|
            View.SYSTEM_UI_FLAG_LAYOUT_STABLE|View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN|View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
        app.root.requestApplyInsets();
        if(canControl())app.temporaryNote("拖动点阵移动工具栏，三指左右滑切换桌面");
    }
    private void closeKeys(){
        app.releaseCommand();overlay.removeView(keys);keys=null;
    }
    private void toggleKeys(){
        if(keys!=null){closeKeys();voiceChanged();return;}
        if(!canControl()||app.voiceDock.recording())return;
        app.stage.switchOffPhone();
        keys=new InputDeck(app,app.windowsHost,(kind,args)->{if(canControl())app.gesture(kind,args);},false);
        keys.setBackground(glass(22));keys.setClickable(true);
        overlay.addView(keys,new FrameLayout.LayoutParams(-2,-2,Gravity.LEFT|Gravity.TOP));
        voiceChanged();
    }
    boolean back(){
        if(!active())return false;
        if(app.stage.editing())app.stage.dismissPhone();else if(keys!=null)toggleKeys();else exit();
        return true;
    }
    void exit(){
        if(!active())return;
        if(menu!=null)menu.dismiss();
        if(app.stage.editing())app.stage.dismissPhone();
        app.speaker.stop();
        if(keys!=null)closeKeys();
        if(app.voiceDock.recording())app.voiceDock.cancelRecording();
        app.sky.stop();
        app.stage.fullscreen(null);overlay=null;keyboardButton=phoneButton=qualityButton=null;microphone=null;
        buttons=bubble=actions=null;more=preview=hint=send=null;scroll=null;
        if(app.watching()&&!app.sky.enabled&&!app.keyboard)app.dock();
        for(int i=0;i<app.root.getChildCount();i++)app.root.getChildAt(i).setVisibility(View.VISIBLE);
        app.root.setBackgroundColor(0xfff8f7f3);
        app.display.fullscreen(false);
        if(previousOrientation!=null){
            app.setRequestedOrientation(previousOrientation);
            previousOrientation=null;
        }
        Window window=app.getWindow();
        if(Build.VERSION.SDK_INT>=30){
            WindowInsetsController bars=window.getInsetsController();
            if(bars!=null){
                bars.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_DEFAULT);
                bars.show(WindowInsets.Type.systemBars());
            }
        }else window.getDecorView().setSystemUiVisibility(previousUi);
        app.root.requestApplyInsets();
    }
}
