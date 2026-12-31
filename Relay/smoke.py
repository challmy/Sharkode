"""Run with an isolated internal bridge only. No real enrollment or credentials."""
import base64
import hashlib
import hmac
import os
import secrets
import io
import json
from contextlib import redirect_stdout
from unittest.mock import patch
import subprocess
import sys
import time
from pathlib import Path
sys.path.insert(0, "/")
import node

assert not any(row.split()[1]=="00000000" for row in Path("/proc/net/route").read_text().splitlines()[1:]), "requires isolated network"
secret = secrets.token_urlsafe(32)
# Validate provisioning and QR output without contacting the production API.
code = secrets.token_hex(12)
os.umask(0o077)
with patch.object(node,"EnrollmentConnection") as connect, redirect_stdout(io.StringIO()) as out:
    conn = connect.return_value
    conn.sock.getsockname.return_value = ("192.0.2.2", 1234)
    response = conn.getresponse.return_value
    response.status = 200
    response.read.return_value = json.dumps({"secret":secret,"address":"8.8.8.8","code":code}).encode()
    with patch.object(node.subprocess, "run") as qr:
        node.setup()
        node.setup()
        assert connect.call_count == 1
        assert qr.call_args.kwargs["input"] == ("sharkode-relay:" + code).encode()
    assert code in out.getvalue() and secret not in out.getvalue()
    assert node.STATE.stat().st_mode & 0o777 == 0o600
    assert code not in node.STATE.read_text()
    try:
        node.enroll(False)
    except SystemExit:
        pass
    else:
        raise AssertionError("enrollment overwritten")
raw = node.config({"secret":secret,"address":"8.8.8.8"}, "192.0.2.2", False)
assert "denied-peer-ip=127.0.0.0-127.255.255.255" in raw
assert "external-ip=8.8.8.8/192.0.2.2" in raw
# A non-routable test network substitutes for the two public endpoints.
lines = [line for line in raw.splitlines() if not line.startswith(("external-ip=", "denied-peer-ip=192.0.2."))]
os.umask(0o077)
node.STATE.write_text("\n".join(lines + ["\n"]))
server = subprocess.Popen(["python3","/node.py","serve"])
try:
    time.sleep(0.6)
    node.probe()
    assert server.poll() is None
    if Path("/peer.test").is_file():
        env = os.environ.copy()
        for suffix in ("", "_HOST"):
            user = f"{int(time.time())+600}:{secrets.token_hex(12)}"
            password = base64.b64encode(hmac.new(secret.encode(),user.encode(),hashlib.sha1).digest()).decode()
            env["SHARKODE_TEST_TURN_USER"+suffix] = user
            env["SHARKODE_TEST_TURN_PASS"+suffix] = password
        subprocess.run(["/peer.test","-test.run","^TestPrivateCoturn$","-test.v"],env=env,timeout=20,check=True)
    for transport in ([],["-t"]):
        user = f"{int(time.time())+600}:{secrets.token_hex(12)}"
        password = base64.b64encode(hmac.new(secret.encode(),user.encode(),hashlib.sha1).digest()).decode()
        probe = subprocess.run(["turnutils_uclient","-y","-c","-n","3","-u",user,"-w",password,*transport,"192.0.2.2"],
                               capture_output=True,text=True,timeout=12)
        output = probe.stdout + probe.stderr
        if probe.returncode or "tot_recv_msgs=6" not in output:
            print(output[-900:].replace(password,"***"))
            raise SystemExit(1)
        print("TCP" if transport else "UDP", "relay OK")
finally:
    server.terminate()
    server.wait(4)
