package cn.sharkode.mobile;

import android.content.Context;
import android.graphics.*;
import android.graphics.drawable.GradientDrawable;
import android.os.SystemClock;
import android.view.*;
import android.widget.*;
import java.util.*;

final class InputDeck extends LinearLayout {
    interface Output {void send(String kind,Object... parameters);}
    private final Output out;
    private final boolean windows,windowsKeys,includePad;
    private final LinearLayout keys;
    private boolean shift,caps,extended;
    private final LinkedHashSet<String> mods=new LinkedHashSet<>();
    InputDeck(Context c,boolean windows,Output out){this(c,windows,out,true);}
    InputDeck(Context c,boolean windows,Output out,boolean includePad){
        super(c);this.includePad=includePad;this.windows=windows;this.windowsKeys=windows && ((Main)c).windowsKeys;this.out=out;setOrientation(VERTICAL);
        setPadding(dp(10),dp(10),dp(10),dp(10));GradientDrawable panel=new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,new int[]{0x8affffff,0x55ffffff,0x80ffffff});panel.setCornerRadius(dp(24));panel.setStroke(1,0xb0ffffff);setBackground(panel);
        keys=new LinearLayout(c);keys.setOrientation(VERTICAL);addView(keys);renderKeys();
        if(includePad)addView(new Pad(c,windows,out,false),new LayoutParams(-1,0,1));
    }
    int dp(float n){return Math.round(getResources().getDisplayMetrics().density*n);}
    GradientDrawable keyShape(boolean selected){GradientDrawable g=new GradientDrawable();g.setColor(selected?0x47343432:0x1720201e);g.setCornerRadius(dp(4));return g;}
    String label(String k){switch(k){case "⌃":return windows?"Ctrl":k;case "⌥":return windows?"Alt":k;case "↩":return "Enter";case "⇪":return windows?"Caps":k;case "⇧":return windows?"Shift":k;case "⌫":return windows?"Bksp":k;case "space":return windows?"Space":k;default:return caps!=shift?k.toUpperCase(Locale.ROOT):k;}}
    float weight(String key){switch(key){case "space":return 6;case "⇧":return 2.25f;case "↩":case "⇪":case "中/英":return 1.85f;case "Win":case "⌃":case "⌥":case "Tab":case "⌫":case "⌘":return 1.5f;default:return 1;}}
    void row(String... values){
        LinearLayout line=new LinearLayout(getContext());keys.addView(line);
        for(String key:values){
            TextView b=new TextView(getContext());b.setGravity(17);b.setIncludeFontPadding(false);b.setTypeface(Typeface.create("sans-serif-medium",0));b.setTextSize(label(key).length()>1?11:16);b.setTextColor(0xff151515);
            android.graphics.drawable.StateListDrawable surface=new android.graphics.drawable.StateListDrawable();surface.addState(new int[]{android.R.attr.state_pressed},keyShape(true));surface.addState(new int[]{},keyShape((key.equals("⌘")&&((Main)getContext()).commandLocked())||mods.contains(key)||(shift&&key.equals("⇧"))||(caps&&key.equals("⇪"))));b.setBackground(surface);b.setText(label(key));b.setContentDescription(label(key));
            LayoutParams p=new LayoutParams(0,dp((getResources().getConfiguration().orientation==2?(includePad?20:31):36)*(keys.getChildCount()==1?.8f:1)),weight(key));p.setMargins(0,0,line.getChildCount()==values.length-1?0:dp(2),dp(3));line.addView(b,p);
            b.setOnClickListener(v->press(key));if(!shift && !((Main)getContext()).commandLocked() && mods.isEmpty() && (key.length()==1 && Character.isLetterOrDigit(key.charAt(0)) || Arrays.asList("space","⌫","←","→","↑","↓").contains(key)))b.setOnTouchListener(new OnTouchListener(){
                boolean repeating;final Runnable repeat=new Runnable(){public void run(){if(!b.isPressed()||!b.isAttachedToWindow())return;repeating=true;press(key);b.postDelayed(this,95);}};
                public boolean onTouch(View v,MotionEvent e){switch(e.getActionMasked()){
                    case MotionEvent.ACTION_DOWN:b.setPressed(true);repeating=false;b.postDelayed(repeat,400);return true;
                    case MotionEvent.ACTION_UP:b.removeCallbacks(repeat);b.setPressed(false);if(!repeating)b.performClick();return true;
                    case MotionEvent.ACTION_CANCEL:b.removeCallbacks(repeat);b.setPressed(false);return true;
                }return true;}
            });
        }
    }
    void renderKeys(){keys.removeAllViews();if(extended){row("Esc","F1","F2","F3","F4","F5","F6","F7","F8","F9","F10","F11","F12");
        row("`","1","2","3","4","5","6","7","8","9","0","-","=","⌫");if(windowsKeys)row("[","]","\\",";","'",",",".","/","Home","End","Del");else row("[","]","\\",";","'",",",".","/","Tab");
        if(windowsKeys)row("ABC","⇪","⇧","⌃","Win","⌥","←","↑","↓","→","↩");else if(windows)row("ABC","⇪","⇧","⌃","⌥","←","↑","↓","→","↩");else row("ABC","⇪","⇧","⌃","⌥","⌘","←","↑","↓","→","↩");
    }else{
        row("1","2","3","4","5","6","7","8","9","0");row("Tab","q","w","e","r","t","y","u","i","o","p");
        row("中/英","a","s","d","f","g","h","j","k","l",";");row("⇧","z","x","c","v","b","n","m",",",".","⌫");
        if(windowsKeys)row("Fn","⌃","Win","⌥","space","←","→","↩");else if(windows)row("Fn","⌃","⌥","space","←","→","↩");else row("Fn","⌘","space","←","→","↩");
    }}
    void press(String k){switch(k){case "Fn":case "ABC":extended=!extended;renderKeys();return;
        case "⇪":caps=!caps;renderKeys();return;
        case "⇧":shift=!shift;renderKeys();return;
        case "⌘":
            Main app=(Main)getContext();
            if(app.commandCapable){mods.remove(k);app.toggleCommand();renderKeys();return;}
            // Older Macs support only an individual shortcut.
        case "Win":case "⌥":case "⌃":if(!mods.remove(k))mods.add(k);renderKeys();return;
        default:List<String> parts=new ArrayList<>(mods);if(((Main)getContext()).commandLocked())parts.add("⌘");if(k.length()==1 && Character.isLetter(k.charAt(0))?caps!=shift:shift)parts.add("⇧");parts.add(k.equals("中/英")?"inputSource":k);
        out.send("manualKey",String.join("|",parts));if(shift||!mods.isEmpty()){shift=false;mods.clear();renderKeys();}
    }}
    static final class Pad extends View {
        final Output out;
        final boolean windows,overlay;
        int dp(float value){return Math.round(value*getResources().getDisplayMetrics().density);}
        final Paint paint=new Paint(Paint.ANTI_ALIAS_FLAG);
        final int slop=ViewConfiguration.get(getContext()).getScaledTouchSlop();
        boolean three;
        final FullscreenGesture pair=new FullscreenGesture();
        float startY,startX;
        static float center(MotionEvent e,boolean vertical){
            float sum=0;
            for(int i=0;i<3;i++)sum+=vertical?e.getY(i):e.getX(i);
            return sum/3;
        }
        boolean down,moved,held,multi,scroll;float x,y,lastX,lastY,originX,originY;
        long since;final Runnable arm=()->{if(down&&!multi&&!moved){held=true;((Main)getContext()).haptic(this,HapticFeedbackConstants.LONG_PRESS);emit("dragDown",0,0);invalidate();postDelayed(this.keepAlive,500);}};
        final Runnable keepAlive=this::keep;
        void keep(){if(held){emit("dragMove",0,0);postDelayed(keepAlive,500);}}
        final android.graphics.drawable.Drawable hand;
        private final Paint hintGlow = new Paint(Paint.ANTI_ALIAS_FLAG);
        Pad(Context c,boolean windows,Output out,boolean overlay){
            super(c);this.windows=windows;this.out=out;this.overlay=overlay;
            setContentDescription(overlay?"全屏触摸板":"虚拟触摸板");
            GradientDrawable g=new GradientDrawable();g.setColor(0x0b000000);g.setCornerRadius(dp(16));if(!overlay)setBackground(g);
            hand=c.getDrawable(((Main)c).drawableId("hand_draw")).mutate();
            hand.setAlpha(110);
            hintGlow.setShader(new RadialGradient(0, 0, dp(23), 0xe6ffffff, 0x00ffffff, Shader.TileMode.CLAMP));
        }
        @Override protected void onSizeChanged(int w,int h,int oldW,int oldH){
            super.onSizeChanged(w,h,oldW,oldH);
            if(!overlay&&w>0&&h>0)((Main)getContext()).fullscreen.rememberPad(w,h);
        }
        void emit(String phase,double dx,double dy){if(phase.equals("move")||phase.equals("dragMove")){float gain=((Main)getContext()).getPreferences(0).getInt("pointerGain",55)/100f;dx*=gain;dy*=gain;}out.send("padRelative",phase,dx,dy);}
        void end(){three=false;removeCallbacks(arm);removeCallbacks(keepAlive);if(held)emit("dragUp",0,0);held=false;down=false;invalidate();}
        protected void onDetachedFromWindow(){end();super.onDetachedFromWindow();}
        protected void onDraw(Canvas c){
            super.onDraw(c);
            if (!down&&!overlay) {
                int radius = dp(11);
                c.save();
                c.translate(getWidth()/2f, getHeight()/2f);
                c.drawCircle(0, 0, dp(23), hintGlow);
                hand.setBounds(-radius, -radius, radius, radius);
                hand.draw(c);
                c.restore();
            }
            if(down&&!multi&&!moved&&!held&&SystemClock.uptimeMillis()-since>=120){
            paint.setStyle(Paint.Style.STROKE);paint.setStrokeWidth(dp(2));paint.setColor(0xaa303030);float r=dp(12);
            c.drawArc(x-r,y-r,x+r,y+r,-90,360*Math.min(1,(SystemClock.uptimeMillis()-since-120)/200f),false,paint);postInvalidateOnAnimation();
        }}
        public boolean onTouchEvent(MotionEvent e){
            int action=e.getActionMasked();
            if(action==MotionEvent.ACTION_DOWN){requestUnbufferedDispatch(e);down=true;moved=multi=held=scroll=false;x=lastX=originX=e.getX();y=lastY=originY=e.getY();since=e.getEventTime();postDelayed(arm,320);postInvalidateDelayed(120);invalidate();return true;}
            if(!down)return true;
            if(three){
                // A fast swipe may reach the threshold only on the first lift.
                boolean lifting = action == MotionEvent.ACTION_POINTER_UP;
                if (e.getPointerCount() != 3 || (action != MotionEvent.ACTION_MOVE && !lifting)) {
                    end();
                    return true;
                }
                float dy = center(e, true) - startY;
                float dx = center(e, false) - startX;
                String direction=DesktopSwipe.direction(dx,dy,dp(24));
                if(!direction.isEmpty()){
                    if(windows)out.send("manualKey",DesktopSwipe.windowsKey(direction));
                    else out.send("spaceSwipe",direction);
                    end();
                }else if(lifting)end();
                return true;
            }
            if(action==MotionEvent.ACTION_POINTER_DOWN&&!held&&e.getPointerCount()==3){
                if(overlay&&pair.zooming()){end();return true;}
                removeCallbacks(arm);three=true;startY=center(e,true);startX=center(e,false);return true;
            }
            if(action==MotionEvent.ACTION_POINTER_DOWN){if(e.getPointerCount()>2){end();return true;}multi=true;removeCallbacks(arm);
                if(overlay)pair.begin(e.getX(0),e.getY(0),e.getX(1),e.getY(1));
                lastX=e.getX(1);lastY=e.getY(1);invalidate();return true;}
            if(overlay&&multi&&!held&&e.getPointerCount()==2&&
                    (action==MotionEvent.ACTION_MOVE||action==MotionEvent.ACTION_POINTER_UP)){
                FullscreenGesture.Mode mode=pair.move(e.getX(0),e.getY(0),e.getX(1),e.getY(1),slop);
                if(mode!=FullscreenGesture.Mode.WAIT){
                    moved=true;
                    if(mode==FullscreenGesture.Mode.ZOOM){
                        ((Main)getContext()).display.panZoom(pair.fromX,pair.fromY,pair.toX,pair.toY,pair.ratio);
                    }else{
                        float density=getResources().getDisplayMetrics().density;
                        if(pair.toX!=pair.fromX||pair.toY!=pair.fromY)
                            emit("wheel",(pair.toX-pair.fromX)/density,(pair.toY-pair.fromY)/density);
                    }
                }
                return true;
            }
            if(action==MotionEvent.ACTION_POINTER_UP && held){end();return true;}
            if(action==MotionEvent.ACTION_MOVE){if(multi&&e.getPointerCount()<2)return true;
                int i=multi?1:0;x=e.getX(i);y=e.getY(i);float dx=x-lastX,dy=y-lastY;
                if(!moved&&!held&&(multi?Math.hypot(dx,dy):Math.hypot(x-originX,y-originY))<=slop)return true;
                if(!moved){moved=true;removeCallbacks(arm);invalidate();}
                if(multi&&!held&&!scroll){if(Math.hypot(e.getX(0)-originX,e.getY(0)-originY)<=slop){held=true;emit("dragDown",0,0);((Main)getContext()).haptic(this,HapticFeedbackConstants.LONG_PRESS);}else scroll=true;}
                if(scroll)emit("wheel",dx/getResources().getDisplayMetrics().density,dy/getResources().getDisplayMetrics().density);else emit(held?"dragMove":"move",dx/Math.max(1,getWidth()),dy/Math.max(dp(160),getHeight()));
                lastX=x;lastY=y;return true;
            }
            if(action==MotionEvent.ACTION_UP){if(!moved&&!held)emit(multi?"secondary":"click",0,0);end();return true;}
            if(action==MotionEvent.ACTION_CANCEL){end();return true;}return true;
        }
    }
}
