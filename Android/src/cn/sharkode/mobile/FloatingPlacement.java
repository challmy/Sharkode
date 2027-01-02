package cn.sharkode.mobile;

/** Coordinates within the display's safe area. Independent of density and orientation. */
final class FloatingPlacement {
    enum Edge { LEFT, RIGHT, TOP, BOTTOM }
    Edge edge(float dx,float dy,int w,int h,int dw,int dh,int side,int threshold,int reach){
        Edge horizontal=dx<=-threshold && x<=side+reach ? Edge.LEFT :
            dx>=threshold && w-x-dw<=side+reach ? Edge.RIGHT:null;
        Edge vertical=dy<=-threshold && y<=reach ? Edge.TOP :
            dy>=threshold && h-y-dh<=reach ? Edge.BOTTOM:null;
        if(horizontal==null || vertical==null)return horizontal==null?vertical:horizontal;
        return Math.abs(dx)>=Math.abs(dy)?horizontal:vertical;
    }
    final float x,y,scale;
    private FloatingPlacement(float x,float y,float scale){this.x=x;this.y=y;this.scale=scale;}
    private static float limit(float n,float max){return Math.max(0,Math.min(n,max));}
    static float fraction(float position,int length,int item,int margin){
        return limit((position-margin)/Math.max(1,length-item-2*margin),1);
    }
    static FloatingPlacement dock(float x,float y,int w,int h,int dw,int dh,int m){
        return dock(x,y,w,h,dw,dh,m,0);
    }
    static FloatingPlacement dock(float x,float y,int w,int h,int dw,int dh,int m,int side){
        return new FloatingPlacement(m+side+limit(x,1)*Math.max(0,w-dw-2*(m+side)),m+limit(y,1)*Math.max(0,h-dh-2*m),1);
    }
    static FloatingPlacement full(float x,float y,int w,int h,int dw,int dh,int m){
        return new FloatingPlacement(limit(x,1)*Math.max(0,w-dw),m+limit(y,1)*Math.max(0,h-dh-2*m),1);
    }
    FloatingPlacement at(float x,float y){return new FloatingPlacement(x,y,scale);}
    FloatingPlacement panel(int w,int h,int dw,int dh,int pw,int ph,int m){
        float above=y-2*m,below=h-y-dh-2*m,left=x-2*m,right=w-x-dw-2*m;
        float vertical=Math.min(1,Math.min((w-2f*m)/pw,Math.max(above,below)/ph));
        float horizontal=Math.min(1,Math.min((h-2f*m)/ph,Math.max(left,right)/pw));
        float fit=Math.max(0,Math.max(vertical,horizontal));
        float width=pw*fit,height=ph*fit;
        // Prefer above or below when equally usable. Align the panel with the handle group.
        if(vertical>=horizontal){
            return new FloatingPlacement(m+limit(x+(dw-width)/2-m,w-width-2*m),
                above>=below?y-m-height:y+dh+m,fit);
        }
        return new FloatingPlacement(left>=right?x-m-width:x+dw+m,
            m+limit(y+(dh-height)/2-m,h-height-2*m),fit);
    }
}
