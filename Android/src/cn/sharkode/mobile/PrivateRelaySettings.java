package cn.sharkode.mobile;

import android.content.Intent;
import android.text.InputType;
import android.widget.*;
import org.json.*;
import java.util.Locale;

final class PrivateRelaySettings {
    private final Main app;
    private final HostClient host;
    private final String device;
    private int revision;
    private StationSheet sheet;
    private boolean busy;
    private String code;
    private PrivateRelaySettings(Main app,String code){
        this.app=app;this.code=code;host=app.host;device=host.deviceId();
    }
    static void show(Main app,String code){
        if(app.host.deviceId().isEmpty()){app.temporaryNote("请先绑定电脑");return;}
        new PrivateRelaySettings(app,code).request("list");
    }
    static void scan(Main app){
        if(app.checkSelfPermission(android.Manifest.permission.CAMERA)==0)
            app.startActivityForResult(new Intent(app,PairScanner.class).putExtra("relay",true),85);
        else app.requestPermissions(new String[]{android.Manifest.permission.CAMERA},85);
    }
    private boolean current(){
        return !app.isDestroyed()&&!app.isFinishing()&&app.host==host&&device.equals(host.deviceId());
    }
    private void request(String op,Object... fields){
        if(busy||!current())return;
        busy=true;
        app.network.execute(()->{
            try{
                JSONObject reply=host.relayConfig(op,Main.obj(fields).put("revision",revision));
                JSONObject state=reply.getJSONObject("settings");
                app.main.post(()->{
                    busy=false;
                    if(!current())return;

                    host.privateRoute=state.optString("selected").isEmpty()?"off":
                        state.optString("mode")+(state.optBoolean("official")?"+official":"");
                    if(!op.equals("list")){code="";app.refreshDirectAddress();}
                    if(sheet==null||sheet.isShowing())render(state,reply.optInt("limit"));
                });
            }catch(Exception e){
                app.main.post(()->{
                    busy=false;
                    if(current())app.temporaryNote(op.equals("claim")?"绑定失败，请检查绑定码是否过期或重新打开设置":"无法更新私有中转，请重新打开设置");
                });
            }
        });
    }
    private void select(String id,String mode,boolean official){
        request("select","id",id,"mode",mode,"official",official);
    }
    private void render(JSONObject s,int limit){
        revision=s.optInt("revision");
        if(sheet==null)sheet=new StationSheet(app,"私有中转");
        else sheet.body.removeAllViews();
        String id=s.optString("selected"),mode=s.optString("mode");
        boolean fallback=s.optBoolean("official");
        JSONArray nodes=s.optJSONArray("nodes");
        int count=nodes==null?0:nodes.length();
        TextView quota=app.text(limit==0?"当前账号暂不可使用私有中转":"已绑定 "+count+" 台 · 每个账号最多 "+limit+" 台",14);
        quota.setPadding(app.dp(16),app.dp(8),app.dp(16),app.dp(8));
        sheet.body.addView(quota);
        boolean selectedAvailable=false;
        LinearLayout list=sheet.group();
        sheet.action(list,(id.isEmpty()?"✓  ":"")+"不使用私有节点",0xff171719,()->select("","auto",false));
        for(int i=0;nodes!=null&&i<nodes.length();i++){
            JSONObject n=nodes.optJSONObject(i);
            String key=n.optString("id"),name=n.optString("name"),ip=n.optString("address");
            boolean enabled=i<limit;
            if(enabled&&key.equals(id))selectedAvailable=true;
            LinearLayout row=new LinearLayout(app);
            row.setOrientation(LinearLayout.HORIZONTAL);
            sheet.divide(list);
            list.addView(row,-1,-2);
            TextView item=sheet.action(row,(id.equals(key)?"✓  ":"")+name+(enabled?"":" · 不可用"),0xff171719,()->{
                if(enabled&&!key.equals(id))select(key,mode,fallback);
            });
            item.setLayoutParams(new LinearLayout.LayoutParams(0,app.dp(52),1));
            item.setSingleLine(true);item.setEllipsize(android.text.TextUtils.TruncateAt.END);
            item.setEnabled(enabled);
            LinearLayout actions=app.column();
            row.addView(actions,app.dp(76),-2);
            TextView remove=sheet.action(actions,"移除",0xffd63331,()->StationSheet.confirm(app,"移除节点？",name+" · "+ip+" 将从此账号的所有设备移除。","移除",true,
                ()->request("remove","id",key),()->{}));
            remove.setLayoutParams(new LinearLayout.LayoutParams(app.dp(76),app.dp(52)));
        }
        if(selectedAvailable){
            LinearLayout modes=sheet.group();
            String[] titles={"优先直连","优先私有中转","仅私有中转"};
            int i=0;
            for(String key:new String[]{"auto","first","only"})
                sheet.action(modes,(mode.equals(key)?"✓  ":"")+titles[i++],0xff171719,()->{if(!key.equals(mode))select(id,key,fallback);});
            if(!mode.equals("only"))sheet.action(modes,"允许官方中转兜底    "+(fallback?"开":"关"),0xff007aff,()->select(id,mode,!fallback));
        }
        if(nodes!=null&&nodes.length()<limit){
            LinearLayout setup=sheet.group();
            sheet.action(setup,"1 · 复制服务器安装命令",0xff007aff,()->{
                app.getSystemService(android.content.ClipboardManager.class).setPrimaryClip(
                    android.content.ClipData.newPlainText("Sharkode","curl -fsSL https://gateway.example.invalid/relay.sh | sh"));
                app.temporaryNote("已复制，请在服务器终端粘贴并回车");
            });
            TextView guide=app.text("用 root 在公网 Linux 服务器运行。程序会按需安装 Docker。云防火墙请放行 TCP 和 UDP 3478、UDP 49160–49260。",13);
            guide.setPadding(app.dp(16),0,app.dp(16),app.dp(14));
            setup.addView(guide);
            LinearLayout add=sheet.group();
            EditText alias=app.field(add,"节点名称（选填）",InputType.TYPE_CLASS_TEXT);
            EditText entry=app.field(add,"5 分钟有效的绑定码",InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
            entry.setText(code);
            sheet.action(add,"2 · 扫描节点二维码",0xff007aff,()->{sheet.dismiss();scan(app);});
            sheet.action(add,"绑定我的节点",0xff007aff,()->{
                String value=entry.getText().toString().trim().toLowerCase(Locale.ROOT);
                if(!value.matches("[0-9a-f]{24}")){entry.setError("请输入 24 位绑定码");return;}
                request("claim","name",alias.getText().toString().trim(),"code",value);
            });
        }
        TextView help=app.text("仅绑定自己管理的节点。设置在账号内同步，节点流量由你承担。官方兜底仍受账号权限限制。",13);
        help.setPadding(app.dp(16),app.dp(10),app.dp(16),app.dp(12));
        sheet.body.addView(help);if(!sheet.isShowing())sheet.show();
    }
}
