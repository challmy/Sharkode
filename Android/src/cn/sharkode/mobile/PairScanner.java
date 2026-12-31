package cn.sharkode.mobile;

import android.app.Activity;
import android.content.Intent;
import android.graphics.*;
import android.hardware.Camera;
import android.os.Bundle;
import android.view.*;
import android.widget.*;
import com.google.zxing.*;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

@SuppressWarnings("deprecation")
public final class PairScanner extends Activity implements SurfaceHolder.Callback {
    private Camera camera;
    private SurfaceView preview;
    private TextView status;
    private final ExecutorService decoding=Executors.newSingleThreadExecutor();
    private boolean active;

    @Override public void onCreate(Bundle state){
        super.onCreate(state);
        FrameLayout page=new FrameLayout(this);page.setBackgroundColor(Color.BLACK);
        getWindow().setStatusBarColor(Color.TRANSPARENT);
        getWindow().setNavigationBarColor(Color.BLACK);
        float density=getResources().getDisplayMetrics().density;
        preview=new SurfaceView(this);page.addView(preview,-1,-1);
        page.addView(new View(this){
            final Paint pen=new Paint(Paint.ANTI_ALIAS_FLAG);
            final RectF box=new RectF();
            @Override protected void onDraw(Canvas canvas){
                float w=getWidth(),h=getHeight(),side=Math.min(w*.73f,h*.53f);
                box.set((w-side)/2,h*.46f-side/2,(w+side)/2,h*.46f+side/2);
                int frame=canvas.save();
                canvas.clipOutRect(box);canvas.drawColor(0x8c000000);canvas.restoreToCount(frame);
                pen.setColor(Color.WHITE);pen.setStrokeWidth(3*density);pen.setStrokeCap(Paint.Cap.ROUND);
                for(int i=0;i<4;i++){
                    float x=i%2==0?box.left:box.right,y=i<2?box.top:box.bottom;
                    canvas.drawLine(x,y,x+(i%2==0?1:-1)*22*density,y,pen);
                    canvas.drawLine(x,y,x,y+(i<2?1:-1)*22*density,pen);
                }
            }
        },-1,-1);
        TextView title=new TextView(this);title.setGravity(Gravity.CENTER);title.setTextColor(-1);
        title.setText("扫描绑定码");title.setTextSize(19);title.setTypeface(Typeface.DEFAULT_BOLD);
        FrameLayout.LayoutParams top=new FrameLayout.LayoutParams(-1,(int)(48*density),Gravity.TOP);
        top.topMargin=(int)(40*density);page.addView(title,top);
        status=new TextView(this);status.setText("请将电脑端 Sharkode 的二维码放入框内");
        status.setTextSize(15);status.setTextColor(-1);status.setGravity(Gravity.CENTER);
        FrameLayout.LayoutParams info=new FrameLayout.LayoutParams(-1,-2,Gravity.BOTTOM);
        info.bottomMargin=(int)(122*density);page.addView(status,info);
        TextView cancel=new TextView(this);cancel.setText("取消");cancel.setGravity(Gravity.CENTER);
        cancel.setTextSize(16);cancel.setTextColor(-1);
        android.graphics.drawable.GradientDrawable pill=new android.graphics.drawable.GradientDrawable();
        pill.setColor(0x553e3e40);pill.setStroke(1,0x80ffffff);pill.setCornerRadius(25*density);
        cancel.setBackground(pill);cancel.setOnClickListener(v->finish());
        FrameLayout.LayoutParams bottom=new FrameLayout.LayoutParams((int)(112*density),(int)(46*density),Gravity.BOTTOM|Gravity.CENTER_HORIZONTAL);
        bottom.bottomMargin=(int)(42*density);page.addView(cancel,bottom);
        setContentView(page);preview.getHolder().addCallback(this);
    }
    public void surfaceCreated(SurfaceHolder h){start();}
    public void surfaceChanged(SurfaceHolder h,int format,int w,int height){}
    public void surfaceDestroyed(SurfaceHolder h){stop();}
    protected void onResume(){super.onResume();active=true;start();}
    protected void onPause(){active=false;stop();super.onPause();}
    protected void onDestroy(){decoding.shutdownNow();super.onDestroy();}
    private void start(){
        if(!active||camera!=null||!preview.getHolder().getSurface().isValid())return;
        try{
            int id=0;
            Camera.CameraInfo info=new Camera.CameraInfo();
            for(int i=0;i<Camera.getNumberOfCameras();i++){
                Camera.getCameraInfo(i,info);id=i;if(info.facing==Camera.CameraInfo.CAMERA_FACING_BACK)break;
            }
            camera=Camera.open(id);Camera.Parameters p=camera.getParameters();
            p.setPreviewFormat(ImageFormat.NV21);
            if(p.getSupportedFocusModes()!=null&&p.getSupportedFocusModes().contains(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE))
                p.setFocusMode(Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE);
            camera.setParameters(p);
            int degrees=getWindowManager().getDefaultDisplay().getRotation()*90;
            int rotation=(info.orientation-degrees+360)%360;
            camera.setDisplayOrientation(rotation);
            Camera.Size size=camera.getParameters().getPreviewSize();
            float aspect=rotation%180==0?(float)size.width/size.height:(float)size.height/size.width;
            float screen=preview.getWidth()/(float)Math.max(1,preview.getHeight());
            preview.setScaleX(Math.max(1,aspect/screen));
            preview.setScaleY(Math.max(1,screen/aspect));
            camera.setPreviewDisplay(preview.getHolder());camera.startPreview();scan();
        }catch(Exception e){stop();status.setText("相机暂不可用，可返回后粘贴配对链接");}
    }
    private void stop(){if(camera!=null){camera.setOneShotPreviewCallback(null);camera.release();camera=null;}}
    static String decode(byte[] data,int w,int h)throws ReaderException{
        LuminanceSource luminance=new PlanarYUVLuminanceSource(data,w,h,0,0,w,h,false);
        return new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(luminance))).getText();
    }
    private void scan(){
        if(camera==null||!active||isFinishing())return;
        camera.setOneShotPreviewCallback((data,source)->{
            if(camera!=source||data==null)return;
            Camera.Size size=source.getParameters().getPreviewSize();
            decoding.execute(()->{
                String scanned=null;
                try{scanned=decode(data,size.width,size.height);}catch(ReaderException ignored){}
                final String result=scanned;
                runOnUiThread(()->{
                    if(camera!=source||!active||isFinishing())return;
                    if(result!=null&&(getIntent().getBooleanExtra("relay",false)?result.startsWith("sharkode-relay:"):result.startsWith("sharkode://")||result.startsWith("pulselink://"))){
                        setResult(RESULT_OK,new Intent().putExtra("pair",result));finish();
                    }else{
                        if(result!=null)status.setText("请扫描对应的 Sharkode 绑定二维码");
                        preview.postDelayed(this::scan,120);
                    }
                });
            });
        });
    }
}
