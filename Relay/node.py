"""Private TURN provisioning. Enroll interactively, never during restart."""
import http.client
from contextlib import closing
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import ssl
import subprocess
import sys
import struct
import time

STATE = Path("/relay/turnserver.conf")
GATEWAY = "gateway.example.invalid"
DENY = ("0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
        "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
        "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
        "224.0.0.0/4", "240.0.0.0/4")


def config(reply, local, tls):
    public = ipaddress.IPv4Address(reply["address"])
    private = ipaddress.IPv4Address(local)
    secret = reply["secret"]
    if not public.is_global or public.is_multicast or not re.fullmatch(r"[a-zA-Z0-9_-]{43}", secret):
        raise ValueError("Invalid enrollment")
    lines = [
        "listening-ip=" + str(private), "relay-ip=" + str(private),
        "listening-port=3478", "min-port=49160", "max-port=49260",
        "fingerprint", "use-auth-secret", "static-auth-secret=" + secret,
        "realm=private.gateway.example.invalid", "no-cli", "no-multicast-peers", "no-tcp-relay",
        "no-dtls", "total-quota=80", "user-quota=8", "stale-nonce=600",
        "no-software-attribute", "simple-log", "log-file=/dev/null", "userdb=/tmp/turn.sqlite",
        "pidfile=/tmp/turn.pid", "no-tlsv1", "no-tlsv1_1",
    ]
    if public != private:
        lines.append(f"external-ip={public}/{private}")
    if tls:
        lines.extend(["tls-listening-port=5349", "cert=/tls/fullchain.pem", "pkey=/tls/key.pem"])
    else:
        lines.append("no-tls")
    for cidr in DENY:
        block = ipaddress.ip_network(cidr)
        lines.append(f"denied-peer-ip={block.network_address}-{block.broadcast_address}")
    return "\n".join(lines) + "\n"


class EnrollmentConnection(http.client.HTTPSConnection):
    def connect(self):
        # Resolve only IPv4, retaining the original hostname for SNI and certificate verification.
        self._create_connection = self.connect_ipv4
        super().connect()

    @staticmethod
    def connect_ipv4(address, timeout, source_address):
        host, port = address
        return socket.create_connection((socket.gethostbyname(host), port), timeout, source_address)


def enroll(replace):
    if STATE.exists() and not replace:
        raise SystemExit("节点已注册，无需重复绑定。")
    tls = Path("/tls/fullchain.pem").exists() or Path("/tls/key.pem").exists()
    if tls:
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain("/tls/fullchain.pem", "/tls/key.pem")
    # Keep SNI and certificate checks on the official hostname even for IPv4-only enrollment.
    with closing(EnrollmentConnection(GATEWAY, timeout=12)) as conn:
        conn.connect()
        local = conn.sock.getsockname()[0]
        ipaddress.IPv4Address(local)
        conn.request("POST", "/v1/private-relay/enroll", json.dumps({"port":3478, "tls":5349 if tls else 0}),
                     {"Content-Type":"application/json"})
        r = conn.getresponse()
        if r.status != 200:
            raise SystemExit({400:"无法获取公网 IPv4，请确认服务器有独立公网 IPv4。",
                              404:"当前官方服务还不支持节点注册，请稍后再试。",
                              429:"注册次数过多，请一小时后再试。"}.get(r.status, f"节点注册失败（HTTP {r.status}），请稍后重试。"))
        data = json.loads(r.read(2048))
    code = data["code"]
    if not re.fullmatch("[0-9a-f]{24}", code):
        raise ValueError("Invalid pairing code")
    temp = STATE.with_suffix(".tmp")
    temp.write_text(config(data, local, tls))
    temp.replace(STATE)
    print("请在手机打开 Sharkode → 设置 → 连接与画质 → 私有中转 → 扫描节点二维码，确认绑定。", flush=True)
    print("服务器", data["address"], "· 5 分钟有效，请勿分享或截图", flush=True)
    subprocess.run(["qrencode", "-t", "UTF8"], input=("sharkode-relay:" + code).encode(), check=True)
    print("扫不出来？复制这串绑定码即可：",code, flush=True)


def setup():
    if STATE.exists():
        print("已保留原绑定，不需要重新扫码。")
        return
    for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        with socket.socket(socket.AF_INET, kind) as sock:
            try:
                sock.bind(("0.0.0.0", 3478))
            except OSError:
                raise SystemExit("3478 端口已被占用，请检查服务器是否已经运行其他中转服务。")
    enroll(False)


def probe():
    # Probe the actual listener, not just the Docker process state.
    lines = STATE.read_text().splitlines()
    ip = next(line.split("=",1)[1] for line in lines if line.startswith("listening-ip="))
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(0.4)
        sock.connect((ip,3478))
        for _ in range(10):
            txn = os.urandom(12)
            try:
                sock.send(struct.pack("!HHI",1,0,0x2112A442)+txn)
                data = sock.recv(1024)
                if data[:2] == bytes.fromhex("0101") and data[8:20] == txn:
                    with socket.create_connection((ip,3478),timeout=1):
                        return
            except OSError:
                pass
            time.sleep(0.2)
    raise SystemExit("中转服务未就绪，请检查 3478 端口和服务器 IP。")


if __name__ == "__main__":
    os.umask(0o077)
    op, = sys.argv[1:]
    try:
        if op in ("enroll", "rotate"):
            enroll(op == "rotate")
        elif op == "setup":
            setup()
        elif op == "probe":
            probe()
        elif op == "serve" and STATE.is_file():
            os.execlp("turnserver", "turnserver", "-c", str(STATE))
        else:
            raise SystemExit("请先运行 Sharkode 节点安装命令。")
    except (OSError, http.client.HTTPException, ValueError, KeyError):
        raise SystemExit("操作失败，请检查服务器网络、系统时间、磁盘与配置权限。")
