package cn.sharkode.mobile;

import android.app.Dialog;
import android.content.*;
import android.graphics.*;
import android.net.Uri;
import android.view.*;
import android.widget.*;
import okhttp3.*;
import org.json.*;
import java.io.*;
import java.util.*;
import java.util.concurrent.TimeUnit;

final class Feedback {
    private final Main app;
    private final OkHttpClient http=new OkHttpClient.Builder().callTimeout(90,TimeUnit.SECONDS).followRedirects(false).build();
    private final ArrayList<Uri> images=new ArrayList<>();
    private Dialog sheet;
    private EditText message,contact;
    private TextView selected,note,submit;
    private LinearLayout history;
    private boolean sending;
    Feedback(Main app){this.app=app;}
    void open(){open("");}
    void open(String prefill){
        StationSheet panel=new StationSheet(app,"提交反馈");sheet=panel;
        LinearLayout form=panel.body;message=app.field(form,"反馈内容",1);message.setSingleLine(false);message.setMinLines(3);
        message.setFilters(new android.text.InputFilter[]{new android.text.InputFilter.LengthFilter(2000)});
        message.setText(prefill);message.setSelection(message.length());
        String report=ExitReport.read(app);
        if(!report.isEmpty()){
            TextView add=app.button(form,"附上最近一次异常记录",()->{
                if(!sending&&!message.getText().toString().contains(report))message.append("\n"+report);
            });
            add.setContentDescription("将设备型号和异常信息添加到正文，确认提交后才发送");
        }
        selected=app.button(form,"添加图片",()->{
            if(sending)return;
            Intent picker=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("image/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE,true);
            app.startActivityForResult(picker,7);
        });
        form.addView(app.text("最多 3 张，每张不超过 10 MB",13));
        contact=app.field(form,"邮箱或手机号（选填）",1);
        submit=app.button(form,"提交反馈",this::send);note=app.text("",14);form.addView(note);
        history=app.column();form.addView(history);images.clear();
        sheet.show();
        refresh();
    }
    void picked(Intent data){
        if(data==null||sheet==null||!sheet.isShowing())return;
        ArrayList<Uri> batch=new ArrayList<>();
        if(data.getClipData()!=null){for(int i=0;i<data.getClipData().getItemCount();i++)batch.add(data.getClipData().getItemAt(i).getUri());}
        else if(data.getData()!=null)batch.add(data.getData());
        if(batch.size()>3){note.setText("最多可选择 3 张图片");return;}
        images.clear();images.addAll(batch);selected.setText("已选 "+images.size()+" 张 · 重新选择");
    }
    private byte[] jpeg(Uri uri)throws IOException{
        final int cap=10<<20;byte[] bytes;
        try(InputStream in=app.getContentResolver().openInputStream(uri);ByteArrayOutputStream out=new ByteArrayOutputStream()){
            if(in==null)throw new IOException("无法打开图片");
            byte[] buf=new byte[16384];int n;
            while((n=in.read(buf))!=-1){if(out.size()+n>cap)throw new IOException("每张图片须小于或等于 10 MB");out.write(buf,0,n);}bytes=out.toByteArray();
        }
        Bitmap image=ImageDecoder.decodeBitmap(ImageDecoder.createSource(java.nio.ByteBuffer.wrap(bytes)),(decoder,info,source)->{
            int width=info.getSize().getWidth(),height=info.getSize().getHeight();
            float scale=Math.min(1f,2200f/Math.max(width,height));decoder.setTargetSize(Math.max(1,Math.round(width*scale)),Math.max(1,Math.round(height*scale)));decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
        });
        try(ByteArrayOutputStream out=new ByteArrayOutputStream()){
            if(!image.compress(Bitmap.CompressFormat.JPEG,85,out)||out.size()>cap)throw new IOException("图片转换失败");return out.toByteArray();
        }finally{image.recycle();}
    }
    private String post(String endpoint,RequestBody body)throws Exception{
        Request request=new Request.Builder().url("https://gateway.example.invalid/v1/feedback"+endpoint).header("Authorization","Bearer "+app.host.voiceToken()).post(body).build();
        try(Response r=http.newCall(request).execute()){
            if(!r.isSuccessful())throw new IOException(r.code()==429?"提交较频繁，请稍后再试":r.code()==400?"请检查反馈内容和联系方式":"反馈服务暂时不可用（"+r.code()+"）");
            return r.body()==null?"":r.body().string();
        }
    }
    private void refresh(){
        final Dialog owner=sheet;
        app.network.execute(()->{
            try{
                JSONArray rows=new JSONArray(post("/history",RequestBody.create(null,new byte[0])));
                app.main.post(()->{
                    if(owner!=sheet||!owner.isShowing())return;
                    history.removeAllViews();
                    if(rows.length()>0)history.addView(app.text("我的反馈",17));
                    for(int i=0;i<rows.length();i++){JSONObject t=rows.optJSONObject(i);if(t==null)continue;
                        TextView row=app.text(t.optString("Message")+"\n"+(t.optString("Reply").isEmpty()?t.optBoolean("Closed")?"已处理":"待回复":t.optString("Reply")),14);
                        row.setGravity(Gravity.START);row.setPadding(0,app.dp(10),0,0);history.addView(row);}
                });
            }catch(Exception ex){app.main.post(()->{if(owner==sheet&&owner.isShowing())note.setText(ex.getMessage());});}
        });
    }
    private void send(){
        String msg=message.getText().toString().trim(),addr=contact.getText().toString().trim();
        if(sending||msg.isEmpty()){if(msg.isEmpty())note.setText("请填写反馈内容");return;}
        sending=true;submit.setEnabled(false);sheet.setCancelable(false);note.setText("正在提交…");
        ArrayList<Uri> photos=new ArrayList<>(images);
        app.network.execute(()->{
            try{
                MultipartBody.Builder form=new MultipartBody.Builder().setType(MultipartBody.FORM).addFormDataPart("message",msg).addFormDataPart("contact",addr);
                for(Uri uri:photos)form.addFormDataPart("image","image.jpg",RequestBody.create(MediaType.parse("image/jpeg"),jpeg(uri)));
                post("",form.build());
                app.main.post(()->{message.setText("");contact.setText("");images.clear();selected.setText("添加图片");note.setText("已提交，可在此查看回复");if(!app.isDestroyed())refresh();});
            }catch(Exception ex){app.main.post(()->note.setText(ex.getMessage()));}
            finally{app.main.post(()->{sending=false;submit.setEnabled(true);sheet.setCancelable(true);});}
        });
    }
}
