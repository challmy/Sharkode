#!/bin/bash
set -euo pipefail
variant=preview
cd "$(dirname "$0")/.."
B=${BUILD_TOOLS:-${ANDROID_HOME:?}/build-tools/35.0.0}
J=${ANDROID_JAR:-${ANDROID_HOME:?}/platforms/android-35/android.jar}
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
mkdir -p "$D"/{classes,dex,assets} build/android-preview
cp Android/assets/privacy.html Android/assets/*.agsl "$D/assets/"
cp ThirdParty/markdown-it/LICENSE "$D/assets/markdown-it-LICENSE"
{ echo '<script>'; cat ThirdParty/markdown-it/markdown-it.umd.min.js; echo; echo '</script>'; cat Assets.xcassets/ChatDither.dataset/scene.html Android/assets/canvas.html; } >"$D/assets/canvas.html"
cp Assets.xcassets/AgentIconsLicense.dataset/LICENSE.txt "$D/assets/AgentIcons-LICENSE.txt"
python3 - "$D/assets/canvas.html" <<'PYICON'
import base64,json,pathlib,sys
p=pathlib.Path(sys.argv[1])
icons={f.parent.name.split('-')[1].split('.')[0]:base64.b64encode(f.read_bytes()).decode() for f in pathlib.Path("Assets.xcassets").glob("Agent-*.imageset/icon.png")}
icons['all']=base64.b64encode(pathlib.Path('Web/media/fin.png').read_bytes()).decode()
import xml.etree.ElementTree as ET
fin=ET.parse("Android/res/drawable/brand_fin.xml").find(".//path").attrib["{http://schemas.android.com/apk/res/android}pathData"]
p.write_text(p.read_text().replace('/*ICONS*/{}',json.dumps(icons)).replace('__FIN_PATH__',fin))
PYICON

cp -L Web/media/wordmark.png "$D/assets/"
cp -RL Android/res "$D/res"
cp -L Assets.xcassets/Ocean.dataset/scene.html "$D/assets/ocean.html"
cp ThirdParty/DistortionWavesKit/LICENSE "$D/assets/DistortionWavesKit-LICENSE"
deps=build/android-deps
mkdir -p "$deps"
for artifact in com/google/zxing/core/3.5.3/core-3.5.3 com/squareup/okhttp3/okhttp/3.14.9/okhttp-3.14.9 com/squareup/okio/okio/1.17.2/okio-1.17.2; do
  jar="$deps/${artifact##*/}.jar"
  if [[ ! -f "$jar" ]]; then curl -fsSL "https://repo.maven.apache.org/maven2/$artifact.jar" -o "$D/dep.jar"; mv "$D/dep.jar" "$jar"; fi
done
sdk="$deps/alipay-15.8.43.aar"
if [[ ! -f "$sdk" ]]; then
  curl -fsSL https://repo.maven.apache.org/maven2/com/alipay/sdk/alipaysdk-android/15.8.43/alipaysdk-android-15.8.43.aar -o "$D/sdk.aar"
  mv "$D/sdk.aar" "$sdk"
fi
echo "03b04da937d7a44f9331ea1004fc2a396391967e468f143770e49a11242e3669  $sdk" | shasum -a256 -c -
unzip -q "$sdk" 'res/*' classes.jar AndroidManifest.xml -d "$D/alipay"
vivo="$deps/vivo-push-4.1.7.0.aar"
if [[ ! -s "$vivo" ]]; then
  curl -fsSL --retry 3 https://repo.maven.apache.org/maven2/com/umeng/umsdk/vivo-push/4.1.7.0/vivo-push-4.1.7.0.aar -o "$D/vivo.aar"
  mv "$D/vivo.aar" "$vivo"
