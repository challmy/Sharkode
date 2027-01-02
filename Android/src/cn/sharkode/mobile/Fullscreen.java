package cn.sharkode.mobile;

import android.graphics.Color;
import android.os.Build;
import android.view.*;
import android.view.animation.*;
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
    private FloatingPlacement.Edge edge;
    private boolean fullWidth,draggingDock;
    private FrameLayout tab;
    private void fold(FloatingPlacement.Edge next){
        if(!active()||edge==next)return;
        boolean closing=next!=null;
        buttons.clearAnimation();tab.clearAnimation();
        if(closing){edge=next;place();}
        float dx=tab.getX()+tab.getWidth()/2f-buttons.getX()-buttons.getWidth()/2f;
        float dy=tab.getY()+tab.getHeight()/2f-buttons.getY()-buttons.getHeight()/2f;
        boolean horizontal=edge==FloatingPlacement.Edge.LEFT||edge==FloatingPlacement.Edge.RIGHT;
        int direction=edge==FloatingPlacement.Edge.LEFT||edge==FloatingPlacement.Edge.TOP?-1:1;
        edge=next;
        buttons.setVisibility(closing?View.INVISIBLE:View.VISIBLE);
        tab.setVisibility(closing?View.VISIBLE:View.INVISIBLE);
        place();
        if(!android.animation.ValueAnimator.areAnimatorsEnabled())return;
        AnimationSet motion=new AnimationSet(true);
        motion.addAnimation(new ScaleAnimation(closing?1:.13f,closing?.13f:1,closing?1:.42f,closing?.42f:1,
            Animation.RELATIVE_TO_SELF,.5f,Animation.RELATIVE_TO_SELF,.5f));
        motion.addAnimation(new TranslateAnimation(closing?0:dx,closing?dx:0,closing?0:dy,closing?dy:0));
        motion.addAnimation(new AlphaAnimation(closing?1:0,closing?0:1));
        motion.setDuration(closing?260:350);
        motion.setInterpolator(closing?new DecelerateInterpolator(1.3f):new OvershootInterpolator(1.05f));
        buttons.startAnimation(motion);
        float out=direction*app.dp(24);
        float a=closing?out:0,b=closing?0:out;
        Animation slide=horizontal?new TranslateAnimation(a,b,0,0):new TranslateAnimation(0,0,a,b);
        slide.setDuration(closing?250:140);
        slide.setInterpolator(closing?new OvershootInterpolator(1.15f):new AccelerateInterpolator());
        tab.startAnimation(slide);
    }
    private void mountTab(){
        edge=null;
        tab=new FrameLayout(app);
        tab.setContentDescription("展开工具栏");
        tab.setElevation(app.dp(7));
        tab.setVisibility(View.INVISIBLE);
        tab.setOnClickListener(v->{app.haptic(v,HapticFeedbackConstants.CLOCK_TICK);fold(null);});
        tab.setOnTouchListener((v,e)->{
            boolean down=e.getActionMasked()==MotionEvent.ACTION_DOWN;
            if(down||e.getActionMasked()==MotionEvent.ACTION_UP||e.getActionMasked()==MotionEvent.ACTION_CANCEL)
                v.animate().scaleX(down?.89f:1).scaleY(down?.89f:1).alpha(down?.76f:1).setDuration(down?80:160).start();
            return false;
        });
        View pill=new View(app){
            final android.graphics.Paint ink=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
            @Override protected void onDraw(android.graphics.Canvas c){
                ink.setColor(0xff25272a);
                ink.setStrokeCap(android.graphics.Paint.Cap.ROUND);
                ink.setStrokeWidth(app.dp(2));
                float x=getWidth()*.75f,y=getHeight()/2f,r=app.dp(4);
                c.drawLine(x-r/2,y-r,x+r/2,y,ink);
                c.drawLine(x+r/2,y,x-r/2,y+r,ink);
            }
        };
        pill.setBackground(glass(22));
        tab.addView(pill,new FrameLayout.LayoutParams(app.dp(44),app.dp(48),Gravity.CENTER));
        // The content view spans the window. The video layer is inset for display cutouts.
        FrameLayout content=app.findViewById(android.R.id.content);
        content.addView(tab,new FrameLayout.LayoutParams(app.dp(48),app.dp(48),Gravity.TOP|Gravity.LEFT));
    }
    private void placeTab(int w,int h,int dw,int dh){
        if(edge==null)return;
        boolean side=edge==FloatingPlacement.Edge.LEFT||edge==FloatingPlacement.Edge.RIGHT;
        int left=app.root.getPaddingLeft(),top=app.root.getPaddingTop();
        int half=app.dp(24),length=side?app.root.getHeight():app.root.getWidth();
        int gap=Math.min(length/2,app.dp(66));
        float along=side?buttons.getY()+dh/2f:buttons.getX()+dw/2f;
        along=Math.max(gap,Math.min(length-gap,along));
        boolean cutout=side?left+app.root.getPaddingRight()>0:edge==FloatingPlacement.Edge.TOP&&top>0;
        if(cutout&&Math.abs(along-length/2f)<app.dp(104))along=along<length/2f?gap:length-gap;
        tab.setX(side?(edge==FloatingPlacement.Edge.LEFT?0:app.root.getWidth()-2*half):along-half);
        tab.setY(side?along-half:(edge==FloatingPlacement.Edge.TOP?0:app.root.getHeight()-2*half));
        View pill=tab.getChildAt(0);
        pill.setRotation(edge==FloatingPlacement.Edge.LEFT?0:edge==FloatingPlacement.Edge.RIGHT?180:edge==FloatingPlacement.Edge.TOP?90:-90);
        pill.setTranslationX(side?(edge==FloatingPlacement.Edge.LEFT?-1:1)*half:0);
        pill.setTranslationY(side?0:(edge==FloatingPlacement.Edge.TOP?-1:1)*half);
    }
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
                v.requestUnbufferedDispatch(e);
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
            float offsetX,offsetY,originalX,originalY,startX,startY;
            boolean originalFull;
            public boolean onTouch(View v,MotionEvent e){
                if(!active())return false;
                switch(e.getActionMasked()){
                    case MotionEvent.ACTION_DOWN:
                        startX=e.getRawX();startY=e.getRawY();
                        offsetX=e.getRawX()-buttons.getX();offsetY=e.getRawY()-buttons.getY();
                        originalX=dockX;originalY=dockY;originalFull=fullWidth;return true;
                    case MotionEvent.ACTION_CANCEL:
                        dockX=originalX;dockY=originalY;fullWidth=originalFull;draggingDock=false;place();return true;
                    case MotionEvent.ACTION_MOVE:
                    case MotionEvent.ACTION_UP:
                        fullWidth=true;
                        draggingDock=e.getActionMasked()!=MotionEvent.ACTION_UP;
                        dockX=FloatingPlacement.fraction(e.getRawX()-offsetX,app.root.getWidth(),buttons.getWidth(),0);
                        dockY=FloatingPlacement.fraction(e.getRawY()-offsetY-app.root.getPaddingTop(),overlay.getHeight(),buttons.getHeight(),app.dp(10));
                        place();
                        if(e.getActionMasked()==MotionEvent.ACTION_UP){
                            if(keys==null&&!app.stage.editing()&&!app.voiceDock.recording()&&!app.sky.active&&bubble.getVisibility()!=View.VISIBLE){
                                int w=app.root.getWidth(),h=overlay.getHeight(),dw=buttons.getWidth(),dh=buttons.getHeight();
                                FloatingPlacement.Edge next=FloatingPlacement.full(dockX,dockY,w,h,dw,dh,app.dp(10))
                                    .edge(e.getRawX()-startX,e.getRawY()-startY,w,h,dw,dh,0,app.dp(14),app.dp(18));
                                if(next!=null)fold(next);
                            }
                            app.getPreferences(0).edit().putBoolean("fullscreen.dock.fullWidth",true).putFloat("fullscreen.dock.x",dockX).putFloat("fullscreen.dock.y",dockY).apply();
                        }
                }
                return true;
            }
        });
        return grip;
    }
    private final class PointerLayer extends ViewGroup {
        private final SidePad pad;
        private final SideWheel wheel;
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
            wheel=new SideWheel();addView(wheel);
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
        void stop(){release();pad.stop();wheel.stop();}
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
                    pressedKey=v;v.setPressed(true);pad.removeCallbacks(pad);pad.canTap=false;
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
            if(overlay==null||buttons==null||app.display==null)return;
            int w=overlay.getWidth(),h=overlay.getHeight();
            if(w<=0||h<=0)return;
            int ox=app.root.getPaddingLeft(),oy=app.root.getPaddingTop();
            android.graphics.RectF img=app.display.image;
            float density=getResources().getDisplayMetrics().density;
            int rail=sideRail(w,h);
            int padWidth=LandscapePointer.width(Math.min(rail,img.left),120,density);
            int width=LandscapePointer.width(Math.min(rail,w-img.right),120,density);
            if(!allowed()||app.display.zoomed()||w<=h||img.left>=img.right||h<app.dp(160)||padWidth==0||width==0){
                stop();setVisibility(INVISIBLE);return;
            }
            int inset=app.dp(4),gap=app.dp(6),height=h-2*inset;
            int wheelHeight=Math.min(app.dp(144),Math.max(app.dp(44),Math.round(h*.29f)));
            int keyHeight=(height-2*gap-wheelHeight)/2;
            int padX=-ox,keyX=w-(rail+width)/2;
            padWidth+=ox+(rail-padWidth)/2;
            View tool=buttons;
            int dl=edge!=null?-tool.getWidth()-inset:Math.round(tool.getX())-app.root.getPaddingLeft(),dt=Math.round(tool.getY())-app.root.getPaddingTop();
            int dr=dl+tool.getWidth(),db=dt+tool.getHeight();
            int sy=LandscapePointer.top(padX,padWidth,height,h,inset,dl,dt,dr,db);
            int ky=LandscapePointer.top(keyX,width,keyHeight*2+2*gap+wheelHeight,h,inset,dl,dt,dr,db);
            if(sy<0){
                height=app.dp(108);
                sy=LandscapePointer.top(padX,padWidth,height,h,inset,dl,dt,dr,db);
            }
            if(ky<0){
                keyHeight=app.dp(48);wheelHeight=app.dp(44);
                ky=LandscapePointer.top(keyX,width,keyHeight*2+2*gap+wheelHeight,h,inset,dl,dt,dr,db);
            }
            if(sy<0||ky<0){stop();setVisibility(INVISIBLE);return;}
            padX+=ox;keyX+=ox;sy+=oy;ky+=oy;
            if(pad.getWidth()!=padWidth||pad.getHeight()!=height||pad.getLeft()!=padX||pad.getTop()!=sy)stop();
            slot(pad,padX,sy,padWidth,height);
            slot(left,keyX,ky,width,keyHeight);
            slot(wheel,keyX,ky+keyHeight+gap,width,wheelHeight);
            slot(right,keyX,ky+keyHeight+2*gap+wheelHeight,width,keyHeight);
            setVisibility(VISIBLE);
        }
        @Override public void onWindowFocusChanged(boolean focused){
            if(!focused)stop();
            super.onWindowFocusChanged(focused);
        }
        private final class SideWheel extends View implements Runnable {
            private final android.graphics.Paint ink=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
            private float origin,offset;
            private int step;
            SideWheel(){
                super(app);
                setContentDescription("滚轮，按住向上或向下推可连续滚动");
                setBackground(app.rounded(0xff202022,17));
                ink.setStrokeWidth(app.dp(2));ink.setStrokeCap(android.graphics.Paint.Cap.ROUND);
            }
            void stop(){removeCallbacks(this);setPressed(false);offset=0;step=0;invalidate();}
            @Override protected void onDetachedFromWindow(){stop();super.onDetachedFromWindow();}
            @Override public void run(){
                if(!isPressed()||step==0||!allowed()||!isShown()||!hasWindowFocus()||epoch!=app.generation){stop();return;}
                app.gesture("padRelative","wheel",0d,(double)step);
                if(isPressed()&&step!=0)postDelayed(this,33);
            }
            @Override public boolean onTouchEvent(MotionEvent event){
                if(!allowed()||epoch!=app.generation||!hasWindowFocus()||event.getPointerCount()!=1){stop();return true;}
                switch(event.getActionMasked()){
                    case MotionEvent.ACTION_DOWN:
                        stop();origin=event.getY();setPressed(true);invalidate();break;
                    case MotionEvent.ACTION_MOVE:
                        if(isPressed()){
                            offset=(event.getY()-origin)/getResources().getDisplayMetrics().density;
                            int previous=step;
                            step=LandscapePointer.wheelStep(offset);
                            if(Integer.signum(step)!=Integer.signum(previous)){
                                removeCallbacks(this);
                                if(step!=0)run();
                            }
                            invalidate();
                        }
                        break;
                    default:stop();
                }
                return true;
            }
            @Override protected void onDraw(android.graphics.Canvas c){
                float x=getWidth()/2f,y=getHeight()/2f;
                float cy=y+Math.max(0,y-app.dp(32))*Math.max(-1f,Math.min(1f,offset/45f));
                ink.setColor(0x22ffffff);
                float h=Math.min(app.dp(12),getHeight()*.21f);
                c.drawRoundRect(x-app.dp(19),cy-h,x+app.dp(19),cy+h,h,h,ink);
                ink.setColor(isPressed()?0xff66f0ce:Color.WHITE);
                for(int i=-1;i<=1;i++){
                    ink.setAlpha(i==0?255:165);
                    int r=app.dp(i==0?11:8);
                    c.drawLine(x-r,cy+i*app.dp(5),x+r,cy+i*app.dp(5),ink);
                }
                for(int sign=-1;sign<=1;sign+=2){
                    ink.setColor(sign*step<0?0xff66f0ce:Color.WHITE);
                    float tip=y+sign*(y-Math.min(app.dp(8),y*.12f));
                    c.drawLine(x-app.dp(5),tip-sign*app.dp(4),x,tip,ink);
                    c.drawLine(x+app.dp(5),tip-sign*app.dp(4),x,tip,ink);
                }
            }
        }
        private final class SidePad extends View implements Runnable {
            boolean canTap;
            final LandscapePointer state=new LandscapePointer((kind,x,y)->{
                if(epoch==app.generation)app.gesture("padRelative",pressedKey!=null&&kind.equals("move")?"dragMove":kind,x,y);
            });
            final android.graphics.Paint ink=new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
            final android.graphics.drawable.Drawable hand=app.getDrawable(app.drawableId("hand_draw")).mutate();
            final int slop=ViewConfiguration.get(app).getScaledTouchSlop();
            SidePad(){
                super(app);
                setContentDescription("鼠标触控板，轻点单击，滑动移动，长按后滑动拖拽，松手释放");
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
                    canTap=pressedKey==null;
                    state.down(e.getX(),e.getY(),referenceWidth,referenceHeight,slop,
                        app.getPreferences(0).getInt("pointerGain",55)/100f,e.getEventTime());
                    if(pressedKey==null)postDelayed(this,LandscapePointer.HOLD);
                    invalidate();
                }else if(action==MotionEvent.ACTION_MOVE&&e.getPointerCount()==1){
                    state.move(e.getX(),e.getY(),e.getEventTime());
                    postInvalidateOnAnimation();
                }else if(action==MotionEvent.ACTION_UP){
                    removeCallbacks(this);
                    state.up(e.getX(),e.getY(),canTap&&pressedKey==null);
                    invalidate();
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
                    canvas.translate(app.root.getPaddingLeft()/2f,0);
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
            ImageButton mic=new ImageButton(app){
                private final VoiceGravity gravity=new VoiceGravity();
                private final int effect=app.getPreferences(0).getInt("voiceEffect",0);
                @Override protected void onDraw(android.graphics.Canvas c){
                    if(!gravity.draw(this,c,"",true,app.voiceDock.level(),app.voiceDock.recording(),effect))super.onDraw(c);
                }
            };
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
        int left=app.root.getPaddingLeft(),top=app.root.getPaddingTop();
        if(fullWidth){
            FloatingPlacement screen=FloatingPlacement.full(dockX,dockY,app.root.getWidth(),h,dw,dh,app.dp(10));
            float y=screen.y;
            if(!draggingDock&&(screen.x<left||screen.x+dw>left+w)&&Math.abs(y+dh/2f-h/2f)<app.dp(104)){
                y=Math.max(app.dp(10),Math.min(h-dh-app.dp(10),(h-dh)/2f+(y+dh/2f<h/2f?-1:1)*app.dp(104)));
            }
            dock=screen.at(screen.x-left,y);
        }
        buttons.setX(left+dock.x);buttons.setY(top+dock.y);placeTab(w,h,dw,dh);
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
        View tool=edge==null?buttons:tab;
        if(tool==null||!tool.isShown()){out.setEmpty();return;}
        out.set(tool.getX(),tool.getY(),tool.getX()+tool.getWidth(),tool.getY()+tool.getHeight());
        out.offset(-app.root.getPaddingLeft(),-app.root.getPaddingTop());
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
        fullWidth=app.getPreferences(0).getBoolean("fullscreen.dock.fullWidth",false);draggingDock=false;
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

        buttons=new LinearLayout(app);buttons.setGravity(Gravity.CENTER_VERTICAL);buttons.setClickable(true);
        buttons.setBackground(glass(29));buttons.setElevation(app.dp(6));
        int inset=app.dp(5);buttons.setPadding(inset,inset,inset,inset);
        buttons.addView(handle(),app.dp(36),app.dp(48));
        phoneButton=inputTool("input_phone","输入法","手机输入法",()->{
            if(!canControl()||app.voiceDock.recording())return;
            if(keys!=null)closeKeys();
            app.stage.editOnPhone();voiceChanged();
        });
        keyboardButton=inputTool("keys","虚拟键盘","虚拟键盘",this::toggleKeys);
        app.iconButton(buttons,"collapse_view","退出全屏",this::exit);
        more=app.text("•••",16);more.setContentDescription("更多操作");
        more.setOnClickListener(v->showMore());buttons.addView(more,app.dp(42),app.dp(48));speakerChanged();
        FrameLayout content=app.findViewById(android.R.id.content);
        buttons.addOnLayoutChangeListener((v,l,t,r,b,ol,ot,or,ob)->{if(active()&&v==buttons)place();});
        content.addView(pointer,new FrameLayout.LayoutParams(-1,-1));
        content.addView(buttons,new FrameLayout.LayoutParams(-2,app.dp(58),Gravity.LEFT|Gravity.TOP));
        mountTab();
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
    private View inputTool(String image,String label,String description,Runnable action){
        TextView button=app.text(label,10);
        button.setSingleLine(true);
        button.setTextSize(android.util.TypedValue.COMPLEX_UNIT_DIP,10);
        button.setContentDescription(description);
        android.graphics.drawable.Drawable icon=app.getDrawable(app.drawableId(image)).mutate();
        icon.setBounds(0,0,app.dp(21),app.dp(21));
        button.setCompoundDrawables(null,icon,null,null);
        button.setCompoundDrawablePadding(app.dp(2));
        button.setPadding(0,app.dp(6),0,app.dp(6));
        button.setBackground(StationSheet.chip(app,0,12));
        button.setOnClickListener(v->{app.haptic(v,HapticFeedbackConstants.CLOCK_TICK);action.run();});
        buttons.addView(button,app.dp(44),app.dp(48));
        return button;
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
        if(pointer.getParent() instanceof ViewGroup)((ViewGroup)pointer.getParent()).removeView(pointer);
        pointer=null;
        app.speaker.stop();
        if(keys!=null)closeKeys();
        if(app.voiceDock.recording())app.voiceDock.cancelRecording();
        app.sky.stop();
        buttons.clearAnimation();
        if(buttons.getParent() instanceof ViewGroup)((ViewGroup)buttons.getParent()).removeView(buttons);
        if(tab!=null&&tab.getParent() instanceof ViewGroup){
            tab.clearAnimation();tab.animate().cancel();((ViewGroup)tab.getParent()).removeView(tab);
        }
        tab=null;edge=null;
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
