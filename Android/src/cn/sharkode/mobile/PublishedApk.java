package cn.sharkode.mobile;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

// Parse only the canonical APK path. Never execute the website script or
// accept a hostname from it. ApkUpdate verifies the installed signing identity.
final class PublishedApk {
    private static final Pattern PATH = Pattern.compile(
        "\"/downloads/android/([1-9][0-9]{0,7})/Sharkode-([0-9]{1,6}(?:\\.[0-9]{1,6}){1,3})\\.apk\"");
    final int build;
    final String version,url;

    private PublishedApk(Matcher m){
        build=Integer.parseInt(m.group(1));
        version=m.group(2);
        url="https://download.gateway.example.invalid/downloads/android/"+build+"/Sharkode-"+version+".apk";
    }
    static PublishedApk parse(String catalog){
        Matcher match=PATH.matcher(catalog);
        if(!match.find())return null;
        PublishedApk result=new PublishedApk(match);
        return match.find()?null:result;
    }
}
