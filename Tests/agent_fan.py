"""Run the exact fan geometry used in the phone view without a simulator."""
from pathlib import Path
import subprocess, tempfile

src = Path('Phone/AgentConversation.swift').read_text()
layout = src[src.index('private enum AgentFanLayout'):src.index('private struct AgentFan:')]
cases = r"""
var total=0, overflow=0
for (width,height) in [(320,410),(393,622),(430,670),(700,208),(760,820)] {
 let size=CGSize(width:CGFloat(width),height:CGFloat(height))
 for i in 0...8 {
  for j in 0...8 {
   let p=CGPoint(x:44+CGFloat(i)*(size.width-88)/8,y:36+CGFloat(j)*(size.height-72)/8)
   for count in 2...9 {
    let points=AgentFanLayout.points(size:size,origin:p,count:count)
    total+=1
    if points.count<count {overflow+=1}
    if count<=5 && height>=410 {precondition(points.count==count)}
    for (index,target) in points.enumerated() {
     precondition(target.x>=32 && target.y>=32 && target.x<=size.width-32 && target.y<=size.height-32)
     precondition(hypot(target.x-p.x,target.y-p.y)>70)
     for prev in points.prefix(index){precondition(hypot(target.x-prev.x,target.y-prev.y)>=69.99)}
     if i==0 {precondition(target.x>=p.x)}
     if j==0 {precondition(target.y>=p.y)}
     if j==8 {precondition(target.y<=p.y)}
     if i==8 {precondition(target.x<=p.x)}
    }
   }
  }
 }
}
print("verified",total,"layouts, sheet fallback",overflow)
"""
with tempfile.TemporaryDirectory() as root:
    file = Path(root)/'main.swift'
    file.write_text('import CoreGraphics\n'+layout+cases)
    subprocess.run(['swiftc',str(file),'-o',root+'/geometry'],check=True)
    subprocess.run([root+'/geometry'],check=True)
