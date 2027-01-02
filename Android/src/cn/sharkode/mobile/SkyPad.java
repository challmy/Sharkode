package cn.sharkode.mobile;

import android.graphics.*;
import android.graphics.drawable.Drawable;
import android.view.*;

final class SkyPad extends View {
    private final Main app;
    private final SkyTalk sky;
    private final boolean orb;
    private final Drawable symbol;
    private final Paint fill=new Paint(1),rim=new Paint(1),ink=new Paint(1);
    private final Matrix orbit=new Matrix();
    private final RectF box=new RectF();
    SkyPad(Main app,SkyTalk sky,boolean orb){
        super(app);this.app=app;this.sky=sky;this.orb=orb;
        symbol=app.getDrawable(app.drawableId(sky.pilot?"pilot_mark":"skydive_mark")).mutate();symbol.setTint(Color.WHITE);
        fill.setColor(orb?0x22505c78:Color.BLACK);
        rim.setStyle(Paint.Style.STROKE);
        ink.setColor(Color.WHITE);ink.setTypeface(Typeface.create("sans-serif-medium",0));
        ink.setStrokeCap(Paint.Cap.ROUND);ink.setStrokeWidth(app.dp(2));
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        refresh();
    }
    void refresh(){
        String label=sky.status.isEmpty()?(sky.pilot?"按住 · Pilot":"按住 · Skydive"):sky.status;
        if(!label.equals(getContentDescription()))setContentDescription(label);
        invalidate();
    }
    @Override protected void onSizeChanged(int w,int h,int oldW,int oldH){
        rim.setShader(new SweepGradient(w/2f,h/2f,
            new int[]{0xff5b6470,0xff9ba5b3,0xffb8dfff,Color.WHITE,0xffc9a8e1,0xff616372,0xff5b6470},
            new float[]{0,65/360f,110/360f,138/360f,167/360f,210/360f,1}));
    }
    private final VoiceGravity gravity=new VoiceGravity();
    private final int effect=appPref();
    private int appPref(){return ((Main)getContext()).getPreferences(0).getInt("voiceEffect",0);}
    @Override protected void onDraw(Canvas c){
        float mid=getHeight()/2f;
        boolean animate=isShown() && getWindowVisibility()==VISIBLE && android.animation.ValueAnimator.areAnimatorsEnabled();
        float angle=animate?(android.os.SystemClock.uptimeMillis()%4000)*.09f:0;
        orbit.setRotate(angle-90,getWidth()/2f,mid);
        rim.getShader().setLocalMatrix(orbit);
        if(animate)postInvalidateOnAnimation();
        float inset=app.getResources().getDisplayMetrics().density*(sky.active?1.3f:.95f);
        box.set(inset,inset,getWidth()-inset,getHeight()-inset);
        rim.setShadowLayer(app.dp(4),0,0,sky.active?0x595856d6:0x245856d6);
        c.drawRoundRect(box,mid,mid,fill);rim.setStrokeWidth(2*inset);c.drawRoundRect(box,mid,mid,rim);
        String label=orb?"":getContentDescription().toString();
        if(gravity.draw(this,c,label,orb,sky.power,sky.active,effect))return;
        float room=Math.max(1,getWidth()-app.dp(58));
        ink.setTextSize(app.dp(17));
        float width=ink.measureText(label);
        if(width>room){ink.setTextSize(ink.getTextSize()*room/width);width=room;}
        float gap=app.dp(sky.pilot?33:30);
        float x=sky.continuous?app.dp(20):(getWidth()-width-gap)/2f;
        if(!orb)c.drawText(label,x+gap,mid-(ink.ascent()+ink.descent())*.5f,ink);
        c.save();c.translate(orb?getWidth()/2f:x+(gap-app.dp(10))/2,mid);
        if(sky.continuous){
            ink.setStrokeWidth(Math.max(1,app.dp(1.6f)));
            float radius=app.dp(orb?15:17)*(1+.04f*sky.power);
            for(int i=0;i<240;i++){
                double y=1-2*i/239.,a=i*2.399963+Math.toRadians(angle)*1.5,r=Math.sqrt(1-y*y);
                ink.setColor(Color.argb((int)(150+90*r*Math.sin(a)),155,164,255));
                c.drawPoint((float)(radius*r*Math.cos(a)),(float)(radius*y),ink);
            }
            ink.setColor(Color.WHITE);ink.setStrokeWidth(app.dp(2));c.restore();return;
        }
        float scale=1+sky.power*.38f;c.scale(scale,scale);
        if(sky.active){
            for(int i=-2;i<=2;i++){
                float a=app.dp(i*4),b=app.dp(i==0?9:Math.abs(i)==1?6:3);c.drawLine(a,-b,a,b,ink);
            }
        }else{int r=app.dp(sky.pilot?11.5f:10);symbol.setBounds(-r,-r,r,r);symbol.draw(c);}
        c.restore();
    }
    @Override public boolean onTouchEvent(MotionEvent event){
        switch(event.getActionMasked()){
            case MotionEvent.ACTION_DOWN:
                getParent().requestDisallowInterceptTouchEvent(true);sky.press(this);break;
            case MotionEvent.ACTION_CANCEL:case MotionEvent.ACTION_UP:case MotionEvent.ACTION_POINTER_DOWN:
                sky.release(this,event.getActionMasked()==MotionEvent.ACTION_UP);break;
        }
        return true;
    }
    @Override protected void onDetachedFromWindow(){sky.release(this,false);super.onDetachedFromWindow();}
}
