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
    private View keyboardButton,phoneButton;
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
        items.add(0,2,0,"画质    "+app.activeQuality());
        items.add(0,6,0,direct()?"切换为触摸板":"切换为直接触控").setEnabled(canControl());
        if(app.getPreferences(0).getBoolean("loupe",false))items.add(0,5,0,"局部放大");
        items.add(0,1,0,"文件传输");

        if(app.sky.available())items.add(0,3,2,app.sky.title()).setEnabled(canControl());
        items.add(0,4,3,app.speaker.enabled()?"关闭电脑声音":"收听电脑声音");
        menu.setOnMenuItemClickListener(item->{
            if(!active())return true;
            if(item.getItemId()==3||item.getItemId()==4)app.haptic(more,HapticFeedbackConstants.CLOCK_TICK);
            switch(item.getItemId()){
                case 6:
                    center.end();touch.cancel();pointer.stop();
                    tablet=!tablet;
                    app.getPreferences(0).edit().putBoolean("fullscreen.direct",tablet).apply();
                    app.display.fit();updateControls();place();
                    app.temporaryNote(tablet?"点按画面，长按拖动。横屏可用侧边鼠标":"滑动移动指针，双指滚动");
                    break;
                case 5:
                    if(keys!=null)closeKeys();
                    voiceChanged();
                    ((ToolsLayer)overlay).readNext=true;
                    app.temporaryNote("在画面上按住滑动查看，松手结束");
                    break;
                case 1:app.files();break;
                case 2:app.showQuality(null);break;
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
    private PointerLayer pointer;
    private InputDeck.Pad center;
    private final DirectSurface touch=new DirectSurface();
    private boolean tablet;
    boolean direct(){return tablet&&active();}
    private final class DirectSurface implements View.OnTouchListener,Runnable {
        private final android.graphics.RectF frame=new android.graphics.RectF();
        private boolean tracking,drag,consumed;
        private int epoch;
        private float x,y;
        private boolean valid(){
            return direct()&&canControl()&&!app.paused&&epoch==app.generation&&app.display!=null
                &&frame.equals(app.display.image)&&overlay.hasWindowFocus();
        }
        void cancel(){
            app.main.removeCallbacks(this);
            if(drag&&epoch==app.generation)app.gesture("padRelative","dragUp",0d,0d);
            tracking=drag=false;consumed=true;
        }
        private void send(String cmd,float px,float py){
            double u=Math.max(0,Math.min(1,(px-frame.left)/frame.width()));
            double v=Math.max(0,Math.min(1,(py-frame.top)/frame.height()));
            if("click".equals(cmd)){
                app.display.pointAt(u,v);
                app.gesture(cmd,u,v);
            }
            else app.gesture("padRelative",cmd,u,v);
        }
        public void run(){
            if(!tracking||!valid()){cancel();return;}
            if(!drag){drag=true;send("dragDownTo",x,y);app.haptic(center,HapticFeedbackConstants.LONG_PRESS);}
            else app.gesture("padRelative","dragMove",0d,0d);
            app.main.postDelayed(this,500);
        }
        public boolean onTouch(View v,MotionEvent e){
            if(!direct())return false;
            int a=e.getActionMasked();
            if(a==MotionEvent.ACTION_DOWN){
                cancel();epoch=app.generation;frame.set(app.display.image);
                x=e.getX();y=e.getY();
                tracking=valid()&&frame.contains(x,y)&&!pointer.holding()&&!pointer.pad.state.active();
                if(tracking)app.main.postAtTime(this,e.getDownTime()+350);
                return true;
            }
            if(!tracking)return consumed;
            if(!valid()||a==MotionEvent.ACTION_CANCEL){cancel();return true;}
            if(a==MotionEvent.ACTION_POINTER_DOWN){
                boolean handoff=!drag;
                cancel();
                if(handoff){
                    // Let the existing full-screen pad own pinch, scroll and three-finger gestures.
                    MotionEvent first=MotionEvent.obtain(e.getDownTime(),e.getEventTime(),MotionEvent.ACTION_DOWN,x,y,0);
                    center.onTouchEvent(first);first.recycle();consumed=false;return false;
                }
                return true;
            }
            if(a==MotionEvent.ACTION_MOVE||a==MotionEvent.ACTION_UP){
                if(drag)send("dragMoveTo",e.getX(),e.getY());
                else if(Math.hypot(e.getX()-x,e.getY()-y)>center.slop){cancel();return true;}
                else if(a==MotionEvent.ACTION_UP)send("click",x,y);
                if(a==MotionEvent.ACTION_UP)cancel();
            }
            return true;
        }
    }
    private int homePadWidth,homePadHeight;
    void rememberPad(int width,int height){homePadWidth=width;homePadHeight=height;}
    int sideRail(int w,int h){
        return direct()&&w>h&&w>=app.dp(360) ? Math.min((w-app.dp(224))/2,Math.min(app.dp(118),Math.max(app.dp(76),Math.round(w*.115f)))):0;
    }
    private int dockMargin(int w,int h,int dw){
        return Math.min(sideRail(w,h),Math.max(0,(w-dw)/2-app.dp(10)));
    }
    void fitPointer(){if(pointer!=null)pointer.position();}
    void cancelInput(){
        touch.cancel();
        if(center!=null)center.end();
        if(pointer!=null)pointer.stop();
    }
    void updateControls(){
        if(!active())return;
        if(skyMode!=app.sky.enabled)mountMic();
        if(!canControl()||app.paused)cancelInput();
        if(pointer!=null)pointer.controlsChanged();
        boolean enabled=canControl();
        int visibility=enabled?View.VISIBLE:View.GONE;
        if(keyboardButton.getVisibility()!=visibility){
            keyboardButton.setVisibility(visibility);phoneButton.setVisibility(visibility);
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
                        int gap=dockMargin(overlay.getWidth(),overlay.getHeight(),buttons.getWidth());
                        dockX=FloatingPlacement.fraction(e.getRawX()-offsetX,overlay.getWidth(),buttons.getWidth(),app.dp(10)+gap);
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
    private final class PointerLayer extends ViewGroup {
        private final SidePad pad;
        private final int referenceWidth,referenceHeight;
        private final TextView left,right;
        private boolean offered;
        private int epoch=-1;
        PointerLayer(){
            super(app);
            setMotionEventSplittingEnabled(true);
            int shortEdge=Math.min(app.root.getWidth(),app.root.getHeight());
            referenceWidth=homePadWidth>0?homePadWidth:Math.max(app.dp(160),shortEdge-app.dp(44));
            referenceHeight=Math.max(app.dp(160),homePadHeight);
            pad=new SidePad();
            addView(pad);
            left=key("左键","click");right=key("右键","secondary");
            controlsChanged();
        }
        private boolean allowed(){
            return direct()&&app.paired&&canControl()&&keys==null&&bubble.getVisibility()!=View.VISIBLE
                    &&!app.paused&&!app.stage.editing();
        }
        void controlsChanged(){
            boolean next=allowed();
            if(offered==next&&epoch==app.generation)return;
            stop();
            left.cancelPendingInputEvents();right.cancelPendingInputEvents();
            left.setPressed(false);right.setPressed(false);
            epoch=app.generation;offered=next;position();
        }
        private View pressedKey;
        boolean holding(){return pressedKey!=null||pad.state.dragging();}
        private final Runnable heartbeat=new Runnable(){
            public void run(){
                if(pressedKey==null)return;
                if(!allowed()||epoch!=app.generation||!isShown()||!hasWindowFocus()){release();return;}
                app.gesture("padRelative","dragMove",0d,0d);
                postDelayed(this,500);
            }
        };
        private void release(){
            removeCallbacks(heartbeat);
            if(pressedKey==null)return;
            pressedKey.setPressed(false);pressedKey=null;
            if(epoch==app.generation)app.gesture("padRelative","dragUp",0d,0d);
        }
        void stop(){release();pad.stop();}
        @Override protected void onDetachedFromWindow(){stop();super.onDetachedFromWindow();}
        private TextView key(String title,String command){
            TextView view=app.text(title,14);
            view.setGravity(Gravity.CENTER);view.setSingleLine(true);
            view.setAutoSizeTextTypeUniformWithConfiguration(11,14,1,android.util.TypedValue.COMPLEX_UNIT_DIP);
            view.setTextColor(Color.WHITE);
            view.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
            android.graphics.drawable.Drawable mouse=app.getDrawable(app.drawableId("side_mouse")).mutate();
            if(command.equals("secondary")){
                mouse.setAutoMirrored(true);
                view.setLayoutDirection(View.LAYOUT_DIRECTION_RTL);
            }
            view.setCompoundDrawablesWithIntrinsicBounds(null,mouse,null,null);
            view.setCompoundDrawablePadding(app.dp(3));
            android.graphics.drawable.GradientDrawable shape=app.rounded(0xff252527,17);
            shape.setColors(new int[]{0xff323232,0xff1b1b1b});
            shape.setStroke(app.dp(1),0x40ffffff);
            view.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x553adcca),shape,null));
            view.setContentDescription("鼠标"+title);
            view.setOnClickListener(v->{
                if(allowed()&&!holding()&&epoch==app.generation)app.gesture("padRelative",command,0d,0d);
            });
            view.setOnTouchListener((v,e)->{
                if(command.equals("secondary")&&!app.rightDrag&&v!=pressedKey)return false;
                int a=e.getActionMasked();
                if(a==MotionEvent.ACTION_DOWN&&allowed()&&epoch==app.generation&&!holding()&&!touch.tracking){
                    pressedKey=v;v.setPressed(true);pad.removeCallbacks(pad);
                    app.haptic(v,HapticFeedbackConstants.VIRTUAL_KEY);
                    app.gesture("padRelative",command.equals("click")?"dragDown":"rightDown",0d,0d);
                    postDelayed(heartbeat,500);
                }else if(v==pressedKey&&a!=MotionEvent.ACTION_MOVE)release();
                return true;
            });
            addView(view);
            return view;
        }
        @Override protected void onMeasure(int w,int h){
            setMeasuredDimension(MeasureSpec.getSize(w),MeasureSpec.getSize(h));
        }
        @Override protected void onLayout(boolean changed,int l,int t,int r,int b){position();}
        private void slot(View item,int x,int y,int w,int h){
            if(item.getWidth()!=w||item.getHeight()!=h){
                item.measure(MeasureSpec.makeMeasureSpec(w,MeasureSpec.EXACTLY),MeasureSpec.makeMeasureSpec(h,MeasureSpec.EXACTLY));
            }
            item.layout(x,y,x+w,y+h);
        }
        void position(){
            int w=getWidth(),h=getHeight();
            if(w<=0||h<=0||app.display==null||buttons==null)return;
            android.graphics.RectF img=app.display.image;
            float density=getResources().getDisplayMetrics().density;
            int rail=sideRail(w,h);
            int padWidth=LandscapePointer.width(Math.min(rail,img.left),120,density);
            int width=LandscapePointer.width(Math.min(rail,w-img.right),120,density);
            if(!allowed()||app.display.zoomed()||w<=h||img.left>=img.right||h<app.dp(160)||padWidth==0||width==0){
                stop();setVisibility(INVISIBLE);return;
            }
            int inset=app.dp(4),gap=app.dp(8),height=h-2*inset,keyHeight=(height-gap)/2;
            int padX=(rail-padWidth)/2,keyX=w-(rail+width)/2;
            int dl=Math.round(buttons.getX()),dt=Math.round(buttons.getY());
            int dr=dl+buttons.getWidth(),db=dt+buttons.getHeight();
            int sy=LandscapePointer.top(padX,padWidth,height,h,inset,dl,dt,dr,db);
            int ky=LandscapePointer.top(keyX,width,keyHeight*2+gap,h,inset,dl,dt,dr,db);
            if(sy<0){
                height=app.dp(108);
                sy=LandscapePointer.top(padX,padWidth,height,h,inset,dl,dt,dr,db);
            }
            if(ky<0){
                keyHeight=app.dp(48);
                ky=LandscapePointer.top(keyX,width,keyHeight*2+gap,h,inset,dl,dt,dr,db);
            }
            if(sy<0||ky<0){stop();setVisibility(INVISIBLE);return;}
            if(pad.getWidth()!=padWidth||pad.getHeight()!=height||pad.getLeft()!=padX||pad.getTop()!=sy)stop();
            slot(pad,padX,sy,padWidth,height);
            slot(left,keyX,ky,width,keyHeight);
            slot(right,keyX,ky+keyHeight+gap,width,keyHeight);
            setVisibility(VISIBLE);
        }
        @Override public void onWindowFocusChanged(boolean focused){
            if(!focused)stop();
            super.onWindowFocusChanged(focused);
        }
        private final class SidePad extends View implements Runnable {
            final LandscapePointer state=new LandscapePointer((kind,x,y)->{
                if(epoch==app.generation)app.gesture("padRelative",pressedKey!=null&&kind.equals("move")?"dragMove":kind,x,y);
            });
            final android.graphics.Paint ink=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
            final android.graphics.drawable.Drawable hand=app.getDrawable(app.drawableId("hand_draw")).mutate();
            final int slop=ViewConfiguration.get(app).getScaledTouchSlop();
            SidePad(){
                super(app);
                setContentDescription("鼠标触控板，滑动移动，长按后滑动拖拽，松手释放");
                hand.setTint(0xffe3e2de);
                ink.setTextAlign(android.graphics.Paint.Align.CENTER);
                ink.setTextSize(app.dp(11));
            }
            void stop(){
                removeCallbacks(this);
                if(state.active()){state.cancel();invalidate();}
            }
            @Override protected void onDetachedFromWindow(){stop();super.onDetachedFromWindow();}
            @Override public boolean onTouchEvent(MotionEvent e){
                if(touch.tracking||!allowed()||epoch!=app.generation||!hasWindowFocus()){stop();return true;}
                int action=e.getActionMasked();
                if(action==MotionEvent.ACTION_DOWN){
                    stop();
                    requestUnbufferedDispatch(e);
                    state.down(e.getX(),e.getY(),referenceWidth,referenceHeight,slop,
                        app.getPreferences(0).getInt("pointerGain",55)/100f,e.getEventTime());
                    if(pressedKey==null)postDelayed(this,LandscapePointer.HOLD);
                    invalidate();
                }else if(action==MotionEvent.ACTION_MOVE&&e.getPointerCount()==1){
                    state.move(e.getX(),e.getY(),e.getEventTime());
                    postInvalidateOnAnimation();
                }else stop();
                return true;
            }
            @Override public void run(){
                if(!state.active())return;
                if(!allowed()||!isShown()||epoch!=app.generation||!hasWindowFocus()){stop();return;}
                boolean held=state.dragging();
                int next=state.tick(android.os.SystemClock.uptimeMillis());
                if(!held&&state.dragging()){app.haptic(this,HapticFeedbackConstants.LONG_PRESS);invalidate();}
                if(next>0)postDelayed(this,next);
            }
            @Override protected void onDraw(android.graphics.Canvas canvas){
                int w=getWidth(),h=getHeight(),radius=Math.min(w/2,app.dp(22));
                ink.setStyle(android.graphics.Paint.Style.FILL);
                ink.setColor(0xff1b1b1d);
                canvas.drawRoundRect(0,0,w,h,radius,radius,ink);
                ink.setStyle(android.graphics.Paint.Style.STROKE);
                ink.setStrokeWidth(app.dp(1));
                ink.setColor(state.dragging()?0xfff8f7f3:0x55ffffff);
                float b=app.dp(1);
                canvas.drawRoundRect(b,b,w-b,h-b,radius,radius,ink);
                ink.setStyle(android.graphics.Paint.Style.FILL);
                if(!state.active()){
                    ink.setColor(0x59ffffff);
                    if(h>=app.dp(136))for(int i=-2;i<=2;i++)for(int j=0;j<3;j++){
                        float x=w/2f+app.dp(7)*i,y=app.dp(15+7*j);
                        canvas.drawCircle(x,y,app.dp(1),ink);
                        canvas.drawCircle(x,h-y,app.dp(1),ink);
                    }
                    int half=app.dp(13),cy=h/2-app.dp(10);
                    hand.setBounds(w/2-half,cy-half,w/2+half,cy+half);hand.draw(canvas);
                    ink.setColor(Color.WHITE);
                    canvas.drawText("触摸板",w*.5f,cy+app.dp(32),ink);
                }else{
                    int r=app.dp(10);
                    ink.setColor(state.dragging()?0xfff8f7f3:0x80f8f7f3);
                    canvas.drawCircle(Math.max(r,Math.min(w-r,state.x)),Math.max(r,Math.min(h-r,state.y)),r,ink);
                }
            }
        }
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
        keyboardButton.setEnabled(!busy);phoneButton.setEnabled(!busy);more.setEnabled(!busy);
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
        int side=dockMargin(w,h,dw);
        FloatingPlacement dock=FloatingPlacement.dock(dockX,dockY,w,h,dw,dh,app.dp(10),side);
        buttons.setX(dock.x);buttons.setY(dock.y);
        fitPointer();
        View panel=keys!=null?keys:bubble;
        if(panel.getVisibility()!=View.VISIBLE||panel.getWidth()==0||panel.getHeight()==0)return;
        FloatingPlacement p=dock.panel(w,h,dw,dh,panel.getWidth(),panel.getHeight(),app.dp(8));
        panel.setPivotX(0);panel.setPivotY(0);panel.setScaleX(p.scale);panel.setScaleY(p.scale);
        panel.setX(p.x);panel.setY(p.y);
    }
    private final class ToolsLayer extends FrameLayout {
        ToolsLayer(){super(app);}
        // The normal full-screen pad owns long presses for dragging. Only divert
        // one gesture when the user explicitly requests the lens from More.
        private boolean readNext;
        private RemoteLoupe lens;
        private void closeLens(){
            if(lens!=null){lens.close();lens=null;}
        }
        @Override public boolean dispatchTouchEvent(MotionEvent event){
            int action=event.getActionMasked();
            if(action==MotionEvent.ACTION_DOWN){
                closeLens();
                if(readNext){
                    readNext=false;
                    float x=event.getX(),y=event.getY();
                    if(!app.display.image.contains(x,y))return true;
                    lens=new RemoteLoupe(app,app.display);
                    lens.open(x,y);
                    return true;
                }
            }
            if(lens==null)return super.dispatchTouchEvent(event);
            if(action==MotionEvent.ACTION_MOVE&&event.getPointerCount()==1)
                lens.move(event.getX(),event.getY());
            else closeLens();
            return true;
        }
        @Override public void onWindowFocusChanged(boolean focused){
            if(!focused){cancelInput();readNext=false;closeLens();}
            super.onWindowFocusChanged(focused);
        }
        @Override protected void onDetachedFromWindow(){
            closeLens();super.onDetachedFromWindow();
        }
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
    void refreshLens(){
        if(overlay==null)return;
        RemoteLoupe lens=((ToolsLayer)overlay).lens;
        if(lens!=null)lens.frameAvailable();
    }
    void toolbarBounds(android.graphics.RectF out){
        if(buttons==null||!buttons.isShown()){out.setEmpty();return;}
        out.set(buttons.getX(),buttons.getY(),buttons.getX()+buttons.getWidth(),buttons.getY()+buttons.getHeight());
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
        tablet=app.getPreferences(0).getBoolean("fullscreen.direct",false);
        center=new InputDeck.Pad(app,app.windowsHost,(kind,args)->{
            if(canControl())app.gesture(kind,args);
        },true);
        center.setOnTouchListener(touch);
        overlay.addView(center,-1,-1);
        mountReview();
        overlay.setMotionEventSplittingEnabled(true);
        pointer=new PointerLayer();
        overlay.addView(pointer,1,new FrameLayout.LayoutParams(-1,-1));
        buttons=new LinearLayout(app);buttons.setGravity(Gravity.CENTER_VERTICAL);buttons.setClickable(true);
        buttons.setBackground(glass(29));buttons.setElevation(app.dp(6));
        int inset=app.dp(5);buttons.setPadding(inset,inset,inset,inset);
        buttons.addView(handle(),app.dp(36),app.dp(48));
        phoneButton=app.iconButton(buttons,"keys","手机输入法",()->{
            if(!canControl()||app.voiceDock.recording())return;
            app.haptic(buttons,HapticFeedbackConstants.CLOCK_TICK);
            if(keys!=null)closeKeys();
            app.stage.editOnPhone();voiceChanged();
        });
        TextView shortcuts=app.text(app.windowsHost?"Ctrl":"⌘",app.windowsHost?14:22);
        shortcuts.setGravity(Gravity.CENTER);
        shortcuts.setContentDescription("电脑快捷键");
        shortcuts.setOnClickListener(v->{app.haptic(v,HapticFeedbackConstants.CLOCK_TICK);toggleKeys();});
        buttons.addView(shortcuts,app.dp(44),app.dp(48));
        keyboardButton=shortcuts;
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
        if(canControl())app.temporaryNote(tablet?"直接触控 · 点按定位，长按拖动":"拖动点阵移动工具栏，更多操作可切换为直接触控");
    }
    private void closeKeys(){
        app.releaseCommand();overlay.removeView(keys);keys=null;
    }
    private void toggleKeys(){
        if(keys!=null){closeKeys();voiceChanged();return;}
        if(!canControl()||app.voiceDock.recording())return;
        if(app.stage.editing())app.stage.dismissPhone();
        keys=new InputDeck(app,app.windowsHost,(kind,args)->{if(canControl())app.gesture(kind,args);},false);
        keys.setBackground(glass(22));keys.setClickable(true);
        overlay.addView(keys,new FrameLayout.LayoutParams(-2,-2,Gravity.LEFT|Gravity.TOP));
        voiceChanged();
    }
    boolean back(){
        if(!active())return false;
        ToolsLayer layer=(ToolsLayer)overlay;
        if(layer.readNext||layer.lens!=null){layer.readNext=false;layer.closeLens();return true;}
        if(app.stage.editing())app.stage.dismissPhone();else if(keys!=null)toggleKeys();else exit();
        return true;
    }
    void exit(){
        if(!active())return;
        if(menu!=null)menu.dismiss();
        if(app.stage.editing())app.stage.dismissPhone();
        cancelInput();center=null;
        pointer=null;
        app.speaker.stop();
        if(keys!=null)closeKeys();
        if(app.voiceDock.recording())app.voiceDock.cancelRecording();
        app.sky.stop();
        app.stage.fullscreen(null);overlay=null;phoneButton=keyboardButton=null;microphone=null;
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
