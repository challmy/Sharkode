package cn.sharkode.mobile;

import android.content.Context;
import android.media.*;
import android.os.SystemClock;
import android.util.Base64;
import java.io.IOException;
import java.security.*;
import java.util.*;
import org.json.JSONObject;

/** Shared with Mac SkyReceiver. Pilot forwards authorized speech to the Host transcription service. */
final class SkyWire {
    static final int BEGIN=1, GRANTED=2, STOP=3, AUDIO=8, HEARD=9, PREPARE=10, READY=11, EXIT=12, IDENTIFY=13;
    static final int ARM=20, ARMED=21, PRESS=22, SUBMIT=23, CLOSE=24, VOICE=28, LOST=29, ENDED=30, PING=31;
    static byte[] numbered(int kind,byte[] id,int n){
        byte[] data=Arrays.copyOf(packet(kind,id),21);
        java.nio.ByteBuffer.wrap(data).putInt(17,n);
        return data;
    }
    static byte[] random(int size){byte[] b=new byte[size];new SecureRandom().nextBytes(b);return b;}
    static synchronized byte[] identity(Context ctx,String device)throws Exception{
        String slot="sky.phone.v1."+UUID.fromString(device).toString();
        JSONObject item=Session.read(ctx,slot);
        if(item!=null){
            byte[] key=Base64.decode(item.getString("key"),Base64.NO_WRAP);
            if(key.length!=32)throw new IOException("识别码无效");
            return key;
        }
        byte[] key=random(32);
        Session.save(ctx,slot,new JSONObject().put("key",Base64.encodeToString(key,Base64.NO_WRAP)));
        return key;
    }
    static String label(byte[] key)throws Exception{
        byte[] hash=MessageDigest.getInstance("SHA-256").digest(key);
        return String.format(Locale.ROOT,"%02X%02X%02X%02X",hash[0],hash[1],hash[2],hash[3]);
    }
    static byte[] packet(int kind,byte[] id){
        byte[] data=new byte[1+id.length];data[0]=(byte)kind;
        System.arraycopy(id,0,data,1,id.length);return data;
    }
    static int reply(byte[] msg,byte[] id){
        if(msg==null||msg.length!=17)return 0;
        for(int i=0;i<16;i++)if(msg[i+1]!=id[i])return 0;
        return msg[0]&255;
    }
    interface Source extends AutoCloseable {
        int read(byte[] target,int offset,int length)throws Exception;
        void close();
    }
    static final class Microphone implements Source {
        private final AudioRecord audio;
        Microphone()throws IOException{
            int channel=AudioFormat.CHANNEL_IN_MONO,format=AudioFormat.ENCODING_PCM_16BIT;
            int size=AudioRecord.getMinBufferSize(16000,channel,format);
            if(size<=0)throw new IOException("麦克风不可用");
            audio=new AudioRecord(MediaRecorder.AudioSource.VOICE_RECOGNITION,16000,channel,format,Math.max(6400,size*2));
            try{
                audio.startRecording();
                if(audio.getRecordingState()!=AudioRecord.RECORDSTATE_RECORDING)throw new IOException("麦克风启动失败");
            }catch(IOException|RuntimeException e){audio.release();throw e;}
        }
        public int read(byte[] target,int offset,int length){return audio.read(target,offset,length,AudioRecord.READ_NON_BLOCKING);}
        public void close(){audio.release();}
    }
    static final int LIVE_READY=42,LIVE_START=43,LIVE_REPLY=44,LIVE_FAILURE=45,LIVE_STATUS=46;
    interface Listener {
        default boolean continuous(){return false;}
        default void message(int code,String text){}
        boolean current();
        default boolean commit(){return false;}
        void status(String text,boolean active,float level);
        void denied(int code);
    }
    static String guide(int code){
        switch(code){
            case 25:return "电脑尚未允许手机唤醒 Pilot。";
            case 26:return "请在电脑上保存模型配置。";
            case 27:return "Pilot 正在使用中，或停止快捷键被占用。";
            case 4:return "这台手机尚未获得传音授权。";
            case 5:return "请检查 电脑虚拟声卡。";
            case 6:return "请先在电脑的 ChatGPT 中启用 Skydive。";
            default:return "请检查实时音频组件、48 kHz 格式及扬声器。";
        }
    }
    // Mic reads are nonblocking so a lost receipt or release can cancel even on a silent device.
    static void stream(peer.Link link,byte[] id,Listener listener,Source mic)throws Exception{
        stream(link,id,listener,mic,null);
    }
    static void stream(peer.Link link,byte[] id,Listener listener,Source mic,byte[] mode)throws Exception{
        boolean pilot=mode!=null,continuous=pilot&&listener.continuous();
        String phase="正在听 · 点按退出";
        int offset=pilot?21:17,frames=0;
        byte[] pcm=Arrays.copyOf(packet(pilot?VOICE:AUDIO,id),offset+640);
        // Keep at most the last 80 ms while the Mac routes the input. Read the
        // microphone continuously, but never send PCM without the matching grant.
        byte[] pending=new byte[3200];
        int used=0,tick=0;
        boolean granted=false,heard=false;
        long deadline=SystemClock.elapsedRealtime()+2000,next=0;
        try{
            if(!listener.current())return;
            byte[] begin=packet(continuous?LIVE_START:pilot?PRESS:BEGIN,id);
            if(pilot){
                begin=Arrays.copyOf(begin,33);
                System.arraycopy(mode,0,begin,17,16);
            }
            link.sendMic(begin);
            listener.status("等待电脑确认",false,0);
            while(listener.current()){
                if(!link.micReady())throw new IOException("传音直连已断开");
                byte[] response=link.readMic(4);
                int code=reply(response,id);
                if(continuous&&response!=null&&response.length>17&&response.length<=1024){
                    int kind=reply(Arrays.copyOf(response,17),id);
                    if(kind>=LIVE_REPLY&&kind<=LIVE_STATUS&&listener.current()){
                        String text=new String(response,17,response.length-17,java.nio.charset.StandardCharsets.UTF_8);
                        if(kind==LIVE_FAILURE)throw new IOException(text);
                        phase=kind==LIVE_STATUS?text:"正在听 · 点按退出";
                        listener.message(kind,text);
                    }
                }
                if(!listener.current())return;
                long now=SystemClock.elapsedRealtime();
                if(code==GRANTED||code==HEARD){
                    if(!granted)listener.status("传音已连接",false,0);
                    granted=true;deadline=now+(continuous?4000:850);
                    if(code==HEARD&&!heard){heard=true;listener.status(continuous?phase:pilot?"正在听 · 松手执行":"正在传音",true,0);}
                }else if(pilot&&(code==LOST||code==ENDED)){
                    throw new IOException(code==LOST?"声音不完整，请重说":"Pilot 已退出");
                }else if(code>=4&&code<=7){listener.denied(code);return;}
                if(now>deadline)throw new IOException(heard?"传音中断，电脑已收到部分语音，请核对结果":granted?"未收到音频回执，请先核对结果":"电脑未响应传音请求");
                int n=mic.read(pending,used,640);
                if(n<0)throw new IOException("读取麦克风失败");
                used+=n;
                if(used>2560){
                    System.arraycopy(pending,used-2560,pending,0,2560);
                    used=2560;
                }
                if(!granted||now<next||used<640)continue;
                if(pilot)java.nio.ByteBuffer.wrap(pcm).putInt(17,frames);
                System.arraycopy(pending,0,pcm,offset,640);
                used-=640;
                System.arraycopy(pending,640,pending,0,used);
                if(!listener.current())return;
                try{
                    long until=now+1100;
                    while(listener.current()){
                        try{link.sendMic(pcm);break;}
                        catch(Exception x){if(!continuous||!link.micReady()||SystemClock.elapsedRealtime()>=until)throw x;SystemClock.sleep(20);}
                    }
                    frames++;next=now+14;
                }
                catch(Exception busy){if(pilot||!link.micReady())throw busy;next=now+20;continue;}
                if(heard&&++tick%3==0){
                    int peak=0;
                    for(int i=offset;i<pcm.length;i+=2)peak=Math.max(peak,Math.abs((pcm[i]&255)|(pcm[i+1]<<8)));
                    listener.status(continuous?phase:pilot?"正在听 · 松手执行":"正在传音",true,Math.min(1,peak/10000f));
                }
            }
        }catch(Exception e){
            heard=false;
            throw e;
        }finally{
            boolean send=!continuous&&pilot&&heard&&listener.commit();
            byte[] end=send?numbered(SUBMIT,id,frames):packet(STOP,id);
            for(int i=0;i<3&&link.micReady();i++){
                try{link.sendMic(end);if(!send)break;}
                catch(Exception busy){SystemClock.sleep(15);}
            }
        }
    }
}
