package cn.sharkode.mobile;

/** No Android or network dependency. Exercise actual coordinates and queue boundaries. */
public final class DirectSurfacePointerTest {
    private static void expect(PointerQueue q,String phase,double x,double y){
        PointerQueue.Entry e=q.take();
        if(e==null||!e.kind.equals("padRelative")||!e.args[0].equals(phase)
                ||Math.abs((Double)e.args[1]-x)>1e-6||Math.abs((Double)e.args[2]-y)>1e-6)
            throw new AssertionError(phase);
    }
    public static void main(String[] args){
        LocalPointer pointer=new LocalPointer();
        PointerQueue q=new PointerQueue();
        pointer.pointAt(.2,.7,100);
        q.add(pointer.project(new Object[]{"rightDown",0d,0d},101));
        q.add(pointer.project(new Object[]{"dragMove",.1d,0d},102));
        q.add(pointer.project(new Object[]{"dragMove",.1d,.1d},103));
        q.add(pointer.project(new Object[]{"dragMove",0d,0d},603));
        q.add(pointer.project(new Object[]{"dragUp",0d,0d},605));
        expect(q,"rightDownTo",.2,.7);
        expect(q,"dragMoveTo",.4,.8);
        expect(q,"dragMove",0,0);
        expect(q,"dragUp",0,0);
        q.add(pointer.project(new Object[]{"dragDownTo",.7,.3},700));
        q.add(pointer.project(new Object[]{"dragMoveTo",1d,0d},710));
        q.add(pointer.project(new Object[]{"dragUp",0d,0d},711));
        expect(q,"dragDownTo",.7,.3);
        expect(q,"dragMoveTo",1,0);
        expect(q,"dragUp",0,0);
        if(q.take()!=null||pointer.x!=1||pointer.y!=0)throw new AssertionError();
        System.out.println("DirectSurfacePointerTest passed");
    }
}
