package cn.sharkode.mobile;

import android.content.Context;
import com.vivo.push.sdk.OpenClientPushMessageReceiver;
import com.vivo.push.model.UPSNotificationMessage;

// skipType=1 launches the normal consent/login entry. Never execute a push payload.
public final class VivoReceiver extends OpenClientPushMessageReceiver {
    @Override public void onNotificationMessageClicked(Context context, UPSNotificationMessage message){}
}
