package cn.sharkode.mobile;

import android.animation.*;
import android.graphics.*;
import android.os.Build;
import android.view.*;
import android.widget.FrameLayout;
import android.widget.ImageView;

/** Keeps the last composited screen above the workspace until the destination is ready. */
final class WindowWave {
    private final Main app;
    private int serial;
    private SweepCover cover;
    private ValueAnimator animation;
    private boolean started;
    private final Runnable timeout=this::clear;
    WindowWave(Main app){this.app=app;}

    private PointF source;
    static PointF centerInRoot(View mark,View root){
        int[] point=new int[2],base=new int[2];
        mark.getLocationOnScreen(point);
        root.getLocationOnScreen(base);
        return new PointF(point[0]-base[0]+mark.getWidth()/2f,point[1]-base[1]+mark.getHeight()/2f);
    }
    void star(View button,PointF badge,Runnable update){
        PointF origin=badge!=null?badge:centerInRoot(button,app.root);
        transition(app.getPreferences(0).getBoolean("windowWave",true),update,false,origin);
    }
    void change(boolean enabled,Runnable update){
        transition(enabled,update,false,null);
    }
    // A saved pairing must be rendered even if a pause cancels the asynchronous capture.
    void connected(){
        transition(app.getPreferences(0).getBoolean("windowWave",true),app::layout,true,null);
    }
    private void transition(boolean enabled,Runnable update,boolean immediate,PointF anchor){
        clear();
        if(!enabled||!ValueAnimator.areAnimatorsEnabled()||app.root.getWidth()==0||app.root.getHeight()==0){update.run();return;}
        source=anchor;final int id=serial;
        int[] origin=new int[2];
        app.root.getLocationInWindow(origin);
        int w=app.root.getWidth(),h=app.root.getHeight();
        Rect rect=new Rect(origin[0],origin[1],origin[0]+w,origin[1]+h);
        // Avoid two full-resolution 4K layers on large displays.
        double scale=Math.min(1,Math.sqrt(3200000d/(w*(double)h)));
        Bitmap bitmap=Bitmap.createBitmap(Math.max(1,(int)(w*scale)),Math.max(1,(int)(h*scale)),Bitmap.Config.ARGB_8888);
        try{
            WorkspaceCapture.copy(app,rect,bitmap,status->{
                if(id!=serial||app.isDestroyed())return;
                if(!immediate)update.run();
                if(status!=PixelCopy.SUCCESS)return;
                FrameLayout decor=app.findViewById(android.R.id.content);
                cover=new SweepCover(app);cover.source=source;
                cover.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
                cover.setScaleType(ImageView.ScaleType.FIT_XY);
                cover.setImageBitmap(bitmap);
                decor.addView(cover,new FrameLayout.LayoutParams(-1,-1));
                app.main.postDelayed(timeout,4000);
                if(!app.watching()||!app.frame.isEmpty())app.root.postOnAnimation(this::ready);
            });
        }catch(IllegalArgumentException ex){update.run();return;}
        if(immediate)update.run();
    }

    void frameAvailable(){if(cover!=null&&!started)app.stage.postOnAnimation(this::ready);}
    void ready(){
        if(cover==null||started)return;
        started=true;app.main.removeCallbacks(timeout);
        if(Build.VERSION.SDK_INT>=33)try{
            Lens lens=new Lens(app.root,cover,source);
            animate(2580,lens::draw);
            return;
        }catch(RuntimeException unsupported){app.root.setRenderEffect(null);cover.setRenderEffect(null);}
        animate(980,cover::sweep);
    }
    /** A bottom-origin expanding wave on devices without RuntimeShader. */
    private static final class SweepCover extends ImageView{
        final Path mask=new Path();
        final Paint rim=new Paint(Paint.ANTI_ALIAS_FLAG);
        final Matrix transform=new Matrix();
        final RadialGradient sheen=new RadialGradient(0,0,1,
            new int[]{0x0032ade6,0x3832ade6,0x99ffffff,0x4aaf52de,0x00af52de},
            new float[]{0,.82f,.90f,.94f,1},Shader.TileMode.CLAMP);
        PointF source;float progress;
        SweepCover(Main app){super(app);rim.setShader(sheen);}
        void sweep(float p){progress=1-(1-p)*(1-p);invalidate();}
        @Override protected void onDraw(Canvas canvas){
            if(progress<=0){super.onDraw(canvas);return;}
            float x=source==null?getWidth()*.5f:source.x,y=source==null?getHeight():source.y;
            float radius=(float)Math.hypot(Math.max(x,getWidth()-x),Math.max(y,getHeight()-y))*progress*1.14f;
            mask.rewind();mask.addCircle(x,y,radius,Path.Direction.CW);
            int save=canvas.save();canvas.clipOutPath(mask);super.onDraw(canvas);canvas.restoreToCount(save);
            float extent=radius/.9f;
            transform.setScale(extent,extent);transform.postTranslate(x,y);sheen.setLocalMatrix(transform);
            rim.setAlpha(Math.round(255*Math.min(1,(1-progress)*3)));canvas.drawCircle(x,y,extent,rim);
        }
    }
    interface Frame {void draw(float p);}
    private void animate(long duration,Frame each){
        animation=ValueAnimator.ofFloat(0,1);
        animation.setDuration(duration);
        animation.setInterpolator(new android.view.animation.LinearInterpolator());
        animation.addUpdateListener(v->each.draw((float)v.getAnimatedValue()));
        animation.addListener(new AnimatorListenerAdapter(){
            public void onAnimationEnd(Animator a){clear();}
        });
        animation.start();
    }
    void clear(){
        serial++;source=null;started=false;app.main.removeCallbacks(timeout);
        if(animation!=null){animation.removeAllListeners();animation.removeAllUpdateListeners();animation.cancel();animation=null;}
        if(cover!=null){ViewGroup parent=(ViewGroup)cover.getParent();if(parent!=null)parent.removeView(cover);cover=null;}
        if(Build.VERSION.SDK_INT>=31 && app.root!=null)app.root.setRenderEffect(null);
    }

    @android.annotation.TargetApi(33)
    private static final class Lens {
        final View live,old;
        final RuntimeShader a,b;
        final android.view.animation.PathInterpolator travel=new android.view.animation.PathInterpolator(.36f,.72f,.52f,1f);
        final PointF origin;
        Lens(View live,View old,PointF origin){
            this.origin=origin;
            this.live=live;this.old=old;
            try(java.util.Scanner in=new java.util.Scanner(live.getContext().getAssets().open("window-wave.agsl"),"UTF-8")){
                String source=in.useDelimiter("\\A").next();a=new RuntimeShader(source);b=new RuntimeShader(source);
            }catch(java.io.IOException e){throw new IllegalStateException(e);}
        }
        void draw(float p){apply(live,a,p,-1);apply(old,b,p,1);}
        void apply(View v,RuntimeShader shader,float p,float side){
            if(v.getWidth()<1||v.getHeight()<1)return;
            shader.setFloatUniform("size",(float)v.getWidth(),(float)v.getHeight());
            shader.setFloatUniform("origin",origin==null?-1f:origin.x,origin==null?-1f:origin.y);
            shader.setFloatUniform("time",p*2.58f);
            shader.setFloatUniform("side",side);
            shader.setFloatUniform("density",v.getResources().getDisplayMetrics().density);
            shader.setFloatUniform("moved",travel.getInterpolation(Math.max(0,Math.min(1,(p*2.58f-.28f)/2.3f))));
            v.setRenderEffect(RenderEffect.createRuntimeShaderEffect(shader,"page"));
        }
    }
}
