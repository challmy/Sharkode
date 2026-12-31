package cn.sharkode.mobile;

import android.content.ContentResolver;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.util.Base64;
import org.json.JSONObject;
import java.io.*;
import java.util.UUID;

final class FileTransfer {
    private final HostClient host;
    private final String instance,target,title;
    final String id=UUID.randomUUID().toString();
    volatile String name; volatile boolean saved,attached; String status="正在传输";
    boolean belongs(String computer,String window){return instance.equals(computer)&&target.equals(window);}
    long size;
    FileTransfer(HostClient host,String instance,String target,String title){this.host=host;this.instance=instance;this.target=target;this.title=title;}
    String send(String operation,long offset,byte[] data,int count)throws Exception{
        JSONObject packet=Main.obj("id",id,"instance",instance,"window",target,"windowTitle",title,"name",name,"size",size,"operation",operation,"offset",offset);
        if(data!=null)packet.put("bytes",Base64.encodeToString(data,0,count,Base64.NO_WRAP));
        JSONObject request=Main.obj("attachment",Main.obj("_0",packet));
        try{return host.handle("remote",request).getString("attachmentResult");}catch(java.net.SocketTimeoutException ex){return host.handle("remote",request).getString("attachmentResult");}
    }
    interface Progress { void changed(long done,long total)throws IOException; }
    String upload(ContentResolver resolver,Uri uri)throws Exception{return upload(resolver,uri,null);}
    String upload(ContentResolver resolver,Uri uri,Progress progress)throws Exception{
        JSONObject state=host.handle("remote",Main.obj("status",Main.obj()));
        if(!instance.equalsIgnoreCase(state.optString("instance")))throw new IOException("电脑连接已变化，请重新打开窗口。");
        if(!state.optBoolean("supportsAttachments"))throw new IOException("请在电脑端检查更新，更新后重新打开窗口。");
        try(Cursor c=resolver.query(uri,new String[]{OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE},null,null,null)){
            if(c==null||!c.moveToFirst()||c.isNull(1))throw new IOException("无法读取文件大小，请先保存到手机");
            if(progress!=null&&(!java.util.Objects.equals(name,c.getString(0))||size!=c.getLong(1)))throw new IOException("文件内容已变化，请重新选择");
            name=c.getString(0);size=c.getLong(1);
        }
        if(size<0)throw new IOException("文件大小未知");
        try(InputStream input=resolver.openInputStream(uri)){
            if(input==null)throw new IOException("无法打开文件");
            if(progress!=null)progress.changed(0,size);
            send("begin",0,null,0);
            long offset=0;
            try{
                byte[] data=new byte[262144];
                while(offset<size){int n=input.read(data,0,(int)Math.min(data.length,size-offset));if(n<=0)throw new EOFException("文件读取中断");send("write",offset,data,n);offset+=n;if(progress!=null)progress.changed(offset,size);}
                send("finish",progress==null?0:offset,null,0);saved=true;
            }catch(Exception e){try{send("cancel",0,null,0);}catch(Exception ignored){}throw e;}
        }
        if(progress!=null)return "已上传";
        if(Main.isDisplay(target))return "已传到电脑";
        String status=send("paste",0,null,0);
        if(status.equals("inspect")){Thread.sleep(450);status=send("verify",0,null,0);}
        attached=status.equals("attached")||status.equals("inspect");return status.equals("attached")?"已添加到窗口":"已传到电脑，请查看窗口";
    }
}
