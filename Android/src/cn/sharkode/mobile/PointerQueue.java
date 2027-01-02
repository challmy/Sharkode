package cn.sharkode.mobile;

import java.util.ArrayDeque;

/** UI producer and serial input worker. Never hold the monitor during I/O. */
final class PointerQueue {
    static final class Entry {
        final String kind;
        final Object[] args;
        final String id=java.util.UUID.randomUUID().toString();
        Entry(String kind,Object[] args){this.kind=kind;this.args=args;}
    }
    // Clearing a queue invalidates receipts too, even if a retry keeps the same host and instance.
    private volatile long revision;
    long revision(){return revision;}
    private final ArrayDeque<Entry> pending=new ArrayDeque<>();
    synchronized void add(String kind,Object[] args){add(new Entry(kind,args));}
    synchronized void add(Entry e){
        String kind=e.kind;
        Object[] args=e.args;
        Entry last=pending.peekLast();
        // A click already positions the cursor. Skip only an unsent move to that exact point.
        if(last!=null && "pointerMove".equals(last.kind) && "click".equals(kind)
                && java.util.Arrays.equals(last.args,args))pending.removeLast();
        // Absolute samples replace, rather than accumulate, pending movement.
        if(last!=null && kind.equals(last.kind) && ("pointerMove".equals(kind) ||
            "padRelative".equals(kind) && "dragMoveTo".equals(args[0]) && args[0].equals(last.args[0]))) {
            pending.removeLast();
            pending.addLast(e);
            return;
        }
        if("padWheel".equals(kind) && last!=null && kind.equals(last.kind)
                && args[0].equals(last.args[0]) && args[1].equals(last.args[1])){
            for(int i=2;i<4;i++){
                int sum=(Integer)last.args[i]+(Integer)args[i];
                last.args[i]=Math.max(-2048,Math.min(2048,sum));
            }
            return;
        }
        if(("scrollPixels".equals(kind)||"scroll".equals(kind)) && last!=null && kind.equals(last.kind)
            && args[0].equals(last.args[0]) && args[1].equals(last.args[1])){
            int delta=(Integer)args[2],previous=(Integer)last.args[2];
            int cap=kind.equals("scrollPixels")?12000:10;
            if(Integer.signum(previous)==Integer.signum(delta))delta+=previous;
            last.args[2]=Math.max(-cap,Math.min(cap,delta));
            return;
        }
        if("padRelative".equals(kind) && args.length==3 && last!=null && kind.equals(last.kind)
            && args[0].equals(last.args[0]) && ("move".equals(args[0]) || "dragMove".equals(args[0]) || "wheel".equals(args[0]))) {
            for(int i=1;i<3;i++) last.args[i]=Math.max(-2048,Math.min(2048,((Number)args[i]).doubleValue()+((Number)last.args[i]).doubleValue()));
        }else pending.addLast(e);
    }
    synchronized Entry take(){return pending.pollFirst();}
    synchronized void removeLease(String id){
        pending.removeIf(e->"manualKey".equals(e.kind)&&("command.down."+id).equals(e.args[0]) ||
            "manualKey".equals(e.kind)&&("command.keep."+id).equals(e.args[0]));
    }
    synchronized void clear(){revision++;pending.clear();}
}
