"""Build local single-file installers and a staged CDN distribution. Does not publish."""
import hashlib
import json
import tarfile
from pathlib import Path
import subprocess
import os

root = Path(__file__).resolve().parent
out = root.parent / "build/private-relay/dist"
out.mkdir(parents=True, exist_ok=True)
script = (root/"install.sh.in").read_text()
archives = {}
for arch in ("arm64","amd64"):
    tag = "sharkode-relay:preview-"+arch
    base = os.environ.get("BASE_"+arch.upper(), "debian:bookworm-slim")
    recipe = (root/"Dockerfile").read_text().replace("FROM debian:bookworm-slim","FROM "+base)
    subprocess.run(["docker","build","--platform","linux/"+arch,"-t",tag,"-f","-","."],
                   cwd=root,input=recipe.encode(),check=True)
    image = subprocess.check_output(["docker","image","inspect","-f","{{.Id}}",tag],text=True).strip()
    tmp = out/(arch+".tmp")
    with tmp.open("wb") as f, subprocess.Popen(["docker","save",tag],stdout=subprocess.PIPE) as proc:
        subprocess.run(["gzip","-n","-1"],stdin=proc.stdout,stdout=f,check=True)
        if proc.wait(): raise RuntimeError("docker save failed")
    with tarfile.open(tmp,"r:gz") as tar:
        config = json.load(tar.extractfile("manifest.json"))[0]["Config"]
        classic = "sha256:"+hashlib.sha256(tar.extractfile(config).read()).hexdigest()
    script = script.replace("@"+arch+"_classic@",classic)
    digest = hashlib.sha256(tmp.read_bytes()).hexdigest()
    target = out/"downloads/relay"/digest/("Sharkode-Relay-"+arch+".tar.gz")
    target.parent.mkdir(exist_ok=True,parents=True)
    tmp.replace(target)
    archives[arch] = target
    script = script.replace("@"+arch+"_sha@",digest).replace("@"+arch+"_id@",image)
script = script.replace("@line@",str(script.count("\n")+1))
(out/"relay.sh").write_text(script.replace("@embedded@","no"))
for arch, archive in archives.items():
    run = out/("Sharkode-Relay-"+arch+".run")
    run.write_bytes(script.replace("@embedded@","yes").encode()+archive.read_bytes())
    run.chmod(0o755)
    print(run)
