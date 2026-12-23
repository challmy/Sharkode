package cn.sharkode.mobile;

import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.FrameLayout;

/** Provides a common coordinate space for video, the shark scene and the input deck. */
final class RemoteStage extends ViewGroup {
    private final Main app;
    private final FrameLayout tools;
    private final View ime,watch,expand,attachment,hit,speaker;
    private final android.widget.ImageButton skyButton;
    private final PaperGrid paper;
    private final android.widget.LinearLayout actions, trailing;
    private float manualHeight=-1,dragHeight,dragY;
    private final RecordingHalo halo;

    private final View screen, ocean, deck;
    // While reading, a second finger may land on a key instead of on the picture.
    // End the entire gesture before ViewGroup splits it between the two children.
    private boolean discardUntilUp;
    @Override public boolean dispatchTouchEvent(MotionEvent event){
        int action=event.getActionMasked();
        if(action==MotionEvent.ACTION_DOWN)discardUntilUp=false;
        if(discardUntilUp){
            if(action==MotionEvent.ACTION_UP||action==MotionEvent.ACTION_CANCEL)discardUntilUp=false;
            return true;
        }
        if(action==MotionEvent.ACTION_POINTER_DOWN&&app.display!=null&&app.display.reading()){
            discardUntilUp=true;
            MotionEvent cancel=MotionEvent.obtain(event);
            cancel.setAction(MotionEvent.ACTION_CANCEL);
            try{super.dispatchTouchEvent(cancel);}finally{cancel.recycle();}
            return true;
        }
        return super.dispatchTouchEvent(event);
    }
    private TranscriptBalloon balloon;
    void balloon(TranscriptBalloon next){
        if(balloon!=null)removeView(balloon);
        balloon=next;
        if(next!=null)addView(next);
    }

