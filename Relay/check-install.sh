#!/bin/sh
# Run inside a disposable Linux container with no network and no Docker socket.
set -eu
cd /dist
test ! -S /var/run/docker.sock
mkdir /tmp/stub
export PATH=/tmp/stub:$PATH
cat >/tmp/stub/docker <<'EOF'
#!/bin/sh
set -eu
echo "$@" >>/tmp/calls
case "$1" in
    info|exec|start|restart) exit 0;;
    inspect) test -f /tmp/installed || exit 1; echo managed;;
    image) test -f /tmp/loaded;;
    load) gzip -t "$3";touch /tmp/loaded;;
    run) case "$*" in
        *" setup"|*" rotate") echo QR-TEST;;
        *) touch /tmp/installed;;
    esac;;
    *) exit 3;;
esac
EOF
cat >/tmp/stub/curl <<'EOF'
#!/bin/sh
set -eu
while [ "$#" -gt 0 ];do
 case "$1" in
  https://download.gateway.example.invalid/*) file="/dist/${1#https://download.gateway.example.invalid/}";;
  -o) shift; cp "$file" "$1";;
 esac
 shift
done
EOF
chmod +x /tmp/stub/*
for arch in amd64 arm64;do
 echo '#!/bin/sh' >/tmp/stub/uname
 echo 'if [ "$1" = -s ];then echo Linux;else echo '"$arch"';fi' >>/tmp/stub/uname
 chmod +x /tmp/stub/uname
 for type in remote embedded;do
    run() {
        if [ "$type" = remote ];then sh -s -- "$@" < relay.sh;else sh "Sharkode-Relay-$arch.run" "$@";fi
    }
    run | grep QR-TEST
    run | grep '保留原绑定'
    run --reset |grep QR-TEST
    test "$(grep -c ' setup$' /tmp/calls)" = 1
    test "$(grep -c ' rotate$' /tmp/calls)" = 1
    test "$(grep -c '^restart ' /tmp/calls)" = 1
    rm /tmp/installed /tmp/loaded /tmp/calls
    echo "$arch $type passed"
 done
done
