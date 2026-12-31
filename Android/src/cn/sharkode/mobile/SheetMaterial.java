package cn.sharkode.mobile;

import android.graphics.*;
import android.graphics.drawable.Drawable;
import android.view.PixelCopy;
import android.view.View;

/** Frost the obscured portion of the workspace while retaining native interactive sheet contents. */
final class SheetMaterial extends Drawable {
    private final Main app;
    private final View sheet;
    private final boolean floating;
    private final Paint paint=new Paint(Paint.ANTI_ALIAS_FLAG|Paint.FILTER_BITMAP_FLAG);
    private final int[] origin=new int[2],position=new int[2];
    private final Matrix transform=new Matrix();
    private final RectF shape=new RectF();
    private BitmapShader backdrop;
    private static final java.util.concurrent.Executor worker=java.util.concurrent.Executors.newSingleThreadExecutor();
    private int revision;

    void clear(){++revision;backdrop=null;}
    private int sampledWidth,sampledHeight;
    SheetMaterial(Main app,View sheet,boolean floating){
        this.app=app;this.sheet=sheet;this.floating=floating;
    }
    void sample(){
        int generation=revision;
        View source=app.getWindow().getDecorView();
        int w=source.getWidth(),h=source.getHeight();
        if(w<=0||h<=0)return;
        source.getLocationOnScreen(origin);
        // Each texel represents four logical points. This keeps the material cheap even on UHD devices.
        int step=Math.max(2,app.dp(4));Bitmap sample=Bitmap.createBitmap(Math.max(1,w/step),Math.max(1,h/step),Bitmap.Config.ARGB_8888);
        try{
            WorkspaceCapture.copy(app,new Rect(0,0,w,h),sample,status->{
                if(generation!=revision||status!=PixelCopy.SUCCESS||!sheet.isAttachedToWindow())return;
                worker.execute(()->{
                int sw=sample.getWidth(),sh=sample.getHeight();
                int[] pixels=new int[sw*sh],pass=new int[pixels.length];sample.getPixels(pixels,0,sw,0,0,sw,sh);
                for(int round=0;round<3;round++){average(pixels,pass,sw,sh,true);average(pass,pixels,sw,sh,false);}
                sample.setPixels(pixels,0,sw,0,0,sw,sh);
                app.main.post(()->{
                if(generation!=revision||!sheet.isAttachedToWindow())return;
                sampledWidth=sw;sampledHeight=sh;
                backdrop=new BitmapShader(sample,Shader.TileMode.CLAMP,Shader.TileMode.CLAMP);invalidateSelf();
                });
                });
            });
        }catch(IllegalArgumentException ignored){invalidateSelf();}
    }
    private static void average(int[] in,int[] out,int w,int h,boolean across){
        int lines=across?h:w,count=across?w:h,step=across?1:w,r=4;
        for(int k=0;k<lines;k++){
            int base=across?k*w:k,red=0,green=0,blue=0;
            for(int j=-r;j<=r;j++){int c=in[base+step*Math.min(count-1,Math.max(0,j))];red+=Color.red(c);green+=Color.green(c);blue+=Color.blue(c);}
            for(int j=0;j<count;j++){
                out[base+j*step]=Color.rgb(red/9,green/9,blue/9);
                int rm=in[base+Math.max(0,j-r)*step],add=in[base+Math.min(count-1,j+r+1)*step];
                red+=Color.red(add)-Color.red(rm);green+=Color.green(add)-Color.green(rm);blue+=Color.blue(add)-Color.blue(rm);
            }
        }
    }
    private boolean voice;
    private Shader voiceMask;
    private int maskWidth,maskHeight;
    void useVoiceMask(){voice=true;}
    private void drawVoiceMask(Canvas canvas){
        int w=getBounds().width(),h=getBounds().height();
        if(w<1||h<1)return;
        if(voiceMask==null||maskWidth!=w||maskHeight!=h){
            maskWidth=w;maskHeight=h;
            voiceMask=new RadialGradient(w*.5f,w*.5f,w*.5f,
                new int[]{0xff000000,0xff000000,0xf0000000,0xb3000000,0x57000000,0x14000000,0},
                new float[]{0,.40f,.50f,.61f,.73f,.87f,1},Shader.TileMode.CLAMP);
            Matrix oval=new Matrix();oval.setScale(1,h/(float)w);voiceMask.setLocalMatrix(oval);
        }
        paint.setShader(voiceMask);paint.setAlpha(68);
        canvas.drawRect(getBounds(),paint);
        if(backdrop!=null){
            sheet.getLocationOnScreen(position);
            View source=app.getWindow().getDecorView();
            transform.setScale(source.getWidth()/(float)sampledWidth,source.getHeight()/(float)sampledHeight);
            transform.postTranslate(origin[0]-position[0],origin[1]-position[1]);
            backdrop.setLocalMatrix(transform);
            paint.setShader(new ComposeShader(voiceMask,backdrop,PorterDuff.Mode.SRC_IN));
            paint.setAlpha(44);canvas.drawRect(getBounds(),paint);
        }
        paint.setShader(null);paint.setAlpha(255);
    }
    public void draw(Canvas c){
        if(voice){drawVoiceMask(c);return;}
        shape.set(getBounds());float radius=app.dp(floating?34:30);
        if(!floating)shape.bottom+=radius;
        if(backdrop!=null){
            sheet.getLocationOnScreen(position);View source=app.getWindow().getDecorView();
            transform.setScale(source.getWidth()/(float)sampledWidth,source.getHeight()/(float)sampledHeight);
            transform.postTranslate(origin[0]-position[0],origin[1]-position[1]);backdrop.setLocalMatrix(transform);
            paint.setColor(-1);paint.setShader(backdrop);c.drawRoundRect(shape,radius,radius,paint);paint.setShader(null);
        }
        {
            paint.setColor(backdrop==null?0xffefefef:floating?0xa8f5f4f1:0x99f1f1f6);c.drawRoundRect(shape,radius,radius,paint);
        }
        paint.setStyle(Paint.Style.STROKE);paint.setStrokeWidth(1);paint.setColor(0x83ffffff);
        shape.inset(.5f,.5f);c.drawRoundRect(shape,radius,radius,paint);paint.setStyle(Paint.Style.FILL);
    }
    public void setAlpha(int alpha){}
    public void setColorFilter(ColorFilter filter){}
    public int getOpacity(){return PixelFormat.TRANSLUCENT;}
}
