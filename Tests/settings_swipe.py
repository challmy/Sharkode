from pathlib import Path
import subprocess
s=Path('Phone/Membership.swift').read_text()
a=s.index('private func backDistance')
code=s[a:s.index('\n    }',a)+6].replace('private func','func')
expression=next(i.strip().split('if ')[1].split('{')[0] for i in s.splitlines() if 'if travel>0' in i)
subprocess.run(['swift','-'],input='''import Foundation
import CoreGraphics
struct DragGesture{ struct Value{let startLocation:CGPoint;let translation,predictedEndTranslation:CGSize} }
'''+code+'''
for sign in [CGFloat(1),-1] {
let width:CGFloat=320
let frame=CGRect(x:100,y:30,width:width,height:490)
func check(_ start:CGFloat,_ dx:CGFloat,_ dy:CGFloat,_ predicted:CGFloat,_ expected:Bool){
 let value=DragGesture.Value(startLocation:.init(x:sign>0 ? frame.minX+start:frame.maxX-start,y:50),translation:.init(width:dx*sign,height:dy),predictedEndTranslation:.init(width:predicted*sign,height:0))
 let travel=backDistance(value,in:frame,sign:sign)
 let matches='''+expression+'''
 precondition(matches==expected)
}
check(10,200,3,220,true)
check(10,35,3,210,true)
check(10,40,3,45,false)
check(140,150,0,200,false)
check(10,30,100,310,false)
check(10,-120,0,-160,false)
}
print("PASS 12 edge swipe cases")
''',text=True,check=True)
