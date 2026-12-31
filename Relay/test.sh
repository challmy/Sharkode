#!/bin/sh
set -eu
cd "$(dirname "$0")"
docker compose config -q
docker compose build
set --
tmp=
if [ -f ../Peer/private_relay_test.go ]; then
  tmp=$(mktemp -d)
  trap 'if [ -f "$tmp/peer.test" ];then rm "$tmp/peer.test";fi; rmdir "$tmp"' EXIT
  arch=$(docker version --format '{{.Server.Arch}}')
  (cd ../Peer && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go test -c -o "$tmp/peer.test" .)
  chmod 755 "$tmp" "$tmp/peer.test"
  set -- -v "$tmp/peer.test:/peer.test:ro"
fi
net="sharkode-turn-test-$$"
docker network create --internal --subnet 192.0.2.0/24 "$net" >/dev/null
trap 'docker network rm "$net" >/dev/null; if [ -n "${tmp:-}" ];then if [ -f "$tmp/peer.test" ];then rm "$tmp/peer.test";fi; rmdir "$tmp";fi' EXIT
docker run "$@" --rm --network "$net" --ip 192.0.2.2 --cap-drop ALL --read-only --tmpfs /tmp --tmpfs /relay:uid=10001,mode=0700 -v "$PWD/smoke.py:/smoke.py:ro" --entrypoint python3 "$(docker compose config --images | head -1)" -B /smoke.py
