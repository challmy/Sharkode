package cn.sharkode.mobile;

/** Relative movement in the left gutter. A finger at rest generates no further travel. */
final class LandscapePointer {
    interface Output { void send(String phase,double x,double y); }
    private final Output output;
    static final int HOLD=400,KEEP=500;
    private long pressedAt,lastPacket;
    private int referenceWidth,referenceHeight,slop;
    private float gain,lastX,lastY;
    private boolean moved,pressed,drag;
    float x,y;

    LandscapePointer(Output output){this.output=output;}
    boolean active(){return pressed;}
    boolean dragging(){return drag;}
    void down(float px,float py,int width,int height,int slop,float gain,long now){
        cancel();
        pressed=true;
        x=lastX=px;y=lastY=py;
        referenceWidth=Math.max(1,width);referenceHeight=Math.max(1,height);
        this.slop=slop;this.gain=gain;
        pressedAt=lastPacket=now;
    }
    void move(float px,float py,long now){
        if(!pressed)return;
        x=px;y=py;
        float dx=x-lastX,dy=y-lastY;
        if(dx==0&&dy==0)return;
        if(!moved&&!drag&&Math.hypot(dx,dy)<=slop)return;
        moved=true;
        lastX=x;lastY=y;lastPacket=now;
        // Same calculation as InputDeck.Pad. Never normalize by the narrow gutter.
        output.send(drag?"dragMove":"move",(double)(dx/referenceWidth)*gain,(double)(dy/referenceHeight)*gain);
    }
    // Only the initial hold and an idle drag need a timer. No velocity or inertia.
    int tick(long now){
        if(!pressed||(!drag&&moved))return -1;
        if(!drag){
            if(now-pressedAt<HOLD)return (int)(HOLD-(now-pressedAt));
            drag=true;lastPacket=now;
            output.send("dragDown",0,0);
        }else if(now-lastPacket>=KEEP){
            output.send("dragMove",0,0);
            lastPacket=now;
        }
        return (int)Math.max(1,KEEP-(now-lastPacket));
    }
    void up(float px,float py,boolean allowTap){
        boolean tap=allowTap&&pressed&&!moved&&!drag&&Math.hypot(px-lastX,py-lastY)<=slop;
        cancel();
        if(tap)output.send("click",0,0);
    }
    void cancel(){
        boolean release=drag;
        x=y=0;drag=pressed=moved=false;
        if(release)output.send("dragUp",0,0);
    }

    /** Fit a control entirely inside its gutter, clear of the movable toolbar. */
    static int top(int x,int width,int height,int viewportHeight,int inset,
                   int dockLeft,int dockTop,int dockRight,int dockBottom){
        int bottom=viewportHeight-inset-height;
        if(bottom<inset)return -1;
        int goal=Math.max(inset,Math.min(bottom,Math.round(.68f*viewportHeight-height*.5f)));
        if(x+width+inset<=dockLeft||x>=dockRight+inset)return goal;
        int above=dockTop-inset-height,below=dockBottom+inset;
        if(goal<=above||goal>=below)return goal;
        if(above>=inset&&(below>bottom||goal-above<=below-goal))return above;
        return below<=bottom?below:-1;
    }
    static int wheelStep(float distance){
        float travel=Math.min(1f,Math.max(0f,(Math.abs(distance)-5f)/40f));
        return travel==0?0:(distance<0?1:-1)*Math.round(2+38*travel*travel);
    }
    static int width(float gutter,int limit,float density){
        int size=Math.min(Math.round(limit*density),(int)gutter-2*Math.round(5*density));
        return size>=Math.round(48*density)?size:0;
    }
}
