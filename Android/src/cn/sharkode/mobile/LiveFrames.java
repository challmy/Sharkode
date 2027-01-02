package cn.sharkode.mobile;

import android.os.SystemClock;
import org.json.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.io.IOException;
import java.util.concurrent.CompletableFuture;

/** Mirrors Shared/PeerPreview.consumePush. Only the newest snapshot is published.
 * Retain its not-yet-consumed decode prefix, not a queue of display requests. */
final class LiveFrames {
    private final StreamMeter meter;
    private final peer.Link link;
    private final VideoDeliveryClock delivery=new VideoDeliveryClock();
    private long batchStartUs,latestUs;
    private boolean behind;
    private volatile boolean stopped;
    private boolean paused;
    private String selection;
    private JSONObject latest;
    private JSONArray prefix=new JSONArray();
    private int count,bytes;
    private Exception failure;
    private CompletableFuture<Void> waitingRelay;
    // Wake the serial worker only after a usable prefix for this selection.
    synchronized void wakeOnPicture(CompletableFuture<Void> wake){
        if(latest!=null||failure!=null||stopped)wake.complete(null);
        else waitingRelay=wake;
    }
    private void wakeRelay(){
        if(waitingRelay!=null){waitingRelay.complete(null);waitingRelay=null;}
    }

    LiveFrames(peer.Link link,String selection,StreamMeter meter){
        this.link=link;this.meter=meter;this.selection=selection;
        new Thread(this::read,"Sharkode-video-receive").start();
    }
    private void reset(){
        prefix=new JSONArray();latest=null;bytes=count=0;
    }
    synchronized void pause(String ticket){paused=true;selection=ticket;reset();notifyAll();}
    synchronized void select(String id){paused=false;selection=id;reset();delivery.reset();notifyAll();}
    synchronized void close(){stopped=true;reset();wakeRelay();notifyAll();}
    private void read(){
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_DISPLAY);
        try{
            int counter=0;
            while(!stopped){
                // Sample the shared Peer receive path without copying every packet twice.
                boolean timed=(counter++&7)==0;
                byte[] packet=timed?link.readVideoTimed(600):link.readVideo(600);
                if(packet==null||packet.length<=4){
                    boolean waiting;
                    synchronized(this){waiting=count==0&&!stopped&&!paused;}
                    if(waiting&&link.firstPacketAge()>=400)link.requestRefresh();
                    continue;
                }
                long arrival=System.nanoTime()/1000;
                ByteBuffer header=ByteBuffer.wrap(packet);
                if(timed){
                    if(packet.length<=20)continue;
                    meter.network(header.getLong(),header.getLong());
                }
                int n=header.getInt(),offset=header.position();
                if(n==0x00535031 && header.remaining()<=49148){
                    JSONObject still=new JSONObject(new String(packet,offset,header.remaining(),StandardCharsets.UTF_8));
                    synchronized(this){
                        if(!paused&&!stopped&&count==0&&latest==null&&selection!=null&&selection.equalsIgnoreCase(still.optString("videoSelection"))
                                &&!still.getJSONObject("frame").optString("jpeg").isEmpty()){
                            latest=still.put("_openingStill",true);notifyAll();
                        }
                    }
                    continue;
                }
                if(n<=0||n>=packet.length-offset)continue;
                JSONObject state=new JSONObject(new String(packet,offset,n,StandardCharsets.UTF_8));
                JSONObject frame=state.getJSONObject("frame");
                frame.put("_arrivalUs",arrival);
                // Keep the JNI byte array until the decoder copies its AVCC NALs.
                frame.put("avcPayload",ByteBuffer.wrap(packet,offset+n,packet.length-offset-n));
                accept(state,frame,packet.length,arrival);
            }
        }catch(Exception e){
            synchronized(this){if(!stopped)failure=e;wakeRelay();notifyAll();}
        }
    }
    private synchronized void accept(JSONObject state,JSONObject frame,int length,long arrival)throws JSONException{
        if(stopped||selection!=null&&!selection.equalsIgnoreCase(state.optString("videoSelection")))return;
        JSONArray sets=frame.optJSONArray("avcParameterSets");
        if(sets!=null&&sets.length()==2)reset();
        else if(count==0||count>=128||bytes+length>16*1024*1024){reset();return;}
        if(latest!=null)prefix.put(latest.getJSONObject("frame"));
        if(latest==null)batchStartUs=arrival;
        latestUs=arrival;
        behind=delivery.behind(frame.optDouble("sampledAt",Double.NaN),arrival);
        if(behind)frame.put("_late",true);
        count++;bytes+=length;latest=state;wakeRelay();meter.received(arrival,sets!=null&&sets.length()==2);notifyAll();
    }
    JSONObject next()throws Exception{
        JSONObject snapshot=take();
        if(snapshot==null)return null;
        JSONArray pending=snapshot.optJSONArray("motionFrames");
        // Ask once when the consumer gets back to a deep inbox. Continue
        // decoding the intact chain until a replacement IDR actually arrives.
        // This call must not hold the receiver lock.
        if(pending!=null&&pending.length()>0&&!stopped&&
                delivery.refreshBacklog(pending.length()+1,pending.getJSONObject(0).getLong("_arrivalUs"),
                    snapshot.getJSONObject("frame").getLong("_arrivalUs"),System.nanoTime()/1000)){
            link.requestRefresh();
        }
        return snapshot;
    }
    private synchronized JSONObject take()throws Exception{
        long deadline=SystemClock.elapsedRealtime()+120;
        while(!stopped&&failure==null&&latest==null){
            long left=deadline-SystemClock.elapsedRealtime();
            if(left<=0)return null;
            wait(left);
        }
        // Leave the monitor free for receive, close and selection changes.
        // Never wait for another frame on the normal path. An idle tail
        // flushes after 1 ms even if the host never sends another picture.
        long limit=batchStartUs+3000;
        while(latest!=null && behind && !stopped && failure==null){
            long left=Math.min(limit,latestUs+1000)-System.nanoTime()/1000;
            if(left<=0)break;
            wait(left/1000,(int)(left%1000)*1000);
        }
        if(stopped)throw new IOException("视频通道已关闭");
        if(failure!=null)throw failure;
        if(latest==null)return null;
        JSONObject snapshot=latest;
        if(prefix.length()>0)snapshot.put("motionFrames",prefix);
        latest=null;prefix=new JSONArray();bytes=0;
        return snapshot;
    }
}
