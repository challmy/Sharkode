package cn.sharkode.mobile;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** Offline tests of the fullscreen relative pad. No network or device input. */
public final class LandscapePointerTest {
    private static final List<String> phases=new ArrayList<>();
    private static final List<double[]> deltas=new ArrayList<>();
    private static final LandscapePointer pad=new LandscapePointer((kind,x,y)->{
        phases.add(kind);deltas.add(new double[]{x,y});
    });
    private static void check(boolean value,String message){
        if(!value)throw new AssertionError(message);
    }
    private static void expect(String... events){
        check(phases.equals(Arrays.asList(events)),"events "+phases);
        phases.clear();deltas.clear();
    }
    private static void gestures(){
        pad.down(50,55,960,450,12,.55f,0);
        pad.move(55,55,12);
        check(pad.tick(399)==1&&!pad.dragging(),"premature hold");
        pad.cancel();
        pad.move(130,140,410);
        check(!pad.active()&&pad.tick(500)<0,"idle");
        expect();

        for(float gain:new float[]{.25f,.55f,1f,1.5f}){
            for(int width:new int[]{660,959,1280}){
                for(int height:new int[]{430,512,741}){
                    for(int time:new int[]{16,60,310}){
                        pad.down(42,60,width,height,12,gain,0);
                        pad.move(43,61,5);
                        pad.move(102,30,time);
                        pad.move(102,30,time+50);
                        check(pad.tick(420)==-1&&pad.tick(2400)==-1,"runaway motion");
                        // InputDeck.Pad uses a float ratio and multiplies it by the chosen gain.
                        check(deltas.get(0)[0]==(double)(60f/width)*gain&&
                            deltas.get(0)[1]==(double)(-30f/height)*gain,"regular pad mismatch");
                        pad.move(42,60,2410);
                        check(deltas.get(0)[0]+deltas.get(1)[0]==0&&
                            deltas.get(0)[1]+deltas.get(1)[1]==0,"reverse drift");
                        pad.cancel();pad.cancel();
                        expect("move","move");
                    }
                }
            }
        }

        pad.down(50,55,960,450,12,.55f,0);
        pad.move(55,55,11);
        check(pad.tick(399)==1&&!pad.dragging(),"early drag");
        check(pad.tick(400)==500&&pad.dragging(),"hold");
        check(pad.tick(899)==1,"early keepalive");
        pad.tick(900);
        check(deltas.size()==2&&deltas.get(1)[0]==0&&deltas.get(1)[1]==0,"drag keepalive");
        pad.move(20,55,924);
        check(deltas.get(2)[0]==(double)(-30f/960)*.55f,"drag left");
        check(pad.tick(1400)==24,"keepalive did not restart on move");
        pad.cancel();pad.cancel();
        check(!pad.dragging()&&!pad.active()&&pad.x==0&&pad.y==0,"reset");
        expect("dragDown","dragMove","dragMove","dragUp");

        pad.down(40,40,960,450,12,.55f,0);
        pad.tick(424);
        pad.down(30,25,960,450,12,.55f,430);
        pad.cancel();
        expect("dragDown","dragUp");
    }
    private static void geometry(){
        check(LandscapePointer.width(339,120,2.75f)==311,"sample pad width");
        check(LandscapePointer.width(225,96,2.75f)==197,"sample key width");
        check(LandscapePointer.width(-50,120,2.75f)==0,"zoom");
        check(LandscapePointer.width(110,96,2.75f)==0,"narrow");
        check(LandscapePointer.width(500,120,2.75f)==330,"pad cap");
        check(LandscapePointer.width(500,96,2.75f)==264,"key cap");
        // Full-height rails and equal keys must fit at both extremes of toolbar travel.
        for (int h:new int[]{240,320,393,520,834}) {
            for (float x:new float[]{0,.5f,1}) {
                int w=2*h,side=Math.min(118,Math.max(76,Math.round(w*.115f)));
                FloatingPlacement dock=FloatingPlacement.dock(x,.5f,w,h,196,58,10,side);
                int l=Math.round(dock.x),t=Math.round(dock.y);
                check(LandscapePointer.top(5,side-10,h-8,h,4,l,t,l+196,t+58)==4,"pad did not fill height");
                int keys=2*((h-16)/2)+8;
                int y=LandscapePointer.top(w-side+5,side-10,keys,h,4,l,t,l+196,t+58);
                check(y>=4 && y<=5 && y+keys<=h-4,"mouse keys overlap");
            }
        }
        int cases=0;
        for(int height=160;height<=520;height+=8){
            for(int dockY=0;dockY<=height-50;dockY+=5){
                for(int viewHeight:new int[]{106,108,138,176}){
                    int y=LandscapePointer.top(14,64,viewHeight,height,8,0,dockY,134,dockY+50);
                    if(y<0){
                        check(dockY-16<viewHeight&&height-dockY-50-16<viewHeight,"unnecessary hiding");
                    }else{
                        check(y>=8&&y+viewHeight<=height-8,"vertical clipping");
                        check(y+viewHeight+8<=dockY||y>=dockY+58,"dock collision");
                    }
                    cases++;
                }
            }
        }
        System.out.println("LandscapePointerTest passed ("+cases+" toolbar placements, 108 movement cases, rest, reversal, cancellation and drag)");
    }
    public static void main(String[] args){gestures();geometry();}
}
