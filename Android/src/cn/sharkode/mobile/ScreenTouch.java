package cn.sharkode.mobile;

import android.view.*;

/** A swipe stays anchored to its first point. Never emit a click on release after a pan. */
final class ScreenTouch implements View.OnTouchListener {
    private final Main app;
    private final int slop;
    private static final int HOLD_MS=350;
    private RemoteViewport pending;
    private RemoteLoupe loupe;
    private final Runnable hold=this::beginReading;
    private int epoch;
    private float span,midX,midY;
    private float startX,startY,lastY;
    private double x,y,unit;
    private boolean tracking,moved,precise,three,consumed;
    ScreenTouch(Main app){
        this.app=app;
        slop=ViewConfiguration.get(app).getScaledTouchSlop();
    }
    private void disarm(){
        if(pending!=null){app.main.removeCallbacks(hold);pending=null;}
    }
    boolean reading(){return loupe!=null;}
    void cancel(){
        disarm();
        if(loupe!=null){loupe.close();loupe=null;}
        tracking=false;consumed=true;
    }
    private void beginReading(){
        RemoteViewport source=pending;pending=null;
        if(source==null||!tracking||moved||consumed)return;
        // Claim the rest of the gesture before asking for pixels, even if copying fails.
        tracking=false;consumed=true;
        if(source!=app.display||epoch!=app.generation||!app.watching()||app.paused||
                app.frame.isEmpty()||!source.isShown()||!source.hasWindowFocus())return;
        loupe=new RemoteLoupe(app,source);
        loupe.open(startX,startY);
        app.haptic(source,HapticFeedbackConstants.LONG_PRESS);
    }
    void frameAvailable(){
        if(loupe!=null)loupe.frameAvailable();
    }
    public boolean onTouch(View view, MotionEvent e){
        int action=e.getActionMasked();
        RemoteViewport viewport=(RemoteViewport)view;
        if(action==MotionEvent.ACTION_DOWN){
            cancel();
            three=false;consumed=false;epoch=app.generation;
            if(!app.paired||app.frame.isEmpty()||app.paused){consumed=true;return true;}
        }else if(epoch!=app.generation||action==MotionEvent.ACTION_CANCEL||app.paused){
            cancel();return true;
        }
        if(loupe!=null){
            if(action==MotionEvent.ACTION_MOVE&&e.getPointerCount()==1)loupe.move(e.getX(),e.getY());
            else cancel();
            return true;
        }
        if(consumed)return true;
        if(e.getPointerCount()>1)disarm();
        if(three||e.getPointerCount()>=3){
            tracking=false;span=0;
            if(epoch!=app.generation||e.getPointerCount()!=3||action==MotionEvent.ACTION_CANCEL){
                consumed=true;return true;
            }
            float cx=InputDeck.Pad.center(e,false),cy=InputDeck.Pad.center(e,true);
            if(action==MotionEvent.ACTION_POINTER_DOWN){three=true;startX=cx;startY=cy;return true;}
            if(!three)return true;
            String direction=DesktopSwipe.direction(cx-startX,cy-startY,app.dp(24));
            if(!direction.isEmpty()){
                consumed=true;
                if(app.windowsHost)app.gesture("manualKey",DesktopSwipe.windowsKey(direction));
                else app.gesture("spaceSwipe",direction);
            }else if(action==MotionEvent.ACTION_POINTER_UP)consumed=true;
            return true;
        }
        if(e.getPointerCount()>1){
            tracking=false;
            float mx=(e.getX(0)+e.getX(1))/2,my=(e.getY(0)+e.getY(1))/2;
            float distance=(float)Math.hypot(e.getX(0)-e.getX(1),e.getY(0)-e.getY(1));
            if(action==MotionEvent.ACTION_MOVE&&e.getPointerCount()==2&&span>slop&&epoch==app.generation)
                viewport.panZoom(midX,midY,mx,my,distance/span);
            span=action==MotionEvent.ACTION_POINTER_UP?0:distance;midX=mx;midY=my;
            return true;
        }
        if(action==MotionEvent.ACTION_DOWN){
            span=0;
            tracking=moved=false;
            if(!app.paired || app.frame.isEmpty() || app.w<=0 || app.h<=0)return true;
            android.graphics.RectF image=viewport.image;
            if(image.isEmpty())return true;
            startX=e.getX();startY=lastY=e.getY();
            x=(startX-image.left)/image.width();
            y=(startY-image.top)/image.height();
            precise=app.fluidScroll;
            unit=precise?image.height()/10000.0:app.dp(12);
            epoch=app.generation;
            tracking=x>=0&&x<=1&&y>=0&&y<=1;
            if(tracking&&app.getPreferences(0).getBoolean("loupe",false)&&e.getToolType(0)!=MotionEvent.TOOL_TYPE_MOUSE){
                pending=viewport;
                app.main.postAtTime(hold,e.getDownTime()+HOLD_MS);
            }
            return true;
        }
        if(epoch!=app.generation || action==MotionEvent.ACTION_CANCEL || e.getPointerCount()!=1)tracking=false;
        if(!tracking)return true;
        int delta=0;
        for(int i=0;i<=e.getHistorySize();i++){
            float px=i==e.getHistorySize()?e.getX():e.getHistoricalX(i);
            float py=i==e.getHistorySize()?e.getY():e.getHistoricalY(i);
            if(!moved && Math.hypot(px-startX,py-startY)>slop){moved=true;disarm();}
            if(!moved)continue;
            int amount=(int)((py-lastY)/unit);
            if(amount==0)continue;
            lastY+=amount*unit;
            delta+=amount;
        }
        if(delta!=0){
            int cap=precise?12000:10;
            app.gesture(precise?"scrollPixels":"scroll",x,y,Math.max(-cap,Math.min(cap,delta)));
        }
        if(action==MotionEvent.ACTION_UP){
            // An input batch may arrive ahead of the long-press runnable on a busy UI thread.
            boolean held=pending!=null&&e.getEventTime()-e.getDownTime()>=HOLD_MS;
            disarm();
            tracking=false;
            if(!moved&&!held)app.gesture("click",x,y);
        }
        return true;
    }
}
