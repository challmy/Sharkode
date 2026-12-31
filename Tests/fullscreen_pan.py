"""Replay touch counts against the same pan handler used by Duo and full screen."""
from pathlib import Path
import subprocess
source = Path('Phone/DesktopCanvas.swift').read_text()
start = source.index('@objc func pan(_ p:UIPanGestureRecognizer)', source.index('private var wheelRemainder'))
body = source[start:source.index('\n        }', start) + 10].replace('@objc ', '')
i = source.index('@objc func space(_ p:SpacePan)')
body += '\n' + source[i:start].replace('@objc ', '').replace('SpacePan','UIPanGestureRecognizer')
subprocess.run(['swift','-'], input='''
import Foundation
import CoreGraphics
final class UIPanGestureRecognizer {
    enum Phase {case began, changed, ended}
    var state=Phase.began,numberOfTouches=2,view=0
    var delta=CGPoint.zero
    func translation(in:Int)->CGPoint {delta}
    func setTranslation(_ point:CGPoint,in view:Int){delta=point}
}
class Pad {
    var mac=true, swipes=[String]()
    func swipe(_ dir:String){swipes.append(dir)}
    var moves=[CGPoint](), wheels=[CGPoint]()
    func move(_ d:CGPoint){moves.append(d)}
    func wheel(_ d:CGPoint){wheels.append(d)}
}
struct Spaces {let multiple:Bool}
class Coordinator {
    var didSwipe=false
    let pad=Pad()
    var spaces:Spaces?
    var wheelRemainder=CGPoint.zero, fingers=0
''' + body + '''
}
let c=Coordinator(), pan=UIPanGestureRecognizer()
c.pan(pan)
pan.state = .changed
for dy in [0.5,0.5,24,-18] {
    pan.delta = CGPoint(x:0,y:dy)
    c.pan(pan)
}
pan.state = .ended
pan.numberOfTouches=1
c.pan(pan)
precondition(c.pad.moves.isEmpty)
precondition(c.pad.wheels.map{$0.y} == [1,24,-18])
pan.state = .began
c.pan(pan)
pan.state = .changed
pan.delta = CGPoint(x:12,y:7)
c.pan(pan)
precondition(c.pad.moves == [CGPoint(x:12,y:7)])
c.spaces=Spaces(multiple:true)
pan.numberOfTouches=3
pan.state = .began
pan.delta=CGPoint(x:2,y:-12)
c.space(pan)
precondition(c.pad.swipes.isEmpty)
pan.state = .changed
pan.delta=CGPoint(x:1,y:-26)
c.space(pan)
c.pan(pan)
pan.state = .ended
c.space(pan)
precondition(c.pad.swipes==["↑"] && c.pad.moves.count==1 && c.pad.wheels.count==3)
c.pad.mac=false
pan.delta=CGPoint(x:-31,y:3)
pan.state = .began
c.space(pan)
pan.state = .ended
c.space(pan)
pan.delta=CGPoint(x:29,y:1)
pan.state = .began
c.space(pan)
precondition(c.pad.swipes==["↑","→","←"])
print("PASS motion, wheel, one desktop switch per horizontal or vertical gesture")
''',text=True,check=True)
