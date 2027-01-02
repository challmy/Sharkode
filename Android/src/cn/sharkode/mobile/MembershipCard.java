package cn.sharkode.mobile;

import android.animation.ValueAnimator;
import java.util.Locale;
import android.graphics.*;
import android.os.SystemClock;
import android.view.*;
import android.widget.*;
import java.util.Date;
import org.json.JSONObject;
import org.json.JSONArray;

final class MembershipCard extends FrameLayout {
    private final Main app;
    private final NowPay nowPay;
    private final Paint paint=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final LinearLayout details;
    private final TextView state, pro;
    private LinearLayout offers, lifetimeOffer, plans;
    private TextView help,orderStatus;
    private long deadline;
    private final Runnable countdown=new Runnable(){
        public void run(){
            if(deadline==0||!isAttachedToWindow())return;
            long left=deadline-System.currentTimeMillis()/1000;
            if(left<=0){
                lifetimeOffer.removeAllViews();deadline=0;
                if(app.refreshMembership!=null)app.refreshMembership.run();
                return;
            }
            TextView clock=(TextView)lifetimeOffer.getChildAt(1);
            clock.setText(String.format(Locale.ROOT,"活动剩余 %d 天 %02d:%02d:%02d",left/86400,left/3600%24,left/60%60,left%60));
            postDelayed(this,1000);
        }
    };
    private boolean permanent;
    private final Paint edge=new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Matrix spin=new Matrix();
    private final RectF outline=new RectF();
    private SweepGradient border;
    private LinearGradient fallback;
    private Bitmap finish,facets;
    private final Rect sourceRect=new Rect();
    private final RectF destination=new RectF();
    private int artRequest;
    private boolean diamondArt;
    private LinearLayout contact;
    private int request;
    private float startX,startY,tiltX,tiltY;
    private final boolean motion=ValueAnimator.areAnimatorsEnabled();

