package cn.sharkode.mobile;
import android.app.Activity;
import android.os.Bundle;
import android.webkit.*;
import android.net.Uri;
import android.util.Base64;
import org.json.JSONObject;
import java.io.*;
import java.net.*;
import java.util.*;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;
import javax.crypto.*;
import javax.crypto.spec.*;
import static java.nio.charset.StandardCharsets.UTF_8;

final class HostClient {
    static final class InvalidCode extends IOException{
        InvalidCode(){super("验证码错误或已过期，请重新输入或获取新验证码");}
    }
    private static final class SignalClock {
        final long epoch, tick;
        SignalClock(long date){epoch=date;tick=android.os.SystemClock.elapsedRealtime();}
        long now(){return epoch+(android.os.SystemClock.elapsedRealtime()-tick);}
    }
    private static volatile SignalClock clock;
    private static double signalNow(){
        SignalClock sample=clock;
        if(sample==null || android.os.SystemClock.elapsedRealtime()-sample.tick>=300000){
            HttpURLConnection health=null;
            try{
                health=(HttpURLConnection)new URL("https://gateway.example.invalid/health").openConnection();
                health.setInstanceFollowRedirects(false);
                health.setUseCaches(false);
                health.setConnectTimeout(1500);
                health.setReadTimeout(1500);
                if(health.getResponseCode()==204 && health.getDate()>0){
                    sample=new SignalClock(health.getDate());
                    clock=sample;
                }
            }catch(IOException ignored){}finally{if(health!=null)health.disconnect();}
        }
        return (sample==null?System.currentTimeMillis():sample.now())/1000.0;
    }
    static volatile String routeClient="";
    private String token="", device="";
    volatile DirectAddressSettings.Target directTarget;
    private byte[] secret;
    volatile peer.Link rpcLink;
    static final class RelayDenied extends IOException {
        final boolean pro;
        RelayDenied(boolean pro){super("暂时无法直连电脑");this.pro=pro;}
    }
    static final class UpgradeRequired extends IOException {
        UpgradeRequired(){super("请更新 Sharkode 后再连接。");}
    }
    static final class AccessDenied extends IOException {
        final int status;
        AccessDenied(int status){super(status==401?"登录已过期，请在设置中退出并重新登录":"电脑未授权，点此管理设备或重新扫码");this.status=status;}
    }
    static final class Rejected extends IOException { Rejected(String message){super(message);} }
    volatile String privateRoute="off";
    boolean allowOfficial(){return privateRoute.equals("off")||privateRoute.endsWith("+official");}
    JSONObject relayConfig(String op,JSONObject body)throws Exception{
        return post("private-relay/"+device.toLowerCase(java.util.Locale.ROOT)+"/"+op,body);
    }
    String deviceId(){return device;}
    String voiceToken(){return token;}
    JSONObject session(String email,String computer,String target)throws Exception {
        DirectAddressSettings.Target hint=directTarget;
        return new JSONObject().put("directAddress",hint==null?"":hint.address).put("directPort",hint==null?0:hint.port).put("email",email).put("computer",computer).put("target",target).put("token",token).put("device",device).put("secret",secret==null?"":Base64.encodeToString(secret,2));
    }
    void joinAccount(String target)throws Exception{
        String computerId=UUID.fromString(target).toString(),id=UUID.randomUUID().toString();
        java.security.KeyPairGenerator generator=java.security.KeyPairGenerator.getInstance("RSA");
        generator.initialize(2048);
        java.security.KeyPair keys=generator.generateKeyPair();
        // X.509 SubjectPublicKeyInfo ends in the DER PKCS#1 public key.
        byte[] der=keys.getPublic().getEncoded();
        if(der.length<270||der[der.length-270]!=0x30)throw new IOException("无法准备电脑连接");
        String pub=Base64.encodeToString(Arrays.copyOfRange(der,der.length-270,der.length),Base64.NO_WRAP);
        JSONObject reply=post("devices/"+computerId+"/join",new JSONObject().put("id",id).put("data",pub));
        if(!id.equalsIgnoreCase(reply.getString("id")))throw new IOException("连接请求已变化，请重试");
        Cipher cipher=Cipher.getInstance("RSA/ECB/OAEPWithSHA-256AndMGF1Padding");
        cipher.init(Cipher.DECRYPT_MODE,keys.getPrivate(),new OAEPParameterSpec("SHA-256","MGF1",java.security.spec.MGF1ParameterSpec.SHA256,PSource.PSpecified.DEFAULT));
        byte[] result=cipher.doFinal(Base64.decode(reply.getString("data"),Base64.DEFAULT));
        byte[] prefix=(computerId+"/"+id+"/").getBytes(UTF_8);
        if(result.length!=prefix.length+32||!Arrays.equals(prefix,Arrays.copyOf(result,prefix.length)))throw new IOException("连接信息不匹配，请重试");
        secret=Arrays.copyOfRange(result,prefix.length,result.length);
        device=computerId;
    }
    void restore(JSONObject state)throws Exception {token=state.getString("token");device=state.optString("device");directTarget=DirectAddressSettings.read(state);secret=device.isEmpty()?null:Base64.decode(state.getString("secret"),0);}
    JSONObject post(String path,JSONObject body)throws Exception{return post(path,body,false);}
    private JSONObject post(String path,JSONObject body,boolean file)throws Exception{return post(path,body,file,null,null,null,false,false);}
    private JSONObject post(String path,JSONObject body,boolean file,String route,PreviewRequest preview,String pictureKind,boolean renew,boolean candidates)throws Exception{
        HttpURLConnection c=(HttpURLConnection)new URL("https://gateway.example.invalid/v1/"+path).openConnection();
        try{
            if(preview!=null)preview.attach(c);
            // Only the authenticated lease uses the direct metering lane.
            // Never let one signalling timeout outlive the entire lease.
            boolean lease="direct".equals(route);
            c.setConnectTimeout(candidates?1100:lease?1400:renew?1000:10000);
            c.setReadTimeout(candidates?1600:lease?2200:renew?1800:18000);
            c.setInstanceFollowRedirects(false);
            c.setRequestMethod("POST");c.setDoOutput(true);c.setRequestProperty("Content-Type","application/json");
            if(path.endsWith("/ticket")){c.setConnectTimeout(1200);c.setReadTimeout(2000);}
            if((path.endsWith("/call")||path.endsWith("/join")||path.startsWith("private-relay/"))&&!routeClient.isEmpty())c.setRequestProperty("X-Sharkode-Client",routeClient);
            if(pictureKind!=null)c.setRequestProperty("X-Sharkode-Picture",pictureKind);
            if(route!=null)c.setRequestProperty("X-Sharkode-Video",route);
            if(file)c.setRequestProperty("X-Sharkode-Traffic","attachment");
            c.setRequestProperty("X-Sharkode-Meter","1");
            if(!token.isEmpty())c.setRequestProperty("Authorization","Bearer "+token);
            try(OutputStream o=c.getOutputStream()){o.write(body.toString().getBytes(UTF_8));}
            int status=c.getResponseCode();
            if(path.endsWith("/call")){
                String hint=c.getHeaderField("X-Sharkode-Private");
                if(hint!=null&&hint.matches("off|only|(auto|first)([+]official)?"))privateRoute=hint;
            }
            if(status/100==2 && c.getDate()>0)clock=new SignalClock(c.getDate());
            if(status==403&&("login".equals(path)||"email/finish".equals(path))&&c.getErrorStream()!=null){
                try(BufferedReader in=new BufferedReader(new InputStreamReader(c.getErrorStream(),UTF_8))){
                    String line=in.readLine();
                    if(line!=null&&line.contains("\"account_disabled\""))throw new IOException("账号已停用。如有疑问，请访问 gateway.example.invalid/support/ 联系支持。");
                }
                throw new IOException("登录未通过，请检查账号状态。");
            }
            if("commerce/access".equals(path)&&status==401)throw new IOException("登录已过期，请退出后重新登录。");
            if(status/100!=2&&("email/finish".equals(path)||"email/code".equals(path))){
                String reason=null;
                if(c.getErrorStream()!=null){
                    try(BufferedReader in=new BufferedReader(new InputStreamReader(c.getErrorStream(),UTF_8))){
                        reason=in.readLine();
                    }
                }
                if(status==422&&"invalid_code".equals(reason))throw new InvalidCode();
                throw new IOException(EmailFlow.error(status,reason,"email/code".equals(path)));
            }
            if(path.startsWith("android/watch/")&&(status==401||status==403))throw new AccessDenied(status);
            if(path.startsWith("devices/")&&(path.endsWith("/call")||path.endsWith("/join"))){
                if(status==402&&"relay".equals(route)&&c.getErrorStream()!=null){
                    try(BufferedReader in=new BufferedReader(new InputStreamReader(c.getErrorStream(),UTF_8))){
                        String code=in.readLine();
                        if("relay_pro_required".equals(code)||"relay_disabled".equals(code))throw new RelayDenied("relay_pro_required".equals(code));
                    }
                }
                if(status==412)throw new UpgradeRequired();
                if(status==426&&path.endsWith("/join"))throw new IOException("请先更新电脑端 Sharkode，即可直接连接。");
                if(file&&status==426)throw new IOException("请更新电脑端后再上传文件。");
                if(status==504)throw new IOException("电脑未响应，请确认电脑端在线且已开启共享");
                if(status==403||status==401)throw new AccessDenied(status);
                if(status==503)throw new IOException("连接服务繁忙，稍后自动重试");
            }
            if(status/100!=2)throw new IOException(status==401?"登录信息无效，请检查邮箱和密码":"请求失败（"+status+"）");
            try(InputStream in=c.getInputStream();ByteArrayOutputStream out=new ByteArrayOutputStream()){
                byte[] buf=new byte[8192];int n;while((n=in.read(buf))!=-1){if(out.size()+n>12000000)throw new IOException("画面太大");out.write(buf,0,n);}
                return out.size()==0?new JSONObject():new JSONObject(out.toString("UTF-8"));
            }
        }finally{if(preview!=null)preview.detach(c);c.disconnect();}
    }
    JSONObject handle(String op,JSONObject data)throws Exception{return handle(op,data,null);}
    JSONObject handle(String op,JSONObject data,PreviewRequest preview)throws Exception{
        if(op.equals("login")){token=post("login",data).getString("token");return new JSONObject();}
        if(op.equals("pair")){
            Uri u=Uri.parse(data.getString("link").trim());
            if(!"sharkode".equals(u.getScheme())&&!"pulselink".equals(u.getScheme()))throw new IOException("请粘贴电脑端的配对链接");
            String target=UUID.fromString(u.getQueryParameter("device")).toString();
            byte[] key=Base64.decode(u.getFragment(),0);if(key.length!=32)throw new IOException("配对链接不完整");
            String claim=u.getQueryParameter("claim");
            if(claim!=null)post("enroll/claim",new JSONObject().put("device",target).put("secret",claim));
            else if(!"active".equals(post("commerce/binding-state",new JSONObject().put("device",target)).optString("state")))throw new IOException("绑定码已失效，请在电脑端刷新后重试");
            rpcLink=null;secret=key;directTarget=null;device=target;return new JSONObject();
        }
        if(!op.equals("remote")||secret==null)throw new IOException("请先绑定电脑");
        peer.Link direct=rpcLink;
        if(direct!=null && data.length()==1){
            boolean text=data.has("control")&&data.getJSONObject("control").getJSONObject("_0").getJSONObject("gesture").has("type");
            boolean write=data.has("attachment")&&"write".equals(data.getJSONObject("attachment").getJSONObject("_0").optString("operation"));
            if(text||write||data.has("windows")){
                try{
                    byte[] result=direct.exchange(new JSONObject().put("rpc",data).toString().getBytes(UTF_8),data.has("windows")?1800:10000);
                    JSONObject reply=new JSONObject(new String(result,UTF_8));
                    if(reply.has("rejected"))throw new Rejected(reply.getJSONObject("rejected").getString("_0"));
                    return reply.getJSONObject("state").getJSONObject("_0");
                }catch(Rejected denied){throw denied;}
                catch(Exception lost){
                    if(rpcLink==direct)rpcLink=null;
                    if(text)throw new IOException("未收到文字回执，请先查看电脑，避免重复发送",lost);
                }
            }
        }
        String id=UUID.randomUUID().toString();
        Cipher cipher=Cipher.getInstance("AES/GCM/NoPadding");
        SecretKeySpec key=new SecretKeySpec(secret,"AES");
        cipher.init(Cipher.ENCRYPT_MODE,key);
        cipher.updateAAD((device+"/"+id+"/call").getBytes(UTF_8));
        JSONObject call=new JSONObject().put("request",data).put("expires",signalNow()+15);
        if(data.has("stillDigest"))call.put("stillDigest",data.remove("stillDigest"));
        if(data.has("videoWindow")){
            call.put("relayAfter",data.remove("relayAfter"));
            call.put("relayQuality",data.remove("relayQuality"));
        }
        byte[] iv=cipher.getIV(), enc=cipher.doFinal(call.toString().getBytes(UTF_8));
        byte[] joined=Arrays.copyOf(iv,iv.length+enc.length);System.arraycopy(enc,0,joined,iv.length,enc.length);
        // Swift serializes UUIDs uppercase. Legacy gateways match the wire ID exactly.
        // AES-GCM associated data above and below must continue to use lowercase.
        JSONObject privacy=data.optJSONObject("privacyScreen");
        boolean renew=privacy!=null&&"renew".equals(privacy.optString("_2"));
        JSONObject reply=post("devices/"+device+"/call",new JSONObject().put("id",id.toUpperCase(Locale.ROOT)).put("data",Base64.encodeToString(joined,2)),data.has("attachment"),data.has("peerLease")?"direct":data.has("videoWindow")||data.has("window")||data.has("screen")?"relay":null,preview,data.has("videoWindow")?"pull":data.has("screen")||data.has("window")?"still":null,renew,data.has("peerCandidates"));
        if(!id.equalsIgnoreCase(reply.getString("id")))throw new IOException("回执不匹配");
        byte[] raw=Base64.decode(reply.getString("data"),0);
        cipher.init(Cipher.DECRYPT_MODE,key,new GCMParameterSpec(128,raw,0,12));cipher.updateAAD((device+"/"+id+"/reply").getBytes(UTF_8));
        JSONObject result=new JSONObject(new String(cipher.doFinal(raw,12,raw.length-12),UTF_8));
        if(result.has("rejected"))throw new Rejected(result.getJSONObject("rejected").getString("_0"));
        return result.getJSONObject("state").getJSONObject("_0");
    }
}
