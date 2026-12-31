package cn.sharkode.mobile;

import android.content.res.Configuration;
import android.graphics.*;
import android.graphics.drawable.BitmapDrawable;
import android.os.SystemClock;
import android.view.*;

/** A temporary, non-interactive overlay in stage coordinates. No second player or network requests. */
final class RemoteLoupe extends View {
    private final Main app;
    private final RemoteViewport viewport;
    private final RemoteStage stage;
    private final int epoch;
    private final String instance;
    private final RectF visible=new RectF(), selection=new RectF(), lens=new RectF(), toolbar=new RectF();
    private final Rect src=new Rect(), band=new Rect();
    private final Path clip=new Path();
    private final Paint paint=new Paint(Paint.ANTI_ALIAS_FLAG|Paint.FILTER_BITMAP_FLAG);
    private final Runnable sample=this::request;
    private float fingerX,fingerY;
    private boolean active,above,shelf,busy,scheduled,dirty;
    private int frameW,frameH,errors;
    private long lastRead;
    private Bitmap front,spare;

    RemoteLoupe(Main app,RemoteViewport viewport){
        super(app);
        this.app=app;this.viewport=viewport;stage=app.stage;epoch=app.generation;instance=app.instance;
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
    }
    void open(float x,float y){
        layout(0,0,stage.getWidth(),stage.getHeight());
        stage.getOverlay().add(this);
        active=true;above=y>viewport.getHeight()*.5f;
        move(x,y);
    }
    void close(){
        if(!active)return;
        active=false;app.main.removeCallbacks(sample);
        stage.getOverlay().remove(this);
        // Never recycle a still owned by ImageView or a bitmap still in use by RenderThread.
        front=spare=null;
    }
    private boolean current(){
        return active&&app.display==viewport&&app.stage==stage&&epoch==app.generation&&
            instance.equals(app.instance)&&!app.paused&&app.watching()&&!app.frame.isEmpty()&&
            viewport.hasWindowFocus()&&viewport.isShown()&&app.w>0&&app.h>0;
    }
    private static float clamp(float n,float lo,float hi){return Math.max(lo,Math.min(hi,n));}
    void move(float x,float y){
        if(!current()){close();return;}
        fingerX=x;fingerY=y;
        RectF image=viewport.image;
        visible.set(image);
        if(!visible.intersect(0,0,viewport.getWidth(),viewport.getHeight())||visible.width()<app.dp(56)||visible.height()<app.dp(24)){close();return;}
        x=clamp(x,visible.left,visible.right);
        y=clamp(y,visible.top,visible.bottom);
        int gap=app.dp(8);
        boolean portrait=getResources().getConfiguration().orientation==Configuration.ORIENTATION_PORTRAIT;
        float w=Math.min(visible.width()-2*gap,app.dp(480));
        float h=Math.min(app.dp(112),Math.min(w*.30f,visible.height()*1.6f));
        int top=portrait?stage.readingTop(visible.bottom,(int)Math.ceil(h),gap):-1;
        shelf=top>=0;
        if(shelf){
            float left=visible.centerX()-w*.5f;
            lens.set(left,top,left+w,top+h);
        }else{
            float bottom=stage.readingBottom()-gap;
            if(!portrait)w=Math.min(w,Math.max(app.dp(265),visible.width()*.73f));
            h=Math.min(Math.min(app.dp(112),visible.height()*1.6f),(bottom-gap)*.32f);
            float clearance=Math.min(app.dp(48),(bottom-gap)*.14f);
            if(y<gap+h+clearance)above=false;
            else if(y>bottom-h-clearance)above=true;
            float lx=clamp(x-w*.5f,visible.left+gap,visible.right-gap-w);
            float ly=clamp(above?y-clearance-h:y+clearance,gap,bottom-h);
            lens.set(lx,ly,lx+w,ly+h);
        }
        if(w<app.dp(44)||h<app.dp(15)){close();return;}
        app.fullscreen.toolbarBounds(toolbar);
        if(!toolbar.isEmpty()&&RectF.intersects(lens,toolbar)){
            float left=toolbar.left-gap-w,right=toolbar.right+gap;
            if(left>=visible.left)lens.offsetTo(left,lens.top);
            else if(right+w<=visible.right)lens.offsetTo(right,lens.top);
            else if(toolbar.bottom+gap+h<=stage.readingBottom()&&toolbar.bottom+gap>y+gap)
                lens.offsetTo(lens.left,toolbar.bottom+gap);
            else if(toolbar.top-gap-h>=0&&toolbar.top-gap<y-gap)lens.offsetTo(lens.left,toolbar.top-gap-h);
        }
        float zoom=portrait?2.35f:2.15f;
        float sw=w/zoom,sh=h/zoom;
        float sx=clamp(x-sw*.5f,visible.left,visible.right-sw);
        float sy=clamp(y-sh*.5f,visible.top,visible.bottom-sh);
        selection.set(sx,sy,sx+sw,sy+sh);
        if(still()!=null){invalidate();return;}
        // Keep the previous image and its matching outline until replacement pixels arrive.
        // Do not submit a blank overlay to the compositor while crossing a strip boundary.
        if(!covered()){schedule(0);return;}
        invalidate();
        float ahead=Math.max(0,(band.height()-selection.height()*app.h/image.height())*.22f-1);
        if(band.top>0&&sourceY(selection.top)<band.top+ahead||
                band.bottom<app.h&&sourceY(selection.bottom)>band.bottom-ahead)schedule(0);
    }
    private Bitmap still(){
        if(app.still.getVisibility()!=VISIBLE||!(app.still.getDrawable() instanceof BitmapDrawable))return null;
        return ((BitmapDrawable)app.still.getDrawable()).getBitmap();
    }
    private float sourceY(float y){return clamp((y-viewport.image.top)*app.h/viewport.image.height(),0,app.h);}
    private boolean containsSample(Rect area){
        return area.top<=sourceY(selection.top)+.5f&&area.bottom>=sourceY(selection.bottom)-.5f;
    }
    private boolean covered(){
        return front!=null&&frameW==app.w&&frameH==app.h&&containsSample(band);
    }
    void frameAvailable(){
        if(!current()){close();return;}
        if(still()!=null){front=null;invalidate();return;}
        // Frame notifications may precede presentation. Coalesce them and sample after render.
        schedule(Math.max(24,lastRead+90-SystemClock.uptimeMillis()));
    }
    private void schedule(long delay){
        if(!active)return;
        dirty=true;
        if(busy||(scheduled&&delay>0))return;
        if(scheduled)app.main.removeCallbacks(sample);
        scheduled=true;
        app.main.postDelayed(sample,delay);
    }
    private void request(){
        scheduled=false;
        if(!current()){close();return;}
        dirty=false;
        if(still()!=null){invalidate();return;}
        Surface surface=app.surface;
        if(surface==null||!surface.isValid()){close();return;}
        int width=app.w,height=app.h;
        // Keep adjacent lines in the same strip. A horizontal sweep needs no new GPU read.
        // Spend the pixel budget on text at decoder resolution before adding overscan.
        int needed=(int)Math.ceil(selection.height()*height/viewport.image.height())+2;
        int rows=Math.min(height,Math.max(needed,Math.min(524288/width,needed*5/2)));
        int start=Math.round(clamp(sourceY(selection.centerY())-rows*.5f,0,height-rows));
        Rect region=new Rect(0,start,width,start+rows);
        double scale=Math.min(1,Math.sqrt(524288.0/(width*(double)rows)));
        int bw=Math.max(1,(int)(width*scale)),bh=Math.max(1,(int)(rows*scale));
        Bitmap reuse=spare;spare=null;
        busy=true;lastRead=SystemClock.uptimeMillis();
        RemoteViewport.edgeSampler.execute(()->{
            try{
                Bitmap dst=reuse!=null&&reuse.getWidth()==bw&&reuse.getHeight()==bh?reuse:
                    Bitmap.createBitmap(bw,bh,Bitmap.Config.ARGB_8888);
                PixelCopy.request(surface,region,dst,code->{
                    busy=false;
                    if(!current()||app.surface!=surface){close();return;}
                    if(still()!=null){invalidate();return;}
                    if(width!=app.w||height!=app.h){move(fingerX,fingerY);return;}
                    if(code!=PixelCopy.SUCCESS){failed();return;}
                    // The finger can travel several lines while waiting for the GPU fence.
                    if(!containsSample(region)){spare=dst;move(fingerX,fingerY);return;}
                    errors=0;spare=front;front=dst;frameW=width;frameH=height;band.set(region);
                    invalidate();
                    if(dirty)frameAvailable();
                },app.main);
            }catch(RuntimeException failure){app.main.post(()->{busy=false;failed();});}
        });
    }
    private void failed(){
        if(!current()){close();return;}
        if(++errors<3){schedule(70);return;}
        close();app.temporaryNote("暂时无法放大，可用双指缩放");
    }
    @Override protected void onDraw(Canvas c){
        if(!current())return;
        Bitmap pixels=still();
        RectF image=viewport.image;
        if(image.isEmpty())return;
        if(pixels!=null){
            float sx=pixels.getWidth()/image.width(),sy=pixels.getHeight()/image.height();
            src.set(Math.round((selection.left-image.left)*sx),Math.round((selection.top-image.top)*sy),
                Math.round((selection.right-image.left)*sx),Math.round((selection.bottom-image.top)*sy));
        }else{
            if(!covered())return;
            pixels=front;
            float sx=pixels.getWidth()/image.width(),sy=pixels.getHeight()/(float)band.height();
            src.set(Math.round((selection.left-image.left)*sx),Math.round((sourceY(selection.top)-band.top)*sy),
                Math.round((selection.right-image.left)*sx),Math.round((sourceY(selection.bottom)-band.top)*sy));
        }
        if(pixels.isRecycled()||!src.intersect(0,0,pixels.getWidth(),pixels.getHeight()))return;
        int r=app.dp(4),radius=Math.min(app.dp(15),(int)lens.height()/4);
        paint.setStyle(Paint.Style.STROKE);paint.setColor(0xdcffffff);paint.setStrokeWidth(app.dp(2.5f));
        c.drawRoundRect(selection,r,r,paint);
        paint.setColor(0xff286dc9);paint.setStrokeWidth(app.dp(1.2f));
        c.drawRoundRect(selection,r,r,paint);
        int save=c.save();
        clip.rewind();clip.addRoundRect(lens,radius,radius,Path.Direction.CW);c.clipPath(clip);
        c.drawBitmap(pixels,src,lens,paint);
        c.restoreToCount(save);
        paint.setStrokeWidth(app.dp(2.5f));paint.setColor(0xe6ffffff);
        c.drawRoundRect(lens,radius,radius,paint);
        paint.setStrokeWidth(app.dp(1.2f));paint.setColor(0xff286dc9);
        c.drawRoundRect(lens,radius,radius,paint);
        float tickX=lens.left+lens.width()*clamp((fingerX-selection.left)/selection.width(),.10f,.90f);
        float tickY=above&&!shelf?lens.bottom:lens.top;
        paint.setStyle(Paint.Style.FILL);
        c.drawRoundRect(tickX-app.dp(10),tickY-app.dp(1.5f),tickX+app.dp(10),tickY+app.dp(1.5f),r,r,paint);
    }
}
