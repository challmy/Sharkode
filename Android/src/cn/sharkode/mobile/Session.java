package cn.sharkode.mobile;

import android.content.Context;
import android.security.keystore.*;
import android.util.Base64;
import org.json.JSONObject;
import javax.crypto.*;
import javax.crypto.spec.GCMParameterSpec;
import java.security.KeyStore;
import java.nio.charset.StandardCharsets;

final class Session {
    private static SecretKey key() throws Exception {
        KeyStore store=KeyStore.getInstance("AndroidKeyStore");store.load(null);
        if(store.containsAlias("sharkode.session"))return (SecretKey)store.getKey("sharkode.session",null);
        KeyGenerator gen=KeyGenerator.getInstance("AES","AndroidKeyStore");
        gen.init(new KeyGenParameterSpec.Builder("sharkode.session",KeyProperties.PURPOSE_ENCRYPT|KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes("GCM").setEncryptionPaddings("NoPadding").build());
        return gen.generateKey();
    }
    static void save(Context ctx,JSONObject state)throws Exception{
        save(ctx,"session",state);
    }
    static void save(Context ctx,String slot,JSONObject state)throws Exception{
        save(ctx,slot,state,false);
    }
    static void save(Context ctx,String slot,JSONObject state,boolean durable)throws Exception{
        Cipher c=Cipher.getInstance("AES/GCM/NoPadding");c.init(Cipher.ENCRYPT_MODE,key());
        String sealed=Base64.encodeToString(c.getIV(),2)+"."+Base64.encodeToString(c.doFinal(state.toString().getBytes(StandardCharsets.UTF_8)),2);
        android.content.SharedPreferences.Editor edit=ctx.getSharedPreferences("sharkode",0).edit().putString(slot,sealed);
        if(!durable)edit.apply();
        else if(!edit.commit())throw new java.io.IOException("写入失败");
    }
    static JSONObject read(Context ctx)throws Exception{
        return read(ctx,"session");
    }
    static JSONObject read(Context ctx,String slot)throws Exception{
        String sealed=ctx.getSharedPreferences("sharkode",0).getString(slot,null);if(sealed==null)return null;
        String[] halves=sealed.split("\\.");Cipher c=Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.DECRYPT_MODE,key(),new GCMParameterSpec(128,Base64.decode(halves[0],2)));
        return new JSONObject(new String(c.doFinal(Base64.decode(halves[1],2)),StandardCharsets.UTF_8));
    }
}
