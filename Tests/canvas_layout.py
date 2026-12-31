"""Exercise the actual Swift layout policy at phone, multitasking and tablet widths."""
from pathlib import Path
import subprocess

src=Path('Phone/AgentConversation.swift').read_text()
layout=src[src.index('private struct CanvasLayout {'):src.index('private struct CanvasPages<')]
subprocess.run(['swift','-'],check=True,text=True,input='import Foundation\n'+layout+'''
var count = 0
for tablet in [true,false] {
  for width in [320,375,390,430,507,694,739,740,744,768,820,834,1024,1032,1194,1376] {
    for height in [235,320,400,439,440,568,740,1024,1366] {
      let l = CanvasLayout(size:CGSize(width:CGFloat(width),height:CGFloat(height)),tablet:tablet)
      precondition(l.supportsSidebar == (tablet && width >= 740))
      if l.supportsSidebar {
        precondition((268...358).contains(l.sidebar))
        precondition(CGFloat(width) - l.sidebar >= 470)
      } else { precondition(l.sidebar == 0) }
      precondition(l.decisionLimit >= 68 && l.decisionLimit <= 290)
      precondition(l.decisionLimit + (l.compactHeight ? 70 : 130) + 52 <= CGFloat(height))
      count += 1
    }
  }
}
for (w,h,open,expected) in [
  (466,678,false,false), (678,466,false,false), (951,669,false,false),
  (669,951,true,true), (951,669,true,true), (667,800,true,false),
  (668,440,true,true), (951,439,true,false)
] {
  let l = CanvasLayout(size:CGSize(width:CGFloat(w),height:CGFloat(h)),tablet:false,duoOpen:open)
  precondition(l.supportsSidebar == expected)
  precondition(expected ? CGFloat(w)-l.sidebar >= 400 : l.sidebar == 0)
  count += 1
}
print("PASS", count, "Canvas layout combinations")
''')
