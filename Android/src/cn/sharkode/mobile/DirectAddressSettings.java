package cn.sharkode.mobile;

import android.text.InputType;
import android.widget.*;
import org.json.JSONObject;
import peer.Peer;
import java.util.concurrent.CompletableFuture;

/** A per-computer hint in the encrypted local device shelf. */
final class DirectAddressSettings {
    static final class Target {
        final String address;
        final int port;
        Target(String address,int port){this.address=address;this.port=port;}
    }
    static Target read(JSONObject state){
        String address=state.optString("directAddress");
        int port=state.optInt("directPort");
        return Peer.validDirectTarget(address,port)?new Target(address,port):null;
    }
    static void show(Main app){
        HostClient host=app.host;
        String id=host.deviceId();
        if(id.isEmpty()){app.temporaryNote("绑定电脑后可设置直连地址");return;}
        StationSheet sheet=new StationSheet(app,"高级直连设置");
        Target saved=host.directTarget;
        LinearLayout fields=sheet.group();
        TextView label=app.text("当前电脑 · "+app.selectedComputer.getText(),15);
        label.setPadding(app.dp(14),app.dp(14),app.dp(14),app.dp(6));
        fields.addView(label);
        EditText address=app.field(fields,"IPv4、IPv6 或 DDNS 域名",InputType.TYPE_CLASS_TEXT|InputType.TYPE_TEXT_VARIATION_URI);
        EditText port=app.field(fields,"UDP 端口（留空自动）",InputType.TYPE_CLASS_NUMBER);
        address.setSingleLine();port.setSingleLine();
        if(saved!=null){address.setText(saved.address);if(saved.port!=0)port.setText(String.valueOf(saved.port));}
        TextView result=app.text("",14);
        result.setPadding(app.dp(14),0,app.dp(14),app.dp(10));
        fields.addView(result);
        android.text.TextWatcher watcher=new android.text.TextWatcher(){
            public void beforeTextChanged(CharSequence s,int start,int count,int after){}
            public void onTextChanged(CharSequence s,int start,int before,int count){result.setText("");}
            public void afterTextChanged(android.text.Editable e){}
        };
        address.addTextChangedListener(watcher);port.addTextChangedListener(watcher);
        LinearLayout actions=sheet.group();
        TextView test=sheet.action(actions,"检查地址解析",0xff007aff,()->{});
        test.setOnClickListener(v->{
            Target hint=parse(address,port);
            if(hint==null)return;
            String raw=port.getText().toString();
            test.setEnabled(false);result.setText("正在检查…");
            CompletableFuture.supplyAsync(()->Peer.checkDirectTarget(hint.address,hint.port))
                .whenComplete((value,error)->app.main.post(()->{
                    test.setEnabled(true);
                    if(!hint.address.equals(address.getText().toString().trim())||!raw.equals(port.getText().toString()))return;
                    result.setText(error==null&&value!=null&&value.startsWith("IPv")?
                        "地址可用（"+value+"）。端口与电脑连通性将在连接时验证。":"未找到可用地址，请检查网络或域名。");
                }));
        });
        sheet.action(actions,"保存并应用",0xff007aff,()->{
            Target hint=parse(address,port);
            if(hint!=null)save(app,sheet,host,id,hint);
        });
        if(saved!=null)sheet.action(actions,"恢复自动发现",0xffd63331,()->save(app,sheet,host,id,null));
        TextView help=app.text("可选。端口留空时使用协商结果。手动映射时，请更新电脑端，将外部 UDP 端口转发至电脑 UDP 52918，并在此填写外部端口。不可用时仍会尝试其他线路。",13);
        help.setPadding(app.dp(18),0,app.dp(18),app.dp(22));
        sheet.body.addView(help);sheet.show();
    }
    private static Target parse(EditText address,EditText port){
        String name=address.getText().toString().trim(),number=port.getText().toString().trim();
        if(!Peer.validDirectTarget(name,0)){address.setError("请输入有效的 IP 或域名");return null;}
        if(number.isEmpty())return new Target(name,0);
        if(!number.matches("[0-9]{1,5}")||Integer.parseInt(number)<1||Integer.parseInt(number)>65535){
            port.setError("请输入 1–65535，或留空");return null;
        }
        return new Target(name,Integer.parseInt(number));
    }
    private static void save(Main app,StationSheet sheet,HostClient host,String id,Target target){
        if(app.host!=host||!host.deviceId().equals(id)){sheet.dismiss();return;}
        Target old=host.directTarget;
        host.directTarget=target;
        if(!app.save()){host.directTarget=old;app.save();return;}
        sheet.dismiss();app.refreshDirectAddress();
    }
}