    RemoteStage(Main app, FrameLayout screen, View ocean, View deck) {
        super(app);
        setClipChildren(false);
        this.app=app;
        this.screen=screen;
        this.ocean=ocean;
        this.deck=deck;
        addView(ocean);
        paper=new PaperGrid(app);addView(paper,0);
        addView(screen);
        halo=new RecordingHalo(app);addView(halo);
        addView(deck);
        tools=new FrameLayout(app);addView(tools);addView(app.message);
        actions=new android.widget.LinearLayout(app);actions.setGravity(android.view.Gravity.CENTER_VERTICAL);
        tools.addView(actions,new FrameLayout.LayoutParams(-2,-1,android.view.Gravity.LEFT));
        trailing=new android.widget.LinearLayout(app);
        trailing.setGravity(android.view.Gravity.CENTER_VERTICAL);
        tools.addView(trailing,new FrameLayout.LayoutParams(-2,-1,android.view.Gravity.RIGHT));
        ime=app.iconButton(actions,"keys","手机输入法",app::manualInput);
        watch=app.iconButton(actions,"bell","需要我时提醒",()->TaskAlerts.configure(app));
        expand=app.iconButton(actions,"expand_view","全屏查看",app.fullscreen::request);
        attachment=app.iconButton(actions,"paperclip","添加附件",app::files);
        speaker=app.iconButton(trailing,"output_off","收听电脑声音",app.speaker::toggle);
        skyButton=(android.widget.ImageButton)app.iconButton(trailing,"sky_sparkles","语音控制",this::toggleSky);
        skyButton.setBackground(null);
        skyButton.setOnTouchListener((v,event)->{
            if(event.getActionMasked()==android.view.MotionEvent.ACTION_DOWN)app.sky.primeChoice();
            return false;
        });
        FrameLayout grip=new FrameLayout(app);hit=grip;
        tools.addView(hit,new FrameLayout.LayoutParams(app.dp(72),-1,android.view.Gravity.CENTER));
        View glow=new View(app);
        android.graphics.drawable.GradientDrawable wash=new android.graphics.drawable.GradientDrawable();
        wash.setGradientType(android.graphics.drawable.GradientDrawable.RADIAL_GRADIENT);
        wash.setGradientRadius(app.dp(17));wash.setColors(new int[]{0x633daefa,0x303dbafa,0x003dbafa});
        glow.setBackground(wash);glow.setScaleX(2.1f);glow.setAlpha(0f);
        grip.setClipChildren(false);grip.addView(glow,new FrameLayout.LayoutParams(app.dp(34),app.dp(34),android.view.Gravity.CENTER));
        View handle=new View(app);handle.setBackground(app.rounded(0x73181818,3));grip.addView(handle,new FrameLayout.LayoutParams(app.dp(44),app.dp(4),android.view.Gravity.CENTER));
        hit.setContentDescription("调整窗口高度");hit.setOnTouchListener((v,e)->{
            switch(e.getActionMasked()){
                case android.view.MotionEvent.ACTION_DOWN:snapped=false;
                    v.getParent().requestDisallowInterceptTouchEvent(true);
                    glow.animate().alpha(1).setDuration(150).start();
                    handle.setBackground(app.rounded(0xb3181818,3));handle.animate().scaleX(1.28f).scaleY(1.4f).setDuration(120).start();dragHeight=screen.getHeight();dragY=e.getRawY();return true;
                case android.view.MotionEvent.ACTION_MOVE:float raw=dragHeight+e.getRawY()-dragY;
                    float natural=getWidth()*(float)app.h/Math.max(1,app.w);
                    int max=getHeight()-tools.getHeight()-(app.keyboard?app.dp(253):deck.getMeasuredHeight());
                    boolean near=natural<=max && Math.abs(raw-natural)<=app.dp(snapped?16:9);
                    if(near&&!snapped)app.haptic(v,android.view.HapticFeedbackConstants.CLOCK_TICK);
                    if(near!=snapped)handle.setBackground(app.rounded(near?0xff1883d5:0xb3181818,3));
                    snapped=near;manualHeight=near?-1:Math.max(app.dp(70),Math.min(max,raw));requestLayout();return true;
                case android.view.MotionEvent.ACTION_CANCEL:
                case android.view.MotionEvent.ACTION_UP:
                    glow.animate().alpha(0).setDuration(220).start();
                    snapped=false;handle.setBackground(app.rounded(0x73181818,3));
                    handle.animate().scaleX(1).scaleY(1).setDuration(180).start();return true;
                default:return true;
            }
        });
    }
    private void toggleSky(){app.sky.toggle(skyButton);}
    void glyphs(){
        updateSymbol(speaker,app.speaker.enabled()?"output_on":"output_off",app.speaker.enabled()?"关闭电脑声音":"收听电脑声音");
        ((android.widget.ImageButton)speaker).setColorFilter(!app.speaker.enabled()?0xff18181a:app.speaker.ready()?0xff5856d6:0xffb46f10);
        String label=app.sky.title();
        String symbol=app.sky.windows||(app.sky.enabled&&!app.sky.pilot)?"sky_sparkles":"pilot_outline";
        if(!(label+symbol).equals(skyButton.getTag())){
            skyButton.setImageResource(app.drawableId(symbol));
            skyButton.setTag(label+symbol);skyButton.setContentDescription(label);
            skyButton.setColorFilter(app.sky.enabled?0xff5856d6:0xff18181a);
        }
        boolean watched=TaskAlerts.watched(app);
        updateSymbol(watch,watched?"bell_active":"bell",watched?"已开启任务提醒":"需要我时提醒");
        updateSymbol(attachment,app.attachments.uploading>0?"upload":"paperclip",app.attachments.uploading>0?"正在上传附件":"添加附件");
    }
    private void updateSymbol(View item,String icon,String label){
        if(icon.equals(item.getTag()))return;
        boolean animate=item.getTag()!=null&&item.isShown();
        item.setTag(icon);item.setContentDescription(label);
        ((android.widget.ImageButton)item).setImageResource(app.drawableId(icon));
        if(animate){item.setScaleX(.78f);item.setScaleY(.78f);item.animate().scaleX(1).scaleY(1).alpha(1).setDuration(210).setInterpolator(new android.view.animation.OvershootInterpolator(1.4f)).start();}
    }
    private android.widget.LinearLayout editor;
    private android.widget.EditText draft;
    private boolean editing,animatingIme,seenIme,snapped;
    private int inset;
    boolean editing(){return editing;}
    // The preview starts at the stage origin. Only use space outside keys and tools.
    int readingTop(float imageBottom,int height,int gap){
        int y=(int)Math.ceil(imageBottom)+gap;
        int bottom=full!=null?screen.getHeight():editing?editor.getTop():deckTop;
        if(tools.isShown()&&y+height>tools.getTop())y=Math.max(y,tools.getBottom()+gap);
        return y+height+gap<=bottom?y:-1;
    }
    int readingBottom(){
        return horizontal&&tools.isShown()?tools.getTop():screen.getHeight();
    }
    void resetTarget(){
        if(editing)finishEditing();
        if(draft!=null)draft.setText("");
        manualHeight=-1;snapped=false;app.display.reset();
    }
    void editOnPhone(){
        if(editing){dismissPhone();return;}
        if(editor==null){
            editor=new android.widget.LinearLayout(app);
            editor.setGravity(android.view.Gravity.CENTER_VERTICAL);
            editor.setPadding(app.dp(6),0,app.dp(6),0);
            editor.setBackground(StationSheet.chip(app,0xf7ffffff,24));
            android.widget.ImageButton hide=new android.widget.ImageButton(app);
            hide.setContentDescription("收起手机输入法");hide.setImageResource(app.drawableId("collapse_keys"));
            hide.setPadding(0,0,0,0);hide.setBackground(StationSheet.chip(app,0,22));
            hide.setOnClickListener(v->dismissPhone());editor.addView(hide,app.dp(44),app.dp(44));
            draft=new android.widget.EditText(app);
            draft.setSingleLine(true);draft.setBackground(null);draft.setTextSize(16);
            draft.setHint("输入到电脑");draft.setHintTextColor(0xff828286);draft.setTextColor(0xff191919);
            draft.setPadding(app.dp(10),0,app.dp(6),0);
            draft.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_SEND|android.view.inputmethod.EditorInfo.IME_FLAG_NO_EXTRACT_UI);
            draft.setOnEditorActionListener((v,id,e)->{
                if(id!=android.view.inputmethod.EditorInfo.IME_ACTION_SEND)return false;
                if(e==null||e.getAction()==android.view.KeyEvent.ACTION_DOWN&&e.getRepeatCount()==0)submitText();
                return true;
            });
            editor.addView(draft,new android.widget.LinearLayout.LayoutParams(0,-1,1));
            android.widget.TextView send=app.text("输入",14);
            send.setTextColor(0xffffffff);send.setBackground(StationSheet.chip(app,0xff141414,18));
            send.setOnClickListener(v->submitText());
            editor.addView(send,new android.widget.LinearLayout.LayoutParams(app.dp(58),app.dp(36)));
            addView(editor);
        }
        app.releaseCommand();
        editing=true;seenIme=false;inset=0;
        editor.bringToFront();editor.setVisibility(VISIBLE);editor.setAlpha(0);
        editor.animate().alpha(1).setDuration(180).start();
        deck.setVisibility(INVISIBLE);requestLayout();
        draft.requestFocus();
        draft.post(()->{if(editing&&draft.isAttachedToWindow())app.getSystemService(android.view.inputmethod.InputMethodManager.class).showSoftInput(draft,0);});
    }
    private void submitText(){
        String text=draft.getText().toString();
        if(text.isEmpty())return;
        if(text.getBytes(java.nio.charset.StandardCharsets.UTF_8).length>4096 || text.codePoints().anyMatch(Character::isISOControl)){
            app.note("请分段输入，单次不超过 4096 字节，且不含换行或制表符");return;
        }
        if(app.paused||app.frame.isEmpty()||!app.inputEnabled){app.note("请先连接电脑并开启远程控制");return;}
        app.gesture("manualText",text);
    }
    void textAccepted(String value){
        if(draft!=null&&draft.getText().toString().equals(value))draft.setText("");
    }
    void switchOffPhone(){
        // Preserve unsent text. The IME animation may report a zero inset later.
        if(!editing)return;
        dismissPhone();
        finishEditing();
    }
    void dismissPhone(){
        app.getSystemService(android.view.inputmethod.InputMethodManager.class).hideSoftInputFromWindow(draft.getWindowToken(),0);
        if(!seenIme)finishEditing();
    }
    private void finishEditing(){
        if(!editing)return;
        editing=false;inset=0;seenIme=false;draft.clearFocus();editor.setVisibility(GONE);
        if(full!=null){requestLayout();app.root.requestApplyInsets();return;}
        deck.setVisibility(VISIBLE);deck.setAlpha(0);deck.animate().alpha(1).setDuration(180).start();
        requestLayout();app.root.requestApplyInsets();
    }
    void keyboardInset(int px,boolean progressFrame){
        if(!editing || (animatingIme&&!progressFrame))return;
        if(px>0)seenIme=true;
        if(px==0 && seenIme&&!animatingIme){finishEditing();return;}
        if(inset!=px){inset=px;requestLayout();}
    }
    @android.annotation.TargetApi(30)
    void followKeyboard(View root){
        root.setWindowInsetsAnimationCallback(new android.view.WindowInsetsAnimation.Callback(0){
            public void onPrepare(android.view.WindowInsetsAnimation a){
                if((a.getTypeMask()&android.view.WindowInsets.Type.ime())!=0)animatingIme=true;
            }
            public android.view.WindowInsets onProgress(android.view.WindowInsets i,java.util.List<android.view.WindowInsetsAnimation> active){
                if(animatingIme)apply(i);return i;
            }
            private void apply(android.view.WindowInsets i){
                if(i!=null)keyboardInset(Math.max(0,i.getInsets(android.view.WindowInsets.Type.ime()).bottom-i.getInsets(android.view.WindowInsets.Type.systemBars()).bottom),true);
            }
            public void onEnd(android.view.WindowInsetsAnimation a){
                if((a.getTypeMask()&android.view.WindowInsets.Type.ime())!=0){animatingIme=false;apply(root.getRootWindowInsets());}
            }
        });
    }
    void recording(boolean active){halo.active(active);}

    private static int exact(int n){return MeasureSpec.makeMeasureSpec(Math.max(0,n),MeasureSpec.EXACTLY);}
    private FrameLayout full;
    void fullscreen(FrameLayout next){
        if(modeMotion!=null)modeMotion.cancel();
        if(full!=null)removeView(full);
        full=next;
        if(full!=null)addView(full);
        for(View child:new View[]{ocean,paper,tools,deck}){
            if(full!=null)child.setVisibility(INVISIBLE);
            else if(child!=ocean||app.getPreferences(0).getBoolean("swimming",true))child.setVisibility(VISIBLE);
        }
        if(balloon!=null)balloon.setAlpha(full==null?1:0);
        app.message.bringToFront();requestLayout();
    }
    private int split, deckTop;
    private boolean horizontal;
    private android.animation.ValueAnimator modeMotion;
    private float progress=1;
    private int previousHeight,previousTop,previousLeft,previousWidth;
    private final android.graphics.Paint surfacePaint=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG|android.graphics.Paint.FILTER_BITMAP_FLAG);
    private android.widget.LinearLayout outgoing;

    void switchMode(){
        if(!app.watching())return;
        app.releaseCommand();
        if(editing){dismissPhone();return;}
        if(modeMotion!=null)modeMotion.cancel();
        previousWidth=deck.getWidth();previousHeight=deck.getHeight();previousTop=deck.getTop();previousLeft=deck.getLeft();
        if(previousHeight>0 && previousWidth>0 && android.animation.ValueAnimator.areAnimatorsEnabled()){
            // Keep the previous controls as views so text and icons stay sharp throughout the morph.
            outgoing=app.column();outgoing.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
            outgoing.setDescendantFocusability(FOCUS_BLOCK_DESCENDANTS);
            while(app.lower.getChildCount()>0){
                View item=app.lower.getChildAt(0);app.lower.removeViewAt(0);outgoing.addView(item);
            }
            addView(outgoing,0);outgoing.measure(exact(previousWidth),exact(previousHeight));
            outgoing.layout(previousLeft,previousTop,previousLeft+previousWidth,previousTop+previousHeight);
        }
        manualHeight=-1;app.keyboard=!app.keyboard;app.dock();
        if(outgoing==null)return;
        progress=0;modeMotion=android.animation.ValueAnimator.ofFloat(0,1);modeMotion.setDuration(420);
        modeMotion.setInterpolator(k->(float)(1-(1+7*k)*Math.exp(-7*k))/.992705f);
        modeMotion.addUpdateListener(a->{progress=Math.min(1,(Float)a.getAnimatedValue());deck.setAlpha(progress);outgoing.setAlpha(1-progress);invalidate();});
        modeMotion.addListener(new android.animation.AnimatorListenerAdapter(){
            @Override public void onAnimationEnd(android.animation.Animator a){if(outgoing!=null)removeView(outgoing);outgoing=null;deck.setAlpha(1);progress=1;invalidate();}
        });modeMotion.start();
    }
    @Override protected boolean drawChild(android.graphics.Canvas c,View child,long time){
        if(outgoing!=null&&child==outgoing)return false;
        if(child!=deck || outgoing==null)return super.drawChild(c,child,time);
        int save=c.save();
        float top=previousTop+(deck.getTop()-previousTop)*progress;
        float left=previousLeft+(deck.getLeft()-previousLeft)*progress;
        float extent=app.keyboard?progress:1-progress;
        float bottom=previousTop+previousHeight+(deck.getBottom()-previousTop-previousHeight)*progress;
        float width=previousWidth+(deck.getWidth()-previousWidth)*progress;
        float inset=app.dp(7)*(1-extent);
        float radius=app.dp(32)-app.dp(10)*extent;
        float crown=top+inset,base=bottom-app.dp(8)*(1-extent);
        surfacePaint.setColor(android.graphics.Color.argb((int)(255-158*extent),(int)(15+240*extent),(int)(15+240*extent),(int)(17+238*extent)));
        c.drawRoundRect(left+inset,crown,left+width-inset,base,radius,radius,surfacePaint);
        c.clipRect(left,top,left+width,bottom);
        int old=c.save();c.translate(left-previousLeft,top-previousTop);
        super.drawChild(c,outgoing,time);c.restoreToCount(old);
        c.translate(left-deck.getLeft(),top-deck.getTop());
        boolean result=super.drawChild(c,child,time);c.restoreToCount(save);
        return result;
    }
    @Override protected void onDetachedFromWindow(){if(modeMotion!=null)modeMotion.cancel();super.onDetachedFromWindow();}

    @Override protected void onMeasure(int widthSpec,int heightSpec){
        int width=MeasureSpec.getSize(widthSpec),height=MeasureSpec.getSize(heightSpec);
        if(full!=null){
            app.display.resizing(false);
            int usable=editing?Math.max(1,height-inset-app.dp(54)):height;
            if(editing)editor.measure(exact(width),exact(app.dp(54)));
            screen.measure(exact(width),exact(usable));full.measure(exact(width),exact(usable));
            app.message.measure(MeasureSpec.makeMeasureSpec(Math.max(0,width-app.dp(32)),MeasureSpec.AT_MOST),MeasureSpec.makeMeasureSpec(height,MeasureSpec.AT_MOST));
            setMeasuredDimension(width,height);return;
        }
        boolean keys=app.watching() && app.keyboard;
        int deckWidth=StageSizing.deckWidth(width,height,getResources().getDisplayMetrics().density,keys,app.watching());
        horizontal=keys&&deckWidth<width;
        app.ocean.setFrosted(keys);
        boolean toolbar=app.watching()&&!horizontal;
        tools.setVisibility(app.watching()&&!editing?VISIBLE:GONE);ime.setVisibility(keys&&!horizontal?VISIBLE:GONE);
        skyButton.setVisibility(app.sky.available()?VISIBLE:GONE);
        expand.setVisibility(app.fullscreen.available()?VISIBLE:GONE);
        glyphs();watch.setVisibility(!keys&&!Main.isDisplay(app.target)?VISIBLE:GONE);
        // Keep a central touch target even with keyboard, attachments and Skydive visible.
        int toolbarWidth=horizontal?width-deckWidth:width;
        int count=0;
        for(View v:new View[]{ime,watch,expand,attachment,speaker,skyButton})if(v.getVisibility()==VISIBLE)count++;
        int item=Math.min(app.dp(44),Math.max(app.dp(30),(toolbarWidth-app.dp(56))/Math.max(1,count)));
        for(View v:new View[]{ime,watch,expand,attachment,speaker,skyButton}){
            if(v.getLayoutParams().width!=item){v.getLayoutParams().width=item;v.requestLayout();}
        }
        hit.getLayoutParams().width=Math.max(app.dp(44),Math.min(app.dp(72),toolbarWidth-item*count));
        int toolHeight=toolbar?app.dp(40):0;tools.measure(exact(horizontal?width-deckWidth:width),exact(app.watching()?app.dp(40):0));
        int left=app.root.getPaddingLeft(),right=app.root.getPaddingRight();
        int bottom=editing?0:app.root.getPaddingBottom();
        halo.measure(exact(width+left+right),exact(Math.min(app.dp(330),height+bottom)));
        int desiredScreen=app.watching()?Math.round(width*(float)app.h/Math.max(1,app.w)):0;
        if(manualHeight>=0&&!horizontal)desiredScreen=Math.max(app.dp(70),Math.round(manualHeight));
        if(keys){
            int target=horizontal?height:StageSizing.keyboardHeight(height-toolHeight,desiredScreen,app.dp(70),app.dp(253));
            deck.measure(exact(deckWidth),exact(target));
        }else{
            deck.measure(exact(deckWidth),MeasureSpec.makeMeasureSpec(height,MeasureSpec.AT_MOST));
        }
        deckTop=height-deck.getMeasuredHeight();
        if(balloon!=null&&balloon.getVisibility()==VISIBLE)balloon.measure(exact(deckWidth),MeasureSpec.makeMeasureSpec(Math.max(0,deckTop),MeasureSpec.AT_MOST));
        split=horizontal?width-deckWidth:width;
        int screenHeight=horizontal?height:Math.max(0,keys?deckTop-toolHeight:Math.min(desiredScreen,deckTop-toolHeight));
        int baseHeight=screenHeight;
        if(editing){
            editor.measure(exact(width),exact(app.dp(48)));
            screenHeight=Math.min(desiredScreen,Math.max(0,height-inset-app.dp(60)));
        }
        app.display.resizing(!editing&&!horizontal&&manualHeight>=0);
        screen.measure(exact(split),exact(screenHeight));
        int scene=height+getTop();
        int oceanHeight=horizontal?height:Math.max(0,height-baseHeight-toolHeight);
        if(!app.watching()){
            int top=Math.max(0,Math.round(scene*(app.email.isEmpty()?.16f:.11f))-getTop());
            oceanHeight=Math.max(0,Math.min(Math.round(scene*.60f),deckTop-top+app.dp(22)));
        }
        ocean.measure(exact(horizontal?deckWidth:width),exact(oceanHeight));
        app.message.measure(MeasureSpec.makeMeasureSpec(Math.max(0,width-app.dp(32)),MeasureSpec.AT_MOST),MeasureSpec.makeMeasureSpec(height,MeasureSpec.AT_MOST));
        paper.setVisibility(app.watching()?VISIBLE:GONE);paper.measure(exact((horizontal?deckWidth:width)+right+(horizontal?0:left)),exact(Math.max(0,(horizontal?height:height-screenHeight)+bottom)));
        setMeasuredDimension(width,height);
    }
    @Override protected void onLayout(boolean changed,int l,int t,int r,int b){
        int w=r-l,h=b-t,sh=screen.getMeasuredHeight();
        if(full!=null){
            screen.layout(0,0,w,sh);full.layout(0,0,w,sh);
            if(editing)editor.layout(0,sh,w,sh+editor.getMeasuredHeight());
            int x=(w-app.message.getMeasuredWidth())/2;
            app.message.layout(x,app.dp(12),x+app.message.getMeasuredWidth(),app.dp(12)+app.message.getMeasuredHeight());
            return;
        }
        screen.layout(0,0,split,sh);int toolsY=horizontal?Math.max(0,sh-tools.getMeasuredHeight()):sh;tools.layout(0,toolsY,tools.getMeasuredWidth(),toolsY+tools.getMeasuredHeight());
        // A narrow keyboard toolbar must not put the height handle on the star.
        int rightEdge=tools.getWidth()-trailing.getWidth();
        int gripLeft=StageSizing.gripLeft(tools.getWidth(),actions.getRight(),rightEdge,hit.getWidth());
        hit.setVisibility(!horizontal&&gripLeft>=0?VISIBLE:INVISIBLE);
        hit.setTranslationX(gripLeft-hit.getLeft());
        int left=app.root.getPaddingLeft(),right=app.root.getPaddingRight(),bottom=editing?0:app.root.getPaddingBottom();
        halo.layout(-left,h+bottom-halo.getMeasuredHeight(),w+right,h+bottom);
        if(editing){
            int top=Math.max(0,h-inset-app.dp(54));
            editor.layout(0,top,w,top+editor.getMeasuredHeight());
        }
        if(balloon!=null&&balloon.getVisibility()==VISIBLE){
            int x=(w-balloon.getMeasuredWidth())/2;
            balloon.layout(x,deckTop-balloon.getMeasuredHeight(),x+balloon.getMeasuredWidth(),deckTop);
        }
        int noteX=(w-app.message.getMeasuredWidth())/2;
        int noteY=Math.max(0,(app.watching()?sh:deckTop)-app.dp(12)-app.message.getMeasuredHeight());
        app.message.layout(noteX,noteY,w-noteX,noteY+app.message.getMeasuredHeight());
        int oceanTop=!app.watching()?Math.round((h+getTop())*(app.email.isEmpty()?.16f:.11f))-getTop():horizontal?0:sh+tools.getMeasuredHeight();
        if(!app.watching())oceanTop=Math.max(0,oceanTop);ocean.layout(horizontal?split:0,oceanTop,w,oceanTop+ocean.getMeasuredHeight());
        paper.layout(horizontal?split:-left,horizontal?0:sh,w+right,h+bottom);int deckX=horizontal?split:(w-deck.getMeasuredWidth())/2;
        deck.layout(deckX,deckTop,deckX+deck.getMeasuredWidth(),h);
    }
}
