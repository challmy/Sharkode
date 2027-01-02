package cn.sharkode.mobile;

import android.app.AlertDialog;
import android.content.*;
import android.graphics.*;
import android.net.Uri;
import android.view.*;
import android.widget.*;
import org.json.JSONObject;
import okhttp3.*;
import java.io.IOException;
import java.security.MessageDigest;
import java.util.concurrent.TimeUnit;

final class SettingsBanner {
    private static final String URL="https://gateway.example.invalid/v1/settings-banner";
    private static final OkHttpClient HTTP=new OkHttpClient.Builder()
        .followRedirects(false).callTimeout(6, TimeUnit.SECONDS).build();
    private static final android.util.LruCache<String,Bitmap> recent=new android.util.LruCache<>(2);
    static LinearLayout slot(StationSheet sheet){
        LinearLayout slot=sheet.group();
        slot.setVisibility(View.GONE);
        return slot;
    }
    private static byte[] get(String url,int limit)throws IOException {
        try(Response response=HTTP.newCall(new Request.Builder().url(url).build()).execute()){
            if(response.code()!=200 || response.body()==null || response.body().contentLength()>limit)return null;
            if(response.body().source().request(limit+1L))return null;
            return response.body().bytes();
        }
    }
    private static Bitmap picture(String key)throws Exception {
        if(!key.matches("[a-f0-9]{64}"))return null;
        Bitmap cached=recent.get(key);
        if(cached!=null)return cached;
        byte[] body=get(URL+"/"+key,524288);
        if(body==null)return null;
        StringBuilder hash=new StringBuilder();
        for(byte b:MessageDigest.getInstance("SHA-256").digest(body))hash.append(String.format(java.util.Locale.ROOT,"%02x",b&255));
        if(!key.contentEquals(hash))return null;
        Bitmap image=BitmapFactory.decodeByteArray(body,0,body.length);
        if(image!=null)recent.put(key,image);
        return image;
    }
    static void load(Main app,StationSheet sheet,LinearLayout top,LinearLayout bottom){
        // Keep advertising IO off the remote control executor.
        sheet.body.post(()->{
            if(!sheet.isShowing())return;
            HTTP.dispatcher().executorService().execute(()->{
                try{
                    byte[] data=get(URL,32768);
                    if(data==null)return;
                    org.json.JSONArray ads=new org.json.JSONArray(new String(data,java.nio.charset.StandardCharsets.UTF_8));
                    for(int i=0;i<Math.min(2,ads.length());i++){
                        JSONObject ad=ads.optJSONObject(i);
                        if(ad==null)continue;
                        String position=ad.optString("Position");
                        if(!position.equals("top")&&!position.equals("bottom"))continue;
                        LinearLayout slot=position.equals("top")?top:bottom;
                        HTTP.dispatcher().executorService().execute(()->{
                            try{
                                String kind=ad.getString("Kind");
                                Bitmap bitmap=kind.equals("image")?picture(ad.getString("Image")):null;
                                if(!kind.equals("text")&&bitmap==null)return;
                                app.main.post(()->{
                                    if(sheet.isShowing()&&!app.isDestroyed()&&slot.getChildCount()==0)show(app,slot,ad,bitmap);
                                });
                            }catch(Exception ignored){/* Failure is local to this slot. */}
                        });
                    }
                }catch(Exception ignored){/* Offline settings remain usable. */}
            });
        });
    }
    private static void show(Main app,LinearLayout group,JSONObject ad,Bitmap bitmap){
        String title=ad.optString("Title"),detail=ad.optString("Detail"),action=ad.optString("Action"),value=ad.optString("Value");
        long end=ad.optLong("End")*1000;
        if(title.isEmpty()||end>0&&end<=System.currentTimeMillis())return;
        boolean web="web".equals(action),copy="copy".equals(action);
        if(web&&(!"https".equalsIgnoreCase(Uri.parse(value).getScheme())||Uri.parse(value).getHost()==null||Uri.parse(value).getUserInfo()!=null))return;
        int pad=app.dp(16);
        View creative;
        if(bitmap!=null){
            ImageView image=new ImageView(app);image.setAdjustViewBounds(true);
            image.setScaleType(ImageView.ScaleType.FIT_CENTER);image.setContentDescription(title);
            image.setImageBitmap(bitmap);creative=image;
        }else{
            LinearLayout text=app.column();text.setPadding(pad,pad,pad,0);
            TextView heading=app.text(title,17);heading.setGravity(Gravity.START);heading.setTypeface(Typeface.DEFAULT_BOLD);
            text.addView(heading,-1,-2);
            if(!detail.isEmpty()){
                TextView desc=app.text(detail,14);desc.setGravity(Gravity.START);desc.setTextColor(0xff55555b);
                desc.setPadding(0,app.dp(5),0,0);text.addView(desc,-1,-2);
            }
            creative=text;
        }
        group.addView(creative,-1,-2);
        LinearLayout footer=new LinearLayout(app);footer.setGravity(Gravity.CENTER_VERTICAL);
        TextView info=app.text("广告  ·  为什么看到此广告？",12);
        info.setTextColor(0xff68686f);info.setGravity(Gravity.START|Gravity.CENTER_VERTICAL);
        info.setPadding(app.dp(14),0,0,0);info.setMinHeight(app.dp(34));
        info.setOnClickListener(v->new AlertDialog.Builder(app).setTitle("关于这条广告")
            .setMessage("这是设置页统一展示的赞助内容，未根据你的个人资料、对话或操作记录定向投放。")
            .setNegativeButton("关闭",null).setPositiveButton("举报广告",(dialog,which)->
                app.feedback.open("设置页广告举报 "+ad.optString("Position")+" #"+ad.optInt("Version")+" · "+title+"\n")).show());
        footer.addView(info,new LinearLayout.LayoutParams(0,-2,1));
        if(web||copy){
            TextView link=app.text(web?"了解详情 ↗":"复制",13);
            link.setTextColor(0xff68686f);
            link.setPadding(app.dp(10),0,app.dp(14),0);link.setMinHeight(app.dp(34));link.setGravity(Gravity.CENTER);
            View.OnClickListener activate=v->{
                if(end>0&&end<=System.currentTimeMillis()){group.setVisibility(View.GONE);return;}
                if(copy){
                    app.getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText(title,value));
                    link.setText("已复制");
                }else try{app.startActivity(new Intent(Intent.ACTION_VIEW,Uri.parse(value)).addCategory(Intent.CATEGORY_BROWSABLE));}
                catch(ActivityNotFoundException ex){Toast.makeText(app,"无法打开网页",Toast.LENGTH_SHORT).show();}
            };
            creative.setOnClickListener(activate);link.setOnClickListener(activate);footer.addView(link,-2,-2);
        }
        group.addView(footer,-1,-2);
        group.setVisibility(View.VISIBLE);
        if(end>0){
            Runnable hide=()->group.setVisibility(View.GONE);
            group.postDelayed(hide,Math.max(0,end-System.currentTimeMillis()));
            group.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener(){
                public void onViewAttachedToWindow(View v){}
                public void onViewDetachedFromWindow(View v){v.removeCallbacks(hide);}
            });
        }
    }
}