    static void open(Main app){
        StationSheet dialog=new StationSheet(app,"Pro 会员");
        dialog.done.setVisibility(View.GONE);
        MembershipCard card=new MembershipCard(app);
        dialog.body.setClipChildren(false);dialog.body.setClipToPadding(false);
        LinearLayout.LayoutParams cardSpace=new LinearLayout.LayoutParams(-1,-2);
        cardSpace.setMargins(app.dp(5),app.dp(4),app.dp(5),app.dp(18));
        dialog.body.addView(card,cardSpace);
        card.setElevation(app.dp(4));
        card.contact=app.column();
        card.contact.setGravity(Gravity.CENTER_HORIZONTAL);card.contact.setVisibility(GONE);
        LinearLayout.LayoutParams gap=new LinearLayout.LayoutParams(-1,-2);gap.setMargins(0,0,0,app.dp(14));
        dialog.body.addView(card.contact,gap);
        card.offers=app.column();
        dialog.body.addView(card.offers);
        card.offers.setVisibility(GONE);
        card.lifetimeOffer=app.column();
        card.orderStatus=app.text("",14);
        card.orderStatus.setPadding(app.dp(14),app.dp(12),app.dp(14),app.dp(12));
        card.orderStatus.setBackground(StationSheet.chip(app,0x14007aff,14));
        card.orderStatus.setTextColor(0xff154f87);
        card.orderStatus.setVisibility(GONE);
        card.offers.addView(card.orderStatus);
        card.offers.addView(card.lifetimeOffer);
        LinearLayout plans=card.plans=dialog.group();
        dialog.body.removeView(plans);
        card.offers.addView(plans);
        TextView help=card.help=app.text("",14);
        help.setGravity(Gravity.START);help.setTextColor(0xff626264);help.setLineSpacing(app.dp(4),1);
        help.setGravity(Gravity.CENTER);help.setTextSize(12);help.setPadding(app.dp(6),app.dp(3),app.dp(6),0);card.offers.addView(help);
        dialog.body.setPadding(0,app.dp(12),0,app.dp(18));
        TextView refresh=app.button(dialog.body,"刷新会员状态",()->{if(app.checkout!=null)app.checkout.resume();load(app,dialog,card);});
        refresh.setLayoutParams(new LinearLayout.LayoutParams(-1,app.dp(50)));
        refresh.setBackground(StationSheet.chip(app,Color.TRANSPARENT,18));refresh.setTextColor(0xff2263ac);refresh.setTextSize(14);
        dialog.action(dialog.group(),"QQ 即时客服    "+PrivacyEntry.QQ,0xff171719,()->PrivacyEntry.support(app));
        Runnable reload=()->{if(dialog.isShowing())load(app,dialog,card);};
        app.refreshMembership=reload;
        if(app.checkout==null||!app.checkout.current())app.checkout=new AlipayCheckout(app);
        AlipayCheckout checkout=app.checkout;
        Runnable updateOrder=()->{
            if(!checkout.current())return;
            String status=checkout.statusText();
            card.orderStatus.setText(status);
            card.orderStatus.setVisibility(status.isEmpty()?GONE:VISIBLE);
        };
        checkout.onChange=updateOrder;
        card.orderStatus.setOnClickListener(v->checkout.resume());
        updateOrder.run();
        checkout.resume();
        dialog.setOnDismissListener(v->{if(checkout.onChange==updateOrder)checkout.onChange=null;card.request++;if(app.refreshMembership==reload)app.refreshMembership=null;});
        dialog.show();
        load(app,dialog,card);
    }
    private static void plan(Main app,LinearLayout group,String name,String cost,String duration){
        if(group.getChildCount()>0){
            View line=new View(app);line.setBackgroundColor(0x17000000);group.addView(line,-1,1);
        }
        LinearLayout row=app.row(group);row.setMinimumHeight(app.dp(60));row.setPadding(app.dp(16),0,app.dp(16),0);
        row.addView(app.text(name,16));app.fill(row);
        TextView value=app.text(cost,18);value.setTypeface(Typeface.DEFAULT_BOLD);row.addView(value);
        TextView period=app.text("  /  "+duration,12);period.setTextColor(0xff686869);row.addView(period);
    }
    @Override protected void onDetachedFromWindow(){
        removeCallbacks(countdown);
        nowPay.pending(false);
        artRequest++;
        super.onDetachedFromWindow();
    }
    private void hosted(JSONObject status){
        JSONObject result=status.optJSONObject("NowResult");
        if(result==null){help.setText(NowPay.production(app)?"暂时无法核验支付宝权益，请稍后刷新。":"预览版本不提供付款。");return;}
        JSONObject options=result.optJSONObject("Options");
        String pending=result.optString("Pending");
        if(!pending.isEmpty()){
            plans.setVisibility(GONE);
            LinearLayout block=section();
            boolean life=NowPay.LIFE.equals(pending);
            TextView title=app.text((life?"永久 Pro":"Pro 时长包")+" · 待确认",17);
            title.setTypeface(Typeface.DEFAULT_BOLD);block.addView(title);
            JSONArray choices=options==null?null:options.optJSONArray(pending);
            String token=result.optString("Resume");
            if((life||NowPay.TERM.equals(pending))&&choices!=null&&choices.length()>0&&!token.isEmpty()){
                StringBuilder prices=new StringBuilder();
                for(int i=0;i<choices.length();i++){
                    JSONObject option=choices.optJSONObject(i);
                    if(option==null)continue;
                    String period=option.optString("duration_period");
                    String name=life?"买断":"MONTH".equals(period)?"月卡":"QUARTER".equals(period)?"季卡":"YEAR".equals(period)?"年卡":"";
                    if(prices.length()>0)prices.append("   ");
                    prices.append(name).append(" ¥").append(option.optString("price").replaceFirst("[.]00$",""));
                }
                TextView caption=app.text(prices.toString(),14);
                caption.setTextColor(0xff536478);caption.setPadding(0,app.dp(8),0,0);block.addView(caption);
                payButton(block,"继续去支付宝付款",()->nowPay.resumePayment(pending,choices,token));
                help.setText("仅在未付款时继续。已扣款或支付处理中，请刷新会员状态，勿重复付款。");
            }else help.setText("暂时无法确认是否可继续付款，请刷新会员状态。已扣款请勿重复付款。");
            return;
        }
        if(options==null||options.length()==0){
            help.setText(ProBenefits.active(status)?"会员已生效。有效期内无需重复购买。":"暂无可售档位。已付款可稍后刷新会员状态。");return;
        }
        plans.setVisibility(GONE);
        JSONArray terms=options.optJSONArray(NowPay.TERM),life=options.optJSONArray(NowPay.LIFE);
        if(terms!=null&&terms.length()>0){
            LinearLayout block=section();
            boolean vertical=getResources().getConfiguration().fontScale>1.3f||getResources().getConfiguration().screenWidthDp<340;
            LinearLayout grid=app.row(block);
            if(vertical)grid.setOrientation(LinearLayout.VERTICAL);
            for(String term:new String[]{"MONTH","QUARTER","YEAR"}){
                for(int i=0;i<terms.length();i++){
                    JSONObject row=terms.optJSONObject(i);
                    if(row==null||!term.equals(row.optString("duration_period")))continue;
                    if(grid.getChildCount()>0){
                        View divider=new View(app);divider.setBackgroundColor(0xffe5e7eb);
                        grid.addView(divider,vertical?-1:1,vertical?1:app.dp(40));
                    }
                    LinearLayout cell=app.column();cell.setGravity(Gravity.CENTER);
                    if(vertical)cell.setOrientation(LinearLayout.HORIZONTAL);
                    grid.addView(cell,vertical?new LinearLayout.LayoutParams(-1,-2):new LinearLayout.LayoutParams(0,-2,1));
                    cell.setPadding(0,app.dp(7),0,app.dp(8));
                    TextView title=app.text(term.equals("MONTH")?"月卡":term.equals("YEAR")?"年卡":"季卡",14);
                    title.setTextColor(0xff565e6c);cell.addView(title);
                    if(vertical)app.fill(cell);
                    TextView amount=price(row);cell.addView(amount);
                }
            }
            payButton(block,"支付宝选择时长",()->nowPay.confirm(NowPay.TERM,terms));
        }
        if(life!=null&&life.length()==1&&life.optJSONObject(0)!=null){
            LinearLayout row=section();row.setOrientation(LinearLayout.HORIZONTAL);row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(app.dp(17),app.dp(14),app.dp(15),app.dp(14));
            LinearLayout caption=app.column();row.addView(caption,new LinearLayout.LayoutParams(0,-2,1));
            TextView title=app.text("永久 Pro",17);title.setTypeface(Typeface.DEFAULT_BOLD);title.setGravity(Gravity.START);caption.addView(title);
            TextView sub=app.text("支付宝买断",13);sub.setGravity(Gravity.START);sub.setTextColor(0xff536478);sub.setPadding(0,app.dp(4),0,0);caption.addView(sub);
            row.addView(price(life.optJSONObject(0)));
            TextView arrow=app.text("  ›",24);arrow.setTextColor(0xff8791a1);row.addView(arrow);
            row.setBackground(StationSheet.chip(app,0xfff6faff,18));
            row.setOnClickListener(v->nowPay.confirm(NowPay.LIFE,life));
        }
        help.setText("由支付宝提供收款服务，购买后不自动续费");
    }
    private void payButton(LinearLayout block,String text,Runnable action){
        TextView button=app.button(block,text,action);
        LinearLayout.LayoutParams params=new LinearLayout.LayoutParams(-1,app.dp(46));
        params.topMargin=app.dp(9);button.setLayoutParams(params);
        button.setTextColor(Color.WHITE);button.setTypeface(Typeface.DEFAULT_BOLD);
        button.setBackground(StationSheet.chip(app,0xff1263da,15));
    }
    private LinearLayout section(){
        LinearLayout block=app.column();block.setBackground(app.rounded(0xfaffffff,18));
        block.setPadding(app.dp(12),app.dp(10),app.dp(12),app.dp(12));
        LinearLayout.LayoutParams params=new LinearLayout.LayoutParams(-1,-2);
        params.bottomMargin=app.dp(12);lifetimeOffer.addView(block,params);
        return block;
    }
    private TextView price(JSONObject row){
        String value=row.optString("price");
        if(value.endsWith(".00"))value=value.substring(0,value.length()-3);
        TextView amount=app.text("¥"+value,23);
        amount.setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL));
        amount.setTextColor(0xff111d30);
        return amount;
    }
    private void offer(JSONObject status){
        removeCallbacks(countdown);deadline=0;
        lifetimeOffer.removeAllViews();
        plans.removeAllViews();plans.setVisibility(VISIBLE);
        if(status.optBoolean("Lifetime"))return;
        if(status.optBoolean("NowPay")){hosted(status);return;}
        JSONObject prices=status.optJSONObject("CNYFen");
        if(prices==null){help.setText("价格暂不可用，请稍后刷新。");return;}
        String[] terms={"monthly","quarterly","yearly"},names={"月度会员","季度会员","年度会员"},periods={"每月","每 3 个月","每年"};
        // Android shows the announced rates while the mainland storefront finishes its transition.
        int[] previous={980,2680,8880}, announced={1800,4800,16800};
        for(int i=0;i<terms.length;i++){
            int amount=prices.optInt("org.example.communityapp.pro."+terms[i]);
            if(amount==previous[i]&&System.currentTimeMillis()<1797350400000L)amount=announced[i];
            if(amount>0)plan(app,plans,names[i],"¥"+java.math.BigDecimal.valueOf(amount,2).toPlainString(),periods[i]);
        }
        boolean ready="cn.sharkode.mobile".equals(app.getPackageName())&&status.optBoolean("AndroidPayReady");
        help.setText(ready?"月、季、年卡仅展示参考价格。支付宝仅支持一次买断。已有会员请使用开通时的同一邮箱登录。":"以上为参考价格。暂未开放支付宝付款。已有会员请使用开通时的同一邮箱登录。");
        String price,name;
        switch(status.optString("LifetimeProduct")){
            case "org.example.communityapp.pro.lifetime.launch":name="首发优惠";break;
            case "org.example.communityapp.pro.lifetime.returning":name="老用户专享";break;
            case "org.example.communityapp.pro.lifetime.annual":name="年卡用户专享";break;
            case "org.example.communityapp.pro.lifetime":name="一次买断";break;
            default:return;
        }
        int fen=prices.optInt(status.optString("LifetimeProduct"));
        if(fen<=0||fen%100!=0){help.setText("买断价格正在更新，请稍后刷新。");return;}
        price=Integer.toString(fen/100);
        deadline=status.optLong("LifetimeEnd");
        if(deadline>0&&deadline<=System.currentTimeMillis()/1000)return;
        plan(app,lifetimeOffer,"永久 Pro · "+name,"¥"+price,"一次");
        if(deadline>0){
            lifetimeOffer.addView(app.text("",13));
            countdown.run();
        }
        if(ready){
            if(app.checkout==null||!app.checkout.current())app.checkout=new AlipayCheckout(app);
            AlipayCheckout checkout=app.checkout;
            TextView pay=app.button(lifetimeOffer,"支付宝购买  ·  ¥"+price,()->checkout.confirm(status.optString("LifetimeProduct"),price));
            pay.setBackground(StationSheet.chip(app,0xff151515,25));pay.setTextColor(-1);
            pay.setMinimumHeight(app.dp(50));
        }
        TextView info=app.text("买断不会自动取消已有订阅，请在原订阅平台管理续费。",13);
        info.setGravity(Gravity.START);info.setPadding(app.dp(6),app.dp(6),app.dp(6),app.dp(14));lifetimeOffer.addView(info);
    }
    private static void load(Main app,StationSheet dialog,MembershipCard card){
        int ticket=++card.request;
        HostClient host=app.host;
        card.contact.setVisibility(GONE);card.contact.removeAllViews();card.contact.setPadding(0,0,0,0);card.contact.setBackground(null);
        card.removeCallbacks(card.countdown);
        card.deadline=0;
        if(card.details.getChildCount()==0)card.state.setText("正在读取权益");
        app.network.execute(()->{
            try{
                JSONObject data=NowPay.refresh(app,host,host.post("commerce/status",new JSONObject()));
                app.main.post(()->{if(dialog.isShowing()&&app.host==host&&ticket==card.request){
                    card.bind(data);
                    JSONObject now=data.optJSONObject("NowResult");
                    card.nowPay.pending(now!=null&&!now.optString("Pending").isEmpty());
                    String pending=data.optString("PendingAndroidOrder");
                    if(!pending.isEmpty()&&app.checkout!=null)app.checkout.recover(pending);
                }});
                loadContact(app,dialog,card,host,ticket,data);
            }catch(Exception ex){
                app.main.post(()->{
                    if(dialog.isShowing()&&app.host==host&&ticket==card.request)
                        card.state.setText("刷新失败，请稍后重试");
                });
            }
        });
    }
    private static Bitmap contactImage(byte[] bytes){
        if(bytes==null||bytes.length==0)return null;
        BitmapFactory.Options opts=new BitmapFactory.Options();
        opts.inJustDecodeBounds=true;
        BitmapFactory.decodeByteArray(bytes,0,bytes.length,opts);
        int side=Math.max(opts.outWidth,opts.outHeight);
        if(side<=0||side>2048)return null;
        opts.inJustDecodeBounds=false;
        opts.inSampleSize=1;
        while(side/opts.inSampleSize>1024)opts.inSampleSize*=2;
        try{return BitmapFactory.decodeByteArray(bytes,0,bytes.length,opts);}
        catch(OutOfMemoryError exhausted){return null;}
    }
    private static void loadContact(Main app,StationSheet dialog,MembershipCard card,HostClient host,int ticket,JSONObject data){
        try{
                boolean lifetime=data.optBoolean("Lifetime");
                if(ProBenefits.active(data)&&(lifetime?data.optBoolean("SupportAvailable",true):data.optBoolean("GroupAvailable"))){
                    String heading=lifetime?"专属客服":"Pro 会员群";
                    JSONObject info=host.post(lifetime?"commerce/permanent-contact":"commerce/member-group",new JSONObject());
                    String text=info.isNull("Text")?"":info.optString("Text","").trim();
                    byte[] bytes=info.isNull("Image")?null:android.util.Base64.decode(info.getString("Image"),0);
                    Bitmap image=contactImage(bytes);
                    app.main.post(()->{
                        if(!dialog.isShowing()||app.host!=host||ticket!=card.request||(text.isEmpty()&&image==null))return;
                        card.contact.setVisibility(VISIBLE);
                        card.contact.setPadding(app.dp(16),app.dp(14),app.dp(16),app.dp(14));
                        card.contact.setBackground(app.rounded(0xcaffffff,18));
                        TextView title=app.text(heading,17);title.setTypeface(Typeface.DEFAULT_BOLD);title.setPadding(0,0,0,app.dp(8));card.contact.addView(title);
                        if(!text.isEmpty()){TextView line=app.text(text,16);line.setTextIsSelectable(true);card.contact.addView(line);}
                        String value=info.optString("ContactValue","").trim();
                        if(!value.isEmpty())app.button(card.contact,"复制"+info.optString("ContactTitle",""),()->{
                            android.content.ClipboardManager clip=(android.content.ClipboardManager)app.getSystemService(android.content.Context.CLIPBOARD_SERVICE);
                            clip.setPrimaryClip(android.content.ClipData.newPlainText(heading,value));
                            app.note("已复制");
                        });
                        if(image!=null){ImageView code=new ImageView(app);code.setImageBitmap(image);code.setAdjustViewBounds(true);code.setMaxHeight(app.dp(280));code.setContentDescription(heading+"图片");card.contact.addView(code);}
                    });
                }
            }
            catch(Exception ex){
                app.main.post(()->{
                    if(dialog.isShowing()&&app.host==host&&ticket==card.request){card.contact.setVisibility(VISIBLE);card.contact.addView(app.text("联系方式暂未加载，请刷新重试。",14));}
                });
            }
    }
    MembershipCard(Main app){
        super(app);this.app=app;nowPay=new NowPay(app,this);setWillNotDraw(false);setBackground(app.rounded(0xff151516,17));setClipToOutline(true);
        paint.setFilterBitmap(true);
        edge.setStyle(Paint.Style.STROKE);edge.setStrokeWidth(Math.max(1,app.dp(1.2f)));
        int inset=app.dp(18);LinearLayout face=app.column();
        face.setBackground(new android.graphics.drawable.GradientDrawable(android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,new int[]{0x11000000,0x05000000,0x80000000}));face.setPadding(inset,inset,inset,inset);addView(face,new LayoutParams(-1,-1));
        LinearLayout logo=app.row(face);app.brand(logo,"wordmark.png",96,22);((ImageView)logo.getChildAt(0)).setColorFilter(-1);
        face.addView(new View(app),new LinearLayout.LayoutParams(1,0,1));
        details=app.column();face.addView(details);
        LinearLayout foot=app.row(face);state=label("正在读取权益",12);foot.addView(state);app.fill(foot);
        pro=label("Pro",22);pro.setTypeface(Typeface.create("serif",Typeface.BOLD_ITALIC));foot.addView(pro);
    }
    TextView label(String text,int size){TextView v=app.text(text,size);v.setTextColor(-1);v.setShadowLayer(2,0,1,0xee000000);v.setGravity(Gravity.START);return v;}
    private void bind(JSONObject s){
        details.removeAllViews();
        boolean active=s.optLong("Until")>System.currentTimeMillis()/1000;
        boolean quotas=s.optBoolean("QuotaEnforced",s.optBoolean("Enforced"));
        JSONObject limits=s.optJSONObject("Limits");
        permanent=active&&s.optBoolean("Lifetime");
        loadArt(permanent);
        pro.setTextColor(permanent?0xffc6e6ff:Color.WHITE);
        pro.setText(permanent?"Pro Lifetime":"Pro");
        offers.setVisibility(s.optBoolean("Lifetime")?GONE:VISIBLE);
        offer(s);shaders();invalidate();
        state.setText(active?"":"当前为免费版");
        if(permanent){
            LinearLayout plaque=new LinearLayout(app){
                private final Paint rim=new Paint(Paint.ANTI_ALIAS_FLAG);
                @Override protected void onSizeChanged(int w,int h,int oldW,int oldH){
                    super.onSizeChanged(w,h,oldW,oldH);
                    rim.setStyle(Paint.Style.STROKE);rim.setStrokeWidth(getResources().getDisplayMetrics().density*.75f);
                    rim.setShader(new LinearGradient(0,0,w,h,new int[]{0xffffffff,0x1fffffff,0xa3ffffff},null,Shader.TileMode.CLAMP));
                }
                @Override protected void dispatchDraw(Canvas canvas){
                    super.dispatchDraw(canvas);float x=rim.getStrokeWidth()/2;
                    canvas.drawRoundRect(x,x,getWidth()-x,getHeight()-x,app.dp(6),app.dp(6),rim);
                }
            };
            plaque.setGravity(Gravity.CENTER_VERTICAL);plaque.setBackground(app.rounded(0x73000000,6));
            plaque.setPadding(app.dp(10),app.dp(5),app.dp(10),app.dp(5));plaque.setElevation(app.dp(2));
            TextView n=label("N",11),o=label("o",8);
            for(TextView letter:new TextView[]{n,o}){letter.setTypeface(Typeface.create("serif",Typeface.BOLD_ITALIC));plaque.addView(letter);}
            o.setTranslationY(app.dp(1.5f));
            View separator=new View(app);separator.setBackgroundColor(0x7affffff);
            LinearLayout.LayoutParams divider=new LinearLayout.LayoutParams(Math.max(1,app.dp(.6f)),app.dp(11));
            divider.setMargins(app.dp(8),0,app.dp(8),0);plaque.addView(separator,divider);
            TextView serial=label(String.format(Locale.ROOT,"%06d",s.optLong("LifetimeNumber")),11);
            serial.setTypeface(Typeface.MONOSPACE,Typeface.BOLD);serial.setLetterSpacing(.18f);
            plaque.addView(serial);details.addView(plaque,-2,-2);
        }
        else if(active)details.addView(label("会员到期时间 · "+android.text.format.DateFormat.getDateFormat(app).format(new Date(s.optLong("Until")*1000)),12));
        if(active)((LinearLayout.LayoutParams)details.getChildAt(0).getLayoutParams()).bottomMargin=app.dp(9);
        if(limits!=null)benefits("每日发送  "+limit(quotas?limits.optInt("Daily"):-1),"绑定设备  "+limit(quotas?limits.optInt("Devices"):-1));
        benefits("AI 任务提醒  "+(ProBenefits.taskSummary(s)),"文件上传  "+(ProBenefits.uploadSummary(s)));
    }
    private String limit(int value){return value<0?"无限":String.valueOf(value);}
    private void benefits(String left,String right){
        LinearLayout row=app.row(details);row.setPadding(0,0,0,app.dp(8));
        row.addView(label(left,12),new LinearLayout.LayoutParams(0,-2,1));row.addView(label(right,12),new LinearLayout.LayoutParams(0,-2,1));
    }
    @Override protected void onMeasure(int widthSpec,int heightSpec){
        int width=MeasureSpec.getSize(widthSpec);
        super.onMeasure(widthSpec,MeasureSpec.makeMeasureSpec(Math.max(app.dp(202)+Math.round(Math.max(0,getResources().getConfiguration().fontScale-1)*app.dp(160)),Math.round(width/1.586f)),MeasureSpec.EXACTLY));
    }
    @Override protected void onSizeChanged(int w,int h,int oldW,int oldH){super.onSizeChanged(w,h,oldW,oldH);setCameraDistance(Math.max(app.dp(3200),Math.max(w,h)*6f*getResources().getDisplayMetrics().density));shaders();}
    private void shaders(){
        int w=getWidth(),h=getHeight();if(w<=0||h<=0)return;
        int accent=permanent?0xff87dfff:0xffffa16a;
        border=new SweepGradient(w*.5f,h*.5f,new int[]{0x00ffffff,accent,0xfff9ffff,accent,0x00ffffff,0x00ffffff},new float[]{0,.10f,.15f,.20f,.30f,1});
        fallback=new LinearGradient(0,0,w,h,new int[]{0xff111112,permanent?0xff527ca6:0xff888889,0xff232120,0xff111112},new float[]{0,.35f,.55f,1},Shader.TileMode.CLAMP);
        float inset=edge.getStrokeWidth()*.5f;outline.set(inset,inset,w-inset,h-inset);
    }
    private float time(){return motion?(SystemClock.uptimeMillis()%120000)*.001f:0;}
    @Override protected void onDraw(Canvas canvas){
        super.onDraw(canvas);
        if(finish==null){
            paint.setShader(fallback);canvas.drawRect(0,0,getWidth(),getHeight(),paint);paint.setShader(null);
            return;
        }
        destination.set(0,0,getWidth(),getHeight());
        canvas.drawBitmap(finish,null,destination,paint);
        if(permanent&&facets!=null){
            float pose=(time()+tiltX*2+tiltY+12)%12;
            int first=(int)pose;
            destination.set(getWidth()*544f/960,0,getWidth()*928f/960,getHeight()*320f/606);
            drawFacet(canvas,first,255);
            drawFacet(canvas,(first+1)%12,Math.round((pose-first)*255));
            paint.setAlpha(255);
        }
    }
    private void drawFacet(Canvas canvas,int frame,int alpha){
        int x=frame%4*384,y=frame/4*320;
        sourceRect.set(x,y,x+384,y+320);
        paint.setAlpha(alpha);canvas.drawBitmap(facets,sourceRect,destination,paint);
    }
    private Bitmap artwork(String name){
        try{return BitmapFactory.decodeResource(getResources(),app.drawableId(name));}
        catch(RuntimeException|OutOfMemoryError unavailable){return null;}
    }
    private void loadArt(boolean diamond){
        if(finish!=null&&diamond==diamondArt)return;
        diamondArt=diamond;
        int ticket=++artRequest;
        finish=facets=null;
        app.network.execute(()->{
            Bitmap base=artwork(diamond?"card_diamond":"card_chrome");
            Bitmap atlas=diamond&&motion&&base!=null?artwork("card_facets"):null;
            app.main.post(()->{
                if(ticket!=artRequest||!isAttachedToWindow())return;
                finish=base;facets=atlas;invalidate();
            });
        });
    }
    @Override protected void dispatchDraw(Canvas canvas){
        super.dispatchDraw(canvas);
        if(motion&&isShown()&&getWindowVisibility()==VISIBLE)postInvalidateOnAnimation();
        if(border==null)return;
        spin.setRotate(motion?time()*45:110,getWidth()*.5f,getHeight()*.5f);
        border.setLocalMatrix(spin);edge.setShader(border);
        canvas.drawRoundRect(outline,app.dp(17),app.dp(17),edge);
    }
    @Override public boolean onTouchEvent(MotionEvent e){
        if(!motion)return super.onTouchEvent(e);
        switch(e.getActionMasked()){
            case MotionEvent.ACTION_DOWN:startX=e.getRawX();startY=e.getRawY();animate().cancel();return true;
            case MotionEvent.ACTION_MOVE:
                tiltX=Math.max(-1,Math.min(1,(e.getRawX()-startX)/app.dp(80)));tiltY=Math.max(-1,Math.min(1,(e.getRawY()-startY)/app.dp(65)));
                float scale=1-.055f*Math.max(Math.abs(tiltX),Math.abs(tiltY));
                setScaleX(scale);setScaleY(scale);setRotationX(-9*tiltY);setRotationY(12*tiltX);invalidate();return true;
            case MotionEvent.ACTION_UP:case MotionEvent.ACTION_CANCEL:tiltX=tiltY=0;animate().scaleX(1).scaleY(1).rotationX(0).rotationY(0).setDuration(240).start();return true;
        }return true;
    }
}
