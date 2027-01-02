package cn.sharkode.mobile;

import android.graphics.*;
import android.view.View;
import android.os.SystemClock;
import android.animation.ValueAnimator;

final class VoiceGravity {
    private final Paint ink=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint glow=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final String glyphs="01X7:9+S2";
    private String previous="";
    private long start,burst;
    private boolean wasActive;
    private final Path bounds=new Path();
    private int palette=-1;
    private float[] old, fresh;
    private int width;
    private float font;
    private static float unit(float x){return Math.min(1,Math.max(0,x));}
    private float[] sample(String text){
        Paint p=new Paint(ink);p.setTextSize(18);p.setColor(Color.WHITE);
        int w=Math.min(420,(int)Math.ceil(p.measureText(text))+2);
        Bitmap b=Bitmap.createBitmap(w,26,Bitmap.Config.ALPHA_8);
        new Canvas(b).drawText(text,w*.5f,13-(p.ascent()+p.descent())/2,p);
        float[] dots=new float[2*w*26];int count=0;
        for(int j=0;j<26;j++)for(int i=0;i<w;i++)if(Color.alpha(b.getPixel(i,j))>75){
            dots[count++]=i-w*.5f;dots[count++]=j-13;
        }
        b.recycle();return java.util.Arrays.copyOf(dots,count);
    }
    private void scatter(Canvas c,float[] dots,float progress,boolean reverse,float x,float y,float r,float tx,float room){
        if(dots==null||progress>=1)return;
        float half=1;
        for(int i=0;i<dots.length;i+=2)half=Math.max(half,Math.abs(dots[i]));
        float scale=Math.min(font/18,room/(2*half));
        ink.setColor(Color.WHITE);
        ink.setAlpha(reverse?(int)(255*unit((1-progress)*3.3f)):255);
        for(int i=0;i<dots.length;i+=2){
            float seed=(i*7919%997)/997f;
            float p=unit(((reverse?1-progress:progress)-(.5f-dots[i]/(2*half))*.35f-seed*.12f)/.53f);
            if(p>=1)continue;
            if(!reverse){
                double angle=i*1.1999815;
                float reach=p*p*(5+seed*24)*scale;
                c.drawCircle(tx+dots[i]*scale+reach*(float)Math.cos(angle),y+dots[i+1]*scale+reach*(float)Math.sin(angle),(.55f+.2f*seed)*(1-p)*scale,ink);
                continue;
            }
            float k=p*p*(3-2*p),a=5.2f*k+seed*.65f;
            float px=(tx+dots[i]*scale)*(1-k)+(x+r*(float)Math.cos(a))*k;
            float py=y+dots[i+1]*scale*(1-k)-(float)Math.sin(Math.PI*k)*r*(1+seed)+(float)Math.sin(a)*r*k;
            c.drawCircle(px,py,(.48f+seed*.39f)*scale,ink);
        }
    }
    private void halo(Canvas c,float x,float y,float w,float h,int alpha){
        glow.setAlpha(alpha);c.save();c.translate(x,y);c.scale(w,h);c.drawCircle(0,0,1,glow);c.restore();
    }
    boolean draw(View view,Canvas c,String label,boolean orb,float power,boolean active,int style){
        if(style==2)return false;
        boolean motion=ValueAnimator.areAnimatorsEnabled()&&view.isShown()&&view.getWindowVisibility()==View.VISIBLE;
        long now=SystemClock.uptimeMillis();
        float t=motion?(now%3600000)/1000f:0;
        int h=view.getHeight(),w=view.getWidth();
        float density=view.getResources().getDisplayMetrics().density;
        if(w<=0||h<=0)return true;
        if(wasActive&&!active&&motion)burst=now;
        wasActive=active;
        float elapsedBurst=(now-burst)/560f;
        float span=orb?h:Math.min(h,w*.37f);
        float y=h/2f,x=orb?w/2f:Math.min(w*.31f,span*.79f);
        float r=Math.min(span,w)*(orb?.193f:.222f)*(1+.11f*unit(1-elapsedBurst*1.56f));
        int tint=style==1?0xffffa642:0xff8ccfff;
        if(palette!=style||width!=h){
            glow.setShader(new RadialGradient(0,0,1,new int[]{tint&0xaaffffff,tint&0x3bffffff,tint&0xffffff},new float[]{.27f,.6f,1},Shader.TileMode.CLAMP));
            palette=style;width=h;
        }
        bounds.rewind();bounds.addRoundRect(0,0,w,h,y,y,Path.Direction.CW);
        c.save();c.clipPath(bounds);
        halo(c,x,y,r*3.15f,r*3.15f,255);
        double angle=-.13+(active?.23:.115)*Math.sin(t*2.45),tilt=.112+.06*Math.sin(t*2.05);
        float aspect=orb?.59f:.93f;
        c.save();c.translate(x,y);c.rotate((float)Math.toDegrees(angle));
        halo(c,0,0,r*3.92f*aspect,r*.90f,240);
        float extent=r*(.85f+.28f*unit(power));
        halo(c,r*1.18f*(float)Math.cos(t*3.1),r*1.18f*(float)Math.sin(t*3.1),extent,extent,245);
        ink.setTextAlign(Paint.Align.CENTER);
        ink.setColor(style==1?0xffffc770:0xffeefaff);
        for(int ring=0;ring<12;ring++){
            double band=ring/11.,radius=1.09+2.98*band,phase=t*(1.48-.98*band)+ring*.23;
            int count=(int)(22+band*49);
            double energy=Math.pow(1-band,1.18);
            for(int i=0;i<count;i++){
                double theta=i*2*Math.PI/count+phase,z=radius*Math.sin(theta),perspective=8/(8-z);
                double dx=radius*Math.cos(theta)*perspective*aspect+band*(.51+.22*unit(power))*Math.sin(t*2.3);
                double edge=Math.abs(dx)/(4.25*aspect);
                if(edge>=1)continue;
                double elevation=(.115+.08*unit(power))*Math.sin(theta*3+t*2.1+band*4)+.045*Math.sin(theta*5-t+band*6);
                double dy=(z*tilt+elevation)*perspective+Math.copySign(Math.exp(-dx*dx*.68)*(.8+band*.47),z);
                if(dx*dx+dy*dy<.90)continue;
                float px=(float)dx*r,py=(float)dy*r;
                float size=(float)((.43+.49*energy)*perspective)*r;
                double sweep=Math.pow(Math.max(0,Math.cos(Math.atan2(dy,dx)-t*3.1)),6);
                float light=unit((float)((.32+.62*energy)*(1-edge*edge)*(.85+.36*sweep+.13*power)));
                if(!orb)light*=unit((float)((3.28*aspect-dx)/1.15));
                light*=unit((float)(y-Math.abs(py*Math.cos(angle)+px*Math.sin(angle)))/(.14f*h));
                if(light<.02f)continue;
                if(z < -2.25||z>2.6){
                    ink.setAlpha((int)(light*62));c.drawCircle(px,py,.22f*size,ink);
                    light*=.52f;
                }
                ink.setAlpha((int)(255*light));
                if(style==1)c.drawCircle(px,py,.107f*size,ink);
                else {
                    int k=(i+ring*3)%glyphs.length();
                    ink.setTextSize(Math.max(1,Math.round(.367f*size)));
                    c.drawText(glyphs,k,k+1,px,py+size*.12f,ink);
                }
            }
        }
        c.restore();
        if(motion&&elapsedBurst<1){
            ink.setColor(tint);ink.setAlpha((int)(255*(1-elapsedBurst)));ink.setStrokeWidth(density*.84f);
            for(int i=0;i<145;i++){
                double a=i*2.399963,dist=r*(1+(1.7+1.6*Math.abs(Math.sin(a*13)))*(1-Math.pow(1-elapsedBurst,3)));
                float u=(float)Math.cos(a),v=(float)Math.sin(a),length=3*density*(1-elapsedBurst);
                float px=x+(float)dist*u,py=y+(float)dist*v*.78f;
                c.drawLine(px,py,px+u*length,py+v*length,ink);
            }
        }
        if(!orb){
            if(!label.equals(previous)){
                start=previous.isEmpty()?0:now;
                old=fresh;fresh=motion?sample(label):null;previous=label;
            }
            float elapsed=motion&&start!=0?(now-start)/1000f:1;
            float room=Math.max(1,w-x-.55f*span-12*density),tx=w-10*density-room/2;
            ink.setTextSize(Math.min(18*density,span*.32f));
            font=ink.getTextSize()*unit(room/Math.max(1,ink.measureText(label)));ink.setTextSize(font);
            if(elapsed<.64f){
                scatter(c,old,elapsed/.27f,false,x,y,r,tx,room);
                scatter(c,fresh,(elapsed-.08f)/.52f,true,x,y,r,tx,room);
            }
            ink.setColor(Color.WHITE);ink.setAlpha((int)(255*unit((elapsed-.50f)/.14f)));
            c.drawText(label,tx,y-(ink.ascent()+ink.descent())/2,ink);
        }
        ink.setColor(Color.WHITE);c.drawCircle(x,y,r+density*.65f,ink);
        ink.setColor(Color.BLACK);c.drawCircle(x,y,r,ink);
        c.restore();
        if(motion)view.postInvalidateOnAnimation();
        return true;
    }
}
