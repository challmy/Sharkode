package cn.sharkode.mobile;

import android.graphics.*;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.widget.ImageView;
import java.io.IOException;
import java.util.Scanner;

/** Reflect the silver finish as the symbol turns. Older devices use a gradient mask. */
final class VoiceMark extends ImageView {
    private static String program;
    private Lens lens;
    VoiceMark(Main app,boolean pilot,int size){
        super(app);
        Drawable logo=app.getDrawable(app.drawableId(pilot?"pilot_mark":"skydive_mark")).mutate();
        logo.setTint(Color.WHITE);
        setImageDrawable(logo);
        int inset=app.dp(4);
        setPadding(inset,inset,inset,inset);
        if(Build.VERSION.SDK_INT>=33){
            try{
                if(program==null)try(Scanner input=new Scanner(app.getAssets().open("voice-silver.agsl"),"UTF-8")){
                    program=input.useDelimiter("\\A").next();
                }
                lens=new Lens(size,getResources().getDisplayMetrics().density);
                turn(0);
            }catch(IOException|RuntimeException e){
                android.util.Log.w("VoiceMark","Using gradient finish",e);
                lens=null;
            }
        }
        if(lens==null){
            Bitmap silver=Bitmap.createBitmap(size,size,Bitmap.Config.ARGB_8888);
            Canvas canvas=new Canvas(silver);
            logo.setBounds(inset,inset,size-inset,size-inset);
            logo.draw(canvas);
            Paint paint=new Paint(Paint.ANTI_ALIAS_FLAG);
            paint.setShader(new LinearGradient(0,0,size*.3f,size,
                new int[]{0xff727885,0xffffffff,0xff929aa6,0xffffffff,0xff666e7e,0xfff5f7ff,0xff939cab},
                new float[]{0,.2f,.4f,.51f,.58f,.78f,1},Shader.TileMode.CLAMP));
            paint.setXfermode(new PorterDuffXfermode(PorterDuff.Mode.SRC_IN));
            canvas.drawRect(0,0,size,size,paint);
            setPadding(0,0,0,0);
            setImageBitmap(silver);
        }
    }
    void turn(float degrees){
        setRotationY(degrees);
        if(lens!=null)setRenderEffect(lens.frame((float)Math.sin(Math.toRadians(degrees))));
    }
    private static final class Lens {
        final RuntimeShader shader=new RuntimeShader(program);
        Lens(int size,float density){
            shader.setFloatUniform("size",size);
            shader.setFloatUniform("density",density);
        }
        RenderEffect frame(float tilt){
            shader.setFloatUniform("tilt",tilt);
            return RenderEffect.createRuntimeShaderEffect(shader,"mark");
        }
    }
}
