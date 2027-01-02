package cn.sharkode.mobile;

import android.graphics.*;
import android.view.*;
import android.widget.*;

/** Sizing and outline mirror TranscriptBalloon in RadioControl.swift. */
final class TranscriptBalloon extends FrameLayout {
    private final Main app;
    private final TextView text;
    private final ScrollView scroll;
    private final ImageButton clear;
    private final Paint paint=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path outline=new Path();
    private int gutter;
    TranscriptBalloon(Main app,Runnable edit,Runnable discard){
        super(app);this.app=app;style=app.getPreferences(0).getInt("voiceEffect",0);
        setWillNotDraw(false);setVisibility(GONE);setTransitionName("voice.transcript");
        text=app.text("",16);text.setGravity(Gravity.START);text.setIncludeFontPadding(false);text.setTextColor(Color.WHITE);
        text.setOnClickListener(v->edit.run());
        scroll=new ScrollView(app);scroll.setVerticalScrollBarEnabled(false);scroll.addView(text,-1,-2);addView(scroll);
        clear=new ImageButton(app);clear.setImageResource(app.drawableId("clear_small"));
        clear.setColorFilter(Color.WHITE);clear.setScaleType(ImageView.ScaleType.FIT_CENTER);clear.setPadding(app.dp(14),app.dp(14),app.dp(14),app.dp(14));
        clear.setContentDescription("清除草稿");clear.setBackground(StationSheet.chip(app,0,22));
        clear.setOnClickListener(v->discard.run());addView(clear,app.dp(44),app.dp(44));
        setOnClickListener(v->edit.run());
    }
    void show(String value,boolean canClear){
        if(canClear||value.isEmpty()){flights.clear();last=null;recognized=null;source=null;}if(value.isEmpty()){setVisibility(GONE);return;}
        clear.setVisibility(canClear?VISIBLE:GONE);
        gutter=app.dp(canClear?44:17);
        text.setText(value);
        if(getVisibility()!=VISIBLE){
            setVisibility(VISIBLE);
            if(android.animation.ValueAnimator.areAnimatorsEnabled()){
                setScaleX(.72f);setScaleY(.72f);setTranslationY(app.dp(14));setAlpha(0);
                animate().scaleX(1).scaleY(1).translationY(0).alpha(1).setDuration(300)
                    .setInterpolator(new android.view.animation.OvershootInterpolator(.7f)).start();
            }
        }
        requestLayout();invalidate();
    }
    @Override protected void onMeasure(int ws,int hs){
        int max=Math.min(app.dp(360),Math.max(app.dp(80),MeasureSpec.getSize(ws)-app.dp(32)));
        int width=Math.min(max,Math.max(app.dp(108),(int)Math.ceil(android.text.Layout.getDesiredWidth(text.getText(),text.getPaint()))+app.dp(18)+gutter));
        int limit=Math.min(app.dp(getResources().getConfiguration().orientation==2?70:155),Math.max(app.dp(20),MeasureSpec.getSize(hs)-app.dp(31)));
        scroll.measure(MeasureSpec.makeMeasureSpec(Math.max(1,width-app.dp(18)-gutter),MeasureSpec.EXACTLY),MeasureSpec.makeMeasureSpec(limit,MeasureSpec.AT_MOST));
        int size=MeasureSpec.makeMeasureSpec(app.dp(44),MeasureSpec.EXACTLY);
        clear.measure(size,size);
        setMeasuredDimension(width,Math.max(app.dp(51),scroll.getMeasuredHeight()+app.dp(31)));
    }
    @Override protected void onLayout(boolean changed,int l,int t,int r,int b){
        int w=r-l,h=b-t,x=app.dp(18),y=(h-app.dp(7)-scroll.getMeasuredHeight())/2,n=app.dp(44);
        scroll.layout(x,y,w-gutter,y+scroll.getMeasuredHeight());
        scroll.scrollTo(0,Math.max(0,text.getHeight()-scroll.getHeight()));
        clear.layout(w-n,0,w,n);
        setPivotX(w*.45f);setPivotY(h);
        float dp=getResources().getDisplayMetrics().density;
        float a=w/dp-1,z=h/dp-8,m=a*.45f,k=Math.min(21,z/2);
        outline.rewind();outline.moveTo(k,0);outline.lineTo(a-k,0);outline.quadTo(a,0,a,k);
        outline.lineTo(a,z-k);outline.quadTo(a,z,a-k,z);outline.lineTo(m+11,z);
        outline.cubicTo(m+5,z,m+1,z+7,m-2,z+7);outline.cubicTo(m-6,z+7,m-5,z,m-12,z);
        outline.lineTo(k,z);outline.quadTo(0,z,0,z-k);outline.lineTo(0,k);outline.quadTo(0,0,k,0);
        outline.close();Matrix matrix=new Matrix();matrix.setScale(dp,dp);matrix.postTranslate(dp*.5f,dp*.5f);outline.transform(matrix);
    }
    @Override protected void onDraw(Canvas c){
        paint.setStyle(Paint.Style.FILL);paint.setColor(0xff09090a);
        paint.setShadowLayer(app.dp(7),0,app.dp(3),0x19171717);c.drawPath(outline,paint);paint.clearShadowLayer();
        paint.setStyle(Paint.Style.STROKE);paint.setStrokeWidth(.7f*getResources().getDisplayMetrics().density);
        paint.setColor(0x38ffffff);c.drawPath(outline,paint);
        if(clear.getVisibility()==VISIBLE){
            float x=getWidth()-app.dp(22),y=app.dp(22),r=app.dp(11.5f);
            paint.setColor(0x26ffffff);c.drawCircle(x,y,r,paint);
            paint.setStyle(Paint.Style.FILL);paint.setColor(0x10ffffff);c.drawCircle(x,y,r,paint);
        }
    }
    private long correction;
    private int retracted;
    private String last,recognized;
    private View source;
    private final java.util.ArrayList<Flight> flights=new java.util.ArrayList<>();
    private final int style;
    private final Paint particles=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final int[] origin=new int[2],location=new int[2];
    private int tint(){return style==1?0xffffa642:style==0?0xff83dfff:0xff62ead0;}
    private static final class Flight {
        final int start,end;
        final long birth;
        final float[] points;
        Flight(int a,int b,long time,float[] pixels){start=a;end=b;birth=time;points=pixels;}
    }
    private float[] strokes(String glyph){
        Paint p=new Paint(text.getPaint());p.setTextSize(16);p.setColor(Color.WHITE);
        int w=Math.min(100,(int)Math.ceil(p.measureText(glyph))+2);
        Bitmap b=Bitmap.createBitmap(w,24,Bitmap.Config.ARGB_8888);
        new Canvas(b).drawText(glyph,1,12-(p.ascent()+p.descent())/2,p);
        float[] dots=new float[w*48];int n=0;
        for(int y=0;y<24;y++)for(int x=0;x<w;x++)if(Color.alpha(b.getPixel(x,y))>75){
            dots[n++]=x-w*.5f;dots[n++]=y-12;
        }
        b.recycle();return java.util.Arrays.copyOf(dots,n);
    }
    private int revisedFrom,revisedTo;
    void listen(String original,String value,View mic){
        if(style==2||!android.animation.ValueAnimator.areAnimatorsEnabled()){show(value,false);return;}
        source=mic;
        String old=recognized==null?original:recognized;recognized=value;
        last=value;
        long now=android.os.SystemClock.uptimeMillis();
        boolean restoring=now-correction<650&&old.length()<retracted;
        if(!value.startsWith(old)||restoring){
            flights.clear();
            retracted=Math.max(restoring?retracted:0,old.length());
            int a=0,b=value.length(),j=old.length();
            while(a<Math.min(b,j)&&old.charAt(a)==value.charAt(a))a++;
            while(b>a&&j>a&&old.charAt(j-1)==value.charAt(b-1)){b--;j--;}
            revisedFrom=a;revisedTo=b;correction=now;
        }else if(value.length()>old.length()){
            android.icu.text.BreakIterator iter=android.icu.text.BreakIterator.getCharacterInstance();
            iter.setText(value);
            int first=iter.last();
            for(int n=0;n<18&&first>old.length();n++)first=iter.previous();
            first=Math.max(first,old.length());
            int count=value.codePointCount(first,value.length()),i=0;
            for(int a=first;a<value.length();){
                int end=iter.following(a);
                if(end<=a)break;
                flights.add(new Flight(a,end,now+i++*Math.min(48,320/Math.max(1,count)),strokes(value.substring(a,end))));
                a=end;
            }
            while(flights.size()>18)flights.remove(0);
        }
        show(value,false);updateLetters(now);
    }
    private void updateLetters(long now){
        if(last==null)return;
        flights.removeIf(f->now-f.birth>=320);
        android.text.SpannableString styled=new android.text.SpannableString(last);
        if(!flights.isEmpty())styled.setSpan(new android.text.style.ForegroundColorSpan(0),flights.get(0).start,last.length(),33);
        if(now-correction<240&&revisedFrom<revisedTo){
            int color=(int)new android.animation.ArgbEvaluator().evaluate((now-correction)/240f,tint(),Color.WHITE);
            styled.setSpan(new android.text.style.ForegroundColorSpan(color),revisedFrom,revisedTo,33);
        }
        text.setText(styled);
    }
    @Override protected void dispatchDraw(Canvas canvas){
        super.dispatchDraw(canvas);
        if(last==null)return;
        long now=android.os.SystemClock.uptimeMillis();
        if(now-correction<260||(!flights.isEmpty()&&now-flights.get(0).birth>=320))updateLetters(now);
        if(flights.isEmpty()&&now-correction>=240){text.setText(last);last=null;source=null;return;}
        postInvalidateOnAnimation();
        android.text.Layout layout=text.getLayout();
        if(layout==null||source==null||flights.isEmpty())return;
        source.getLocationInWindow(origin);getLocationInWindow(location);
        float sx=origin[0]-location[0]+Math.min(source.getWidth()*.31f,source.getHeight()*.79f);
        float sy=origin[1]-location[1]+source.getHeight()*.5f,dp=getResources().getDisplayMetrics().density;
        for(Flight f:flights){
            float p=(now-f.birth)/320f;
            if(p<0||p>=1||f.end>layout.getText().length())continue;
            int line=layout.getLineForOffset(f.start);
            float tx=scroll.getLeft()+layout.getPrimaryHorizontal(f.start)+text.getPaint().measureText(last,f.start,f.end)/2;
            float ty=scroll.getTop()-scroll.getScrollY()+(layout.getLineTop(line)+layout.getLineBottom(line))*.5f;
            if(ty<scroll.getTop())continue;
            for(int i=0;i<f.points.length;i+=2){
                float seed=(i/2*709%991)/991f;
                float u=Math.min(1,Math.max(0,(p-seed*.19f)/.81f)),v=u*u*(3-2*u),wave=dp*(float)Math.sin(Math.PI*u);
                particles.setColor(i%4==0?Color.WHITE:tint());
                canvas.drawCircle(sx+(tx+dp*f.points[i]-sx)*v+wave*(10+seed*14)*(float)Math.sin(5*u),
                    sy+(ty+dp*f.points[i+1]-sy)*v-wave*(5+seed*10),dp*(.38f+seed*.38f),particles);
            }
        }
    }
    void depart(){
        if(!isShown()||getWidth()==0||getHeight()==0||!app.getPreferences(0).getBoolean("sendMotion",true)
                ||!android.animation.ValueAnimator.areAnimatorsEnabled())return;
        float dp=getResources().getDisplayMetrics().density;
        int w=getWidth(),h=getHeight(),left=getLeft(),top=getTop();
        Bitmap image=Bitmap.createBitmap(w,h,Bitmap.Config.ARGB_8888);
        Canvas raster=new Canvas(image);draw(raster);
        float[] points=new float[2400];int n=0;
        int step=Math.max(1,Math.round(dp));
        for(int x=0;x<w;x+=step)for(int y=0;y<h;y+=step){
            int pixel=image.getPixel(x,y);
            if(Color.alpha(pixel)>65&&Color.red(pixel)>32&&(x/step+3*y/step)%4==0){
                int at=n<1200?n:(int)(Math.random()*(n+1));n++;
                if(at<1200){points[2*at]=x;points[2*at+1]=y;}
            }
        }
        int count=Math.min(n,1200);
        ViewGroup stage=app.stage;
        View ghost=new View(app){
            final long birth=android.os.SystemClock.uptimeMillis();
            final Paint brush=new Paint(Paint.ANTI_ALIAS_FLAG);
            final LinearGradient fade=new LinearGradient(0,0,.32f*w,0,0,Color.WHITE,Shader.TileMode.CLAMP);
            final Matrix offset=new Matrix();
            final Paint mask=new Paint();
            {mask.setShader(fade);mask.setXfermode(new PorterDuffXfermode(PorterDuff.Mode.DST_IN));}
            @Override protected void onDraw(Canvas c){
                float p=(android.os.SystemClock.uptimeMillis()-birth)/500f;
                if(p>=1)return;
                c.translate(left,top);
                int layer=c.saveLayer(0,0,w,h,null);
                c.drawBitmap(image,0,0,null);
                offset.setTranslate((1.48f*p-.32f)*w,0);fade.setLocalMatrix(offset);
                c.drawRect(0,0,w,h,mask);c.restoreToCount(layer);
                brush.setTextSize(dp*5);
                for(int i=0;i<count;i++){
                    float seed=(i*773%997)/997f,x=points[2*i],y=points[2*i+1];
                    float age=(p-.59f*x/w-seed*.06f)/.35f;
                    if(age<=0||age>=1)continue;
                    float drift=age*(8+seed*29)*dp;
                    x+=drift*(.85f+(float)Math.cos(i*2.39996));y+=drift*((float)Math.sin(i*2.39996)-.55f);
                    brush.setColor(i%4==0?(style==1?Color.YELLOW:Color.WHITE):tint());
                    if(style==0&&i%9==0)c.drawText("01+X",i%4,i%4+1,x,y,brush);
                    else c.drawCircle(x,y,dp*(.72f+seed*.95f)*(1-age*age),brush);
                }
                postInvalidateOnAnimation();
            }
        };
        ghost.layout(0,0,stage.getWidth(),stage.getHeight());
        stage.getOverlay().add(ghost);
        app.main.postDelayed(()->stage.getOverlay().remove(ghost),520);
    }
}
