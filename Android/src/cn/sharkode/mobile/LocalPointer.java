package cn.sharkode.mobile;

/** All positions are normalized to the captured target. Owned by the UI thread. */
final class LocalPointer {
    double x,y;
    String shape="arrow";
    boolean visible;
    private long moved=-1000;
    private String awaiting;
    void clear(){visible=false;moved=-1000;awaiting=null;}
    void receive(double px,double py,String icon,String applied,long now){
        if(awaiting!=null&&!awaiting.equalsIgnoreCase(applied)&&now-moved<1500)return;
        awaiting=null;
        if(!(px>=0&&px<=1&&py>=0&&py<=1)){
            if(now-moved>=350)clear();
            return;
        }
        if(now-moved<350 && (Math.abs(x-px)>.001||Math.abs(y-py)>.001))return;
        shape=icon;
        if(now-moved>=350){visible=true;x=px;y=py;}
    }
    void pointAt(double u,double v,long now){
        visible=true;x=u;y=v;moved=now;awaiting=null;
    }
    PointerQueue.Entry project(Object[] args,long now){
        if("dragDownTo".equals(args[0])||"dragMoveTo".equals(args[0])){
            pointAt(((Number)args[1]).doubleValue(),((Number)args[2]).doubleValue(),now);
            PointerQueue.Entry e=new PointerQueue.Entry("padRelative",args);awaiting=e.id;return e;
        }
        if(visible){
            String phase=(String)args[0];
            double dx=((Number)args[1]).doubleValue(),dy=((Number)args[2]).doubleValue();
            switch(phase){
                case "move":case "dragMove":
                    if(phase.equals("dragMove")&&dx==0&&dy==0)break;
                    x=Math.max(0,Math.min(1,x+dx));y=Math.max(0,Math.min(1,y+dy));moved=now;
                    PointerQueue.Entry motion=phase.equals("move")?new PointerQueue.Entry("pointerMove",new Object[]{x,y}):
                        new PointerQueue.Entry("padRelative",new Object[]{"dragMoveTo",x,y});
                    awaiting=motion.id;return motion;
                case "rightDown":return new PointerQueue.Entry("padRelative",new Object[]{"rightDownTo",x,y});
                case "dragDown":return new PointerQueue.Entry("padRelative",new Object[]{"dragDownTo",x,y});
                case "click":
                    PointerQueue.Entry click=new PointerQueue.Entry("click",new Object[]{x,y});
                    if(awaiting!=null)awaiting=click.id;
                    return click;
                case "secondary":return new PointerQueue.Entry("secondaryClick",new Object[]{x,y});
                case "double":return new PointerQueue.Entry("padDouble",new Object[]{x,y});
                case "wheel":return new PointerQueue.Entry("padWheel",new Object[]{x,y,(int)Math.round(dx),(int)Math.round(dy)});
            }
        }
        return new PointerQueue.Entry("padRelative",args);
    }
}
