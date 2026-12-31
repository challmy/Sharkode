"""Check Canvas filtering without loading any real desktop conversation."""
from pathlib import Path
import subprocess
ui = Path("Phone/AgentConversation.swift").read_text()
shared = Path("Shared/Protocol.swift").read_text()
thread = shared[shared.index("struct ChatThread:"):shared.index("struct ChatPosition:")]
filtering = ui[ui.index("private extension ChatThread {\n  // The unified"):ui.index("private enum AgentFanLayout")]
subprocess.run(["swift","-"],text=True,check=True,input="import Foundation\n"+thread+filtering+'''
let codex = ChatThread(id:"1",title:"a",preview:"",updated:0)
let window = ChatThread(id:"live/2",title:"Work",preview:"",updated:0,provider:"ChatGPT",liveID:"2")
let other = ChatThread(id:"3",title:"x",preview:"",updated:0,provider:"Claude Code")
let rows = [codex,window,other]
precondition(rows.filter{$0.matchesCanvasFilter("Codex")}.map(\\.id)==["1","live/2"])
precondition(rows.filter{$0.matchesCanvasFilter("ChatGPT")}.map(\\.id)==["live/2"])
precondition(rows.filter{$0.matchesCanvasFilter("")}.count==3)
precondition(!window.matchesCanvasFilter("Claude Code"))
for provider in ["Antigravity IDE","Google Antigravity","Antigravity 桌面","Antigravity ACP","Anti Gravity"] {
 let row = ChatThread(id:"4",title:"example",preview:"",updated:0,provider:provider)
 precondition(row.matchesCanvasFilter("Antigravity") && row.agentName == provider && !row.matchesCanvasFilter("Codex"))
}
print("PASS live window remains separate from Codex threads")
''')
