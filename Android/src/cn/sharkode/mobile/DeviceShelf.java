package cn.sharkode.mobile;


import org.json.*;
import android.widget.*;
import android.view.View;

/** Stored inside the existing account's encrypted session. Tokens belong only to the account. */
final class DeviceShelf {
    private JSONArray devices=new JSONArray();
    void restore(JSONObject session){
        JSONArray saved=session.optJSONArray("computers");
        devices=saved==null?new JSONArray():saved;
        remember(session);
    }
    void remember(JSONObject session){
        String id=session.optString("device");
        if(id.isEmpty())return;
        try{
            JSONObject item=new JSONObject();
            for(String key:new String[]{"device","secret","computer","target","windowsHost","windowName","directAddress","directPort"})
                if(session.has(key))item.put(key,session.get(key));
            for(int i=0;i<devices.length();i++){
                if(id.equals(devices.getJSONObject(i).optString("device"))){item.put("alias",devices.getJSONObject(i).optString("alias"));devices.put(i,item);return;}
            }
            devices.put(item);
        }catch(JSONException ex){throw new IllegalStateException(ex);}
    }
    JSONArray all(){return devices;}
    String displayName(String id,String fallback){
        for(int i=0;i<devices.length();i++){
            JSONObject d=devices.optJSONObject(i);
            if(id.equals(d.optString("device"))&&!d.optString("alias").isEmpty())return d.optString("alias");
        }
        return fallback;
    }
    private void rename(Main app,String id,String name){
        StationSheet edit=new StationSheet(app,"本机备注");
        EditText field=app.field(edit.body,"留空恢复电脑名称",android.text.InputType.TYPE_CLASS_TEXT);
        field.setSingleLine();field.setText(name);field.selectAll();
        edit.commit("保存",()->{
            for(int i=0;i<devices.length();i++){
                JSONObject d=devices.optJSONObject(i);
                if(!id.equals(d.optString("device")))continue;
                try{
                    d.put("alias",field.getText().toString().trim());
                    if(!app.save())return;
                    if(app.host.deviceId().equals(id))app.selectedComputer.setText(displayName(id,app.computer));
                    show(app);
                }catch(JSONException e){app.temporaryNote("备注保存失败");}
                break;
            }
        });
        edit.show();
    }
    void directory(Main app,StationSheet sheet){
        HostClient owner=app.host;
        String token=owner.voiceToken();
        if(token.isEmpty())return;
        JSONObject names=new JSONObject();
        java.util.Set<String> local=new java.util.HashSet<>();
        for(int i=0;i<devices.length();i++){
            JSONObject d=devices.optJSONObject(i);
            String id=d.optString("device").toLowerCase(java.util.Locale.ROOT),name=d.optString("computer");
            local.add(id);
            if(names.length()<128 && !name.isEmpty() && name.length()<=96 && !name.equals("连接电脑")&&!name.equals("已绑定电脑")&&!name.matches("(?s).*\\p{Cntrl}.*")){
                try{names.put(id,name);}catch(JSONException ignored){}
            }
        }
        LinearLayout pending=sheet.group();pending.setVisibility(View.GONE);
        app.network.execute(()->{
            JSONArray list=null;
            try{list=owner.post("commerce/devices",Main.obj("names",names)).getJSONArray("devices");}catch(Exception ignored){}
            final JSONArray result=list;
            app.main.post(()->{
                if(app.isDestroyed()||!sheet.isShowing()||app.host!=owner||!token.equals(owner.voiceToken()))return;
                if(result==null){
                    pending.setVisibility(View.VISIBLE);
                    sheet.action(pending,"设备同步失败，点此重试",0xff626265,()->{sheet.dismiss();show(app);});return;
                }
                for(int i=0;i<result.length();i++){
                    JSONObject d=result.optJSONObject(i);if(d==null)continue;
                    String id=d.optString("id");if(id.length()!=36||local.contains(id))continue;
                    String name=d.optString("name");
                    pending.setVisibility(View.VISIBLE);
                    app.rowIcon(sheet.action(pending,name.isEmpty()?"电脑 · "+id.substring(32):name,0xff171719,()->{
                        sheet.dismiss();
                        if(app.host==owner && token.equals(owner.voiceToken()))app.connectAccountDevice(id,name);
                    }),"laptop",0xff171719);
                }
            });
        });
    }
    void show(Main app){
        if(devices.length()==0){app.pair();return;}
        StationSheet sheet=new StationSheet(app,"切换电脑");
        sheet.hideHeader();
        sheet.body.setPadding(0,app.dp(24),0,app.dp(22));
        LinearLayout computers=sheet.group();
        for(int i=0;i<devices.length();i++){
            final int index=i;
            JSONObject item=devices.optJSONObject(i);
            String id=item.optString("device"),name=displayName(id,item.optString("computer","电脑"));
            boolean active=app.host.deviceId().equals(id);
            if(i>0)sheet.divide(computers);
            LinearLayout line=app.row(computers);
            line.setPadding(app.dp(16),app.dp(12),app.dp(14),app.dp(12));
            LinearLayout labels=app.column();
            line.addView(labels,new LinearLayout.LayoutParams(0,-2,1));
            TextView row=app.text(name,16);row.setGravity(android.view.Gravity.START);
            row.setSingleLine();row.setEllipsize(android.text.TextUtils.TruncateAt.END);
            labels.addView(row,-1,-2);
            LinearLayout info=app.row(labels);info.setPadding(0,app.dp(5),0,0);
            boolean online=active&&!app.frame.isEmpty();
            View dot=new View(app);dot.setBackground(app.rounded(online?0xff43aa53:0xffa9a9aa,4));info.addView(dot,app.dp(7),app.dp(7));
            TextView status=app.text(online?"在线":"已绑定",13);status.setTextColor(0xff747478);
            status.setPadding(app.dp(6),0,app.dp(8),0);info.addView(status);
            if(active){
                TextView tag=app.text("当前",12);tag.setTextColor(0xff555559);
                tag.setBackground(app.rounded(0x12666670,10));tag.setPadding(app.dp(7),0,app.dp(7),0);info.addView(tag);
            }
            labels.setBackground(StationSheet.chip(app,0,10));
            labels.setOnClickListener(v->{sheet.dismiss();if(active){if(!app.watching())app.list();else if(app.frame.isEmpty())app.start();}else select(app,index);});
            LinearLayout pill=app.row(line);
            android.graphics.drawable.GradientDrawable outline=new android.graphics.drawable.GradientDrawable();
            outline.setCornerRadius(app.dp(24));outline.setStroke(app.dp(1),0x24636368);pill.setBackground(outline);
            app.iconButton(pill,"edit_device","备注 "+name,()->{sheet.dismiss();rename(app,id,name);});
            View stroke=new View(app);stroke.setBackgroundColor(0x24595960);pill.addView(stroke,1,app.dp(16));
            View remove=app.iconButton(pill,"trash","解除绑定 "+name,()->{
                sheet.dismiss();
                StationSheet.confirm(app,"解除与「"+name+"」的绑定？","此账号将无法再连接这台电脑。再次使用时，请重新扫码绑定。","解除绑定",true,()->unlink(app,id),null);
            });
            ((ImageButton)remove).setColorFilter(0xffd63331);
        }
        directory(app,sheet);
        LinearLayout pairing=sheet.group();
        app.rowIcon(sheet.action(pairing,"扫描二维码",0xff171719,()->{sheet.dismiss();app.scanPair();}),"scan",0xff171719);
        app.rowIcon(sheet.action(pairing,"粘贴配对链接",0xff171719,()->{sheet.dismiss();app.manualPair();}),"laptop",0xff171719);
        TextView site=sheet.action(sheet.group(),"先在电脑安装 Sharkode\ngateway.example.invalid",0xff252527,()->{
            android.content.Intent send=new android.content.Intent(android.content.Intent.ACTION_SEND)
                .setType("text/plain").putExtra(android.content.Intent.EXTRA_TEXT,"https://gateway.example.invalid");
            app.startActivity(android.content.Intent.createChooser(send,"分享电脑端下载地址"));
        });
        site.setTextSize(14);app.rowIcon(site,"monitor",0xff626265);
        android.graphics.drawable.Drawable share=app.getDrawable(app.drawableId("share_device"));
        site.setCompoundDrawablesRelativeWithIntrinsicBounds(site.getCompoundDrawablesRelative()[0],null,share,null);
        sheet.show();
    }
    private boolean unlinking;
    private void unlink(Main app,String id){
        if(unlinking)return;
        unlinking=true;
        HostClient owner=app.host;
        app.note("正在解除绑定…");
        app.network.execute(()->{
            boolean success=false;
            try{owner.post("commerce/unlink",Main.obj("Device",id));success=true;}catch(Exception ignored){}
            final boolean done=success;
            app.main.post(()->{
                unlinking=false;
                if(app.isDestroyed()||!owner.voiceToken().equals(app.host.voiceToken()))return;
                if(done)forget(app,id);
                else app.note("未能确认解绑，已保留设备。请检查网络和登录状态后重试。");
            });
        });
    }
    private void forget(Main app,String id){
        try{
            JSONArray keep=new JSONArray();
            for(int i=0;i<devices.length();i++){
                JSONObject item=devices.getJSONObject(i);
                if(!id.equals(item.getString("device")))keep.put(item);
            }
            boolean current=id.equals(app.host.deviceId());
            HostClient next=app.host;
            JSONObject state;
            if(current){
                next=new HostClient();
                JSONObject replacement=keep.length()==0?new JSONObject():new JSONObject(keep.getJSONObject(0).toString());
                next.restore(replacement.put("token",app.host.voiceToken()));
                state=next.session(app.email,replacement.optString("computer","连接电脑"),replacement.optString("target","desktop"))
                    .put("windowsHost",replacement.optBoolean("windowsHost")).put("windowName",replacement.optString("windowName"));
            }else state=next.session(app.email,app.computer,app.target).put("windowsHost",app.windowsHost).put("windowName",app.targetName());
            Session.save(app,state.put("computers",keep));
            devices=keep;
            TaskAlerts.track(app,id,false);
            if(!current){app.note("已解除绑定");return;}
            app.wave.clear();app.voiceDock.cancelRecording();app.releaseCommand();
            app.video.execute(app.direct::close);
            app.host=next;app.computer=state.optString("computer");app.target=state.optString("target");
            app.lastWindowName=state.optString("windowName");app.windowsHost=state.optBoolean("windowsHost");
            app.paired=keep.length()>0;app.keyboard=false;app.inputEnabled=false;
            app.windows=new JSONArray();app.frame="";app.instance="";app.layout();
        }catch(Exception e){app.note("未能更新本机设备列表，请重试");}
    }
    private void select(Main app,int index){
            JSONObject item=devices.optJSONObject(index);
            try{
                JSONObject previous=app.host.session(app.email,app.computer,app.target);
                if(previous.optString("device").equals(item.getString("device")))return;
                JSONObject session=new JSONObject(item.toString()).put("token",previous.getString("token"));
                HostClient selected=new HostClient();selected.restore(session);app.host=selected;
                app.computer=item.optString("computer","电脑");app.target=item.optString("target","desktop");
                app.lastWindowName=item.optString("windowName");app.windowsHost=item.optBoolean("windowsHost");
                app.windows=new JSONArray();app.frame="";app.instance="";
                app.video.execute(app.direct::close);
                app.save();app.wave.connected();
            }catch(Exception ex){app.note("无法读取这台电脑的绑定信息");}

    }
}