fi
echo "7a759ab6a23bf38210eed73377098a5ce6419e3417ed4d9003b4b1d6ca08fb3a  $vivo" | shasum -a256 -c -
unzip -p "$vivo" 'libs/pushOpenClient*.jar' >"$D/vivo.jar"
python3 - "$D" "$variant" <<'PYSDK'
import sys, pathlib, xml.etree.ElementTree as ET
d=pathlib.Path(sys.argv[1])
ET.register_namespace("android","http://schemas.android.com/apk/res/android")
app=ET.parse("Android/AndroidManifest.xml")
sdk=ET.parse(d/"alipay/AndroidManifest.xml")
app.getroot().insert(0,sdk.find("queries"))
for node in sdk.find("application"): app.find("application").append(node)
app.write(d/"merged.xml",encoding="utf-8",xml_declaration=True)
PYSDK
"$B/aapt2" compile --dir "$D/alipay/res" -o "$D/payres.zip"
mkdir -p "$D/payjava"
"$B/aapt2" compile --dir "$D/res" -o "$D/res.zip"
"$B/aapt2" link "$D/payres.zip" "$D/res.zip" -I "$J" --manifest "$D/merged.xml" --java "$D/payjava" --extra-packages com.alipay.sdk -A "$D/assets" -o "$D/app.zip"
# Use the same in-process Peer module as Tools/build-peer.sh on Apple.
export PATH="$(go env GOPATH)/bin:$PATH"
if [[ -z "${ANDROID_NDK_HOME:-}" && -d "$ANDROID_HOME/android-ndk-r27c" ]]; then
  export ANDROID_NDK_HOME="$ANDROID_HOME/android-ndk-r27c"
fi
# gomobile can randomize native layout. Reuse an identical peer build across app releases.
peerKey=$({
  find -L Peer/pionice -type f \( -name "*.go" -o -name go.mod -o -name go.sum \) | LC_ALL=C sort | xargs shasum -a 256
  shasum -a 256 Peer/*.go Peer/go.mod Peer/go.sum "$ANDROID_NDK_HOME/source.properties" "$(command -v gomobile)" "$(command -v gobind)" Android/build-preview.sh
  (cd Peer && go version && go env GOFLAGS GOEXPERIMENT GOWORK)
} | shasum -a 256 | cut -d ' ' -f1)
peerCache="$deps/peer-$peerKey.aar"
if [[ ! -s "$peerCache" ]]; then
  (cd Peer && gomobile bind -target=android/arm64 -androidapi 28 -ldflags='-checklinkname=0 -s -w' -o "$D/peer.aar" .)
  cp "$D/peer.aar" "$peerCache.$$"
  mv "$peerCache.$$" "$peerCache"
else
  cp "$peerCache" "$D/peer.aar"
fi
unzip -p "$D/peer.aar" classes.jar >"$D/peer.jar"
javac --release 8 -classpath "$J:$D/vivo.jar:$D/peer.jar:$deps/*:$D/alipay/classes.jar" -d "$D/classes" Android/src/cn/sharkode/mobile/*.java "$D/payjava/com/alipay/sdk/R.java"
jar cf "$D/classes.jar" -C "$D/classes" .
"$B/d8" --min-api 28 --lib "$J" --output "$D/dex" "$D/classes.jar" "$D/vivo.jar" "$D/peer.jar" "$D/alipay/classes.jar" "$deps/okhttp-3.14.9.jar" "$deps/okio-1.17.2.jar" "$deps/core-3.5.3.jar"
mkdir -p "$D/lib/arm64-v8a"
unzip -p "$D/peer.aar" jni/arm64-v8a/libgojni.so >"$D/lib/arm64-v8a/libgojni.so"
(cd "$D" && zip -q app.zip lib/arm64-v8a/libgojni.so)
zip -jq "$D/app.zip" "$D/dex/classes.dex"
"$B/zipalign" -f 4 "$D/app.zip" "$D/aligned.apk"
version=$(sed -n 's/.*android:versionName="\([^"]*\)".*/\1/p' Android/AndroidManifest.xml)
apk=build/android-preview/Sharkode-native-$version.apk
"$B/apksigner" sign --ks "$HOME/.android/debug.keystore" --ks-pass pass:android --out "$apk" "$D/aligned.apk"
"$B/apksigner" verify "$apk"
