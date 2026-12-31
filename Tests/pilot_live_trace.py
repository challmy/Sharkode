"""Use isolated paths and synthetic strings to exercise the real trace writer."""
from pathlib import Path
import subprocess
import tempfile

source = Path("Mac/Pilot/Bailian.swift").read_text()
trace = source[source.index("enum LiveTrace {"):source.index("struct LiveTraceOptions")]
journal = Path("Mac/Pilot/PilotJournal.swift").read_text()
mask = journal[journal.index("  private static let sensitive"):].splitlines()[0]
clean = journal[journal.index("  static func clean"):journal.index("  static func begin")]
with tempfile.TemporaryDirectory() as tmp:
    trace = trace.replace("FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0]",'URL(fileURLWithPath:"'+tmp+'")')
    test = Path(tmp)/"main.swift"
    test.write_text("import AppKit\nenum PilotJournal {\n"+mask+"\n"+clean+"\n}\n"+trace+'''
let defaults=UserDefaults.standard
defaults.set(Date().timeIntervalSince1970+1,forKey:LiveTrace.key)
LiveTrace.maintain()
LiveTrace.write("probe",1,"user",["text":"测试打开设置","key":"密码 abc","url":"https://example.invalid/secret","v":"输入私人正文","email":"test@example.com"])
LiveTrace.queue.sync {}
let line=try String(contentsOf:LiveTrace.file,encoding:.utf8)
precondition(line.contains("测试打开设置"))
for bad in ["abc","example","私人正文"] {precondition(!line.contains(bad))}
let attrs=try FileManager.default.attributesOfItem(atPath:LiveTrace.file.path)
precondition(attrs[.posixPermissions] as? Int == 0o600)
Thread.sleep(forTimeInterval:2.4)
precondition(!LiveTrace.active && !FileManager.default.fileExists(atPath:LiveTrace.file.path))
print("PASS trace masking, file mode, automatic expiry")
''')
    subprocess.run(["swift",str(test)],check=True)
