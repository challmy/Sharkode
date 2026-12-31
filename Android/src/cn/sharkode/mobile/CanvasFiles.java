package cn.sharkode.mobile;

import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import java.io.IOException;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;
import org.json.*;

// The WebView receives opaque handles only. Only the system picker grants access.
final class CanvasFiles {
    static final int PICK=812;
    final CanvasDialog dialog;
    private final Map<String,Part> parts=new ConcurrentHashMap<>();
    private volatile String thread="";
    private String pending;
    private int limit;
    volatile boolean cancelled;
    static final class Part {
        final Uri uri;
        final FileTransfer transfer;
        Part(Uri uri, FileTransfer transfer){this.uri=uri;this.transfer=transfer;}
    }
    CanvasFiles(CanvasDialog dialog){this.dialog=dialog;}
    void reset(String next){cancelled=true;parts.clear();thread=next;pending=null;}
    void pick(String id,boolean images,int remaining){
        if(!dialog.active()||pending!=null||remaining<1||id.isEmpty())return;
        if(!thread.equals(id))reset(id);
        pending=id;limit=Math.min(remaining,8-parts.size());
        Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType(images?"image/*":"*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE,limit>1)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        try{dialog.app.startActivityForResult(intent,PICK);}
        catch(RuntimeException e){pending=null;dialog.js("warn('无法打开系统文件选择器')");}
    }
    void picked(Intent data){
        String id=pending;pending=null;
        if(data==null||id==null||!dialog.active())return;
        Set<Uri> uris=new LinkedHashSet<>();
        if(data.getData()!=null)uris.add(data.getData());
        if(data.getClipData()!=null)for(int i=0;i<data.getClipData().getItemCount();i++)
            uris.add(data.getClipData().getItemAt(i).getUri());
        int allowed=limit;
        dialog.app.network.execute(()->{
            int count=0;
            for(Uri uri:uris){
                if(!dialog.active()||!thread.equals(id))return;
                if(count>=allowed){dialog.js("warn('一次最多添加 8 个附件')");break;}
                if(uri==null||!"content".equals(uri.getScheme()))continue;
                try(Cursor c=dialog.app.getContentResolver().query(uri,new String[]{OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE},null,null,null)){
                    if(c==null||!c.moveToFirst()||c.isNull(1)||c.getLong(1)<0)throw new IOException();
                    String name=c.getString(0);if(name==null||name.isEmpty())throw new IOException();
                    FileTransfer t=new FileTransfer(dialog.host,dialog.session,"chat/"+dialog.handle(id),"");
                    t.name=name;t.size=c.getLong(1);
                    if(!thread.equals(id))return;
                    parts.put(t.id,new Part(uri,t));count++;
                    dialog.js("pickedFile("+JSONObject.quote(id)+","+Main.obj("id",t.id,"name",name,"bytes",t.size,"local",true)+")");
                }catch(Exception e){dialog.js("warn('文件信息读取失败，请先保存到手机')");}
            }
        });
    }
    void remove(String key){parts.remove(key);}
    void upload(JSONObject q)throws Exception{
        JSONArray ids=q.optJSONArray("fileIDs");if(ids==null)return;
        if(ids.length()>8||!thread.equals(q.getString("thread")))throw new HostClient.Rejected("请重新添加附件");
        cancelled=false;
        for(int i=0;i<ids.length();i++){
            Part part=parts.get(ids.getString(i));
            if(part==null||!part.transfer.belongs(dialog.session,"chat/"+dialog.handle(q.getString("thread"))))
                throw new HostClient.Rejected("会话已变化，请重新添加附件");
            if(!part.transfer.saved){
                final int index=i+1;
                part.transfer.upload(dialog.app.getContentResolver(),part.uri,(done,total)->{
                    if(cancelled||!dialog.active())throw new IOException("上传已取消");
                    dialog.js("uploadProgress("+index+","+ids.length()+","+(total==0?100:(int)(100.0*done/total))+")");
                });
            }
        }
        if(cancelled||!dialog.active())throw new HostClient.Rejected("已取消上传");
    }
}
