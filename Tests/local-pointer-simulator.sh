#!/bin/bash
# Exercise the production canvas on a booted simulator without an account or a real desktop.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
  sed '/^private struct RemoteKeyPress/,$d' Phone/DesktopCanvas.swift
  sed -n '/^enum DirectControlLayout {/,/^}/p' Phone/DesktopCanvas.swift
  sed -n '/^private struct SideContact:/,/^private struct PadTouches:/ { /^private struct PadTouches:/!p; }' Phone/DesktopCanvas.swift
  sed -n '/^struct PointerSample:/,/^struct DesktopFrame:/ { /^struct DesktopFrame:/!p; }' Shared/Protocol.swift
  sed -n '/^enum Gesture: Codable/,/^}/p' Shared/Protocol.swift
  cat <<'SWIFT'
extension Locale { func interfaceText(_ text:String)->String { text } }
@MainActor final class CanvasVideoFeed {func attach(_ v:DesktopCanvas.CanvasView) {}}
final class InspectGesture:UILongPressGestureRecognizer {
    var phase:UIGestureRecognizer.State = .began
    override var state:UIGestureRecognizer.State {get {phase} set {phase=newValue}}
    override func location(in view:UIView?) -> CGPoint { CGPoint(x:30,y:40) }
}
@main struct Check {
    @MainActor static func main() {
        let test = UIGraphicsImageRenderer(size:CGSize(width:24,height:32)).image { c in
            c.fill(CGRect(x:5,y:3,width:2,height:1))
            c.fill(CGRect(x:6,y:4,width:12,height:22))
        }
        let anchor=PointerStyle.hotSpot("arrow",image:test.cgImage!)
        precondition(abs(anchor.x*24-6)<0.51 && abs(anchor.y*32-3)<0.51)
        for shape in ["arrow","hand"] {
            for scale:CGFloat in [0.65,1,1.5,2] {
                let icon=PointerStyle.black.icon(shape,scale:scale)
                let pt=PointerStyle.hotSpot(shape,image:icon.cgImage!)
                print(shape,scale,pt.x*icon.size.width,pt.y*icon.size.height)
                precondition(pt.x>0 && pt.x<0.5 && pt.y>0 && pt.y<0.4)
            }
        }
        let v = DesktopCanvas.CanvasView(frame:CGRect(x:0,y:0,width:390,height:240))
        v.fitInside = true
        let frame = UIGraphicsImageRenderer(size:CGSize(width:1000,height:600)).image { _ in }
        v.setFrame(frame)
        v.layoutIfNeeded()
        // Real UIScrollView transforms including remote letterboxing and the side gutters.
        for size in [CGSize(width:390,height:844),CGSize(width:844,height:390),CGSize(width:1194,height:834),CGSize(width:752,height:610)] {
            let root=UIView(frame:CGRect(origin:.zero,size:size))
            let rail=DirectControlLayout.rail(size)
            let port=DesktopCanvas.Viewport(frame:root.bounds.insetBy(dx:rail,dy:0))
            root.addSubview(port)
            let c=port.canvas
            c.fitInside=true;c.setFrame(frame);c.layoutIfNeeded()
            for scale in [CGFloat(1),1.5,2] {
                c.setZoomScale(scale,animated:false)
                let remote=CGPoint(x:c.surface.bounds.width*0.33,y:c.surface.bounds.height*0.71)
                let local=root.convert(remote,from:c.surface)
                let result=DesktopCanvas.contact(local,from:root,surface:c.surface)!
                precondition(abs(result.x-0.33)<0.0001 && abs(result.y-0.71)<0.0001)
                let outside=root.convert(CGPoint(x:-10,y:0),from:c.surface)
                precondition(DesktopCanvas.contact(outside,from:root,surface:c.surface)==nil)
            }
        }
        var projected=LocalPointer()
        projected.receive(PointerSample(x:0.2,y:0.9),now:1)
        _=projected.project(.padRelative("dragDownTo",0.3,0.6),now:1.1)
        _=projected.project(.padRelative("dragMoveTo",0.1,0.5),now:1.2)
        guard case .padRelative("rightDownTo",0.1,0.5)=projected.project(.padRelative("rightDown",0,0),now:1.3) else {fatalError("stale location")}
        print("PASS direct touch at 4 sizes x 3 zooms, out-of-bounds rejection and right drag")
        for safe in [CGFloat(0),47,59,62] {
            let viewport=CGSize(width:852-safe*2,height:393)
            let rail=DirectControlLayout.rail(viewport)
            precondition(rail>=76 && viewport.width-2*rail>=500)
            let padCenter=safe+rail/2
            precondition(padCenter-22>safe && 852-padCenter+22<852-safe)
        }
        let port=DesktopCanvas.Viewport(frame:CGRect(x:0,y:0,width:390,height:300))
        port.canvas.setFrame(frame)
        port.canvas.layoutIfNeeded()
        var finished=0, clicks=0
        port.done={finished+=1}
        port.canvas.onTap={_,_ in clicks+=1}
        let gesture=InspectGesture(target:nil,action:nil)
        for phase in [UIGestureRecognizer.State.ended,.cancelled] {
            gesture.phase = .began
            _=port.perform(NSSelectorFromString("inspect:"),with:gesture)
            precondition((port.subviews.last as? UIImageView)?.image != nil)
            gesture.phase=phase
            _=port.perform(NSSelectorFromString("inspect:"),with:gesture)
            precondition(port.subviews.last===port.canvas)
        }
        precondition(finished==2 && clicks==0)
        let key=SideContact.ContactView()
        var ups=0
        key.owner=SideContact(contact:{down,_ in if !down {ups+=1}})
        key.touchesBegan([UITouch()],with:nil)
        key.touchesCancelled([],with:nil)
        SideContact.dismantleUIView(key,coordinator:())
        precondition(ups==1)
        print("PASS lens crop, release/cancel, no click in handler, side key cancellation")
        let layers = v.surface.layer.sublayers!
        let cursor = layers.last!
        precondition(layers.contains(v.videoLayer) && cursor !== v.videoLayer && cursor.isHidden)
        var p = LocalPointer()
        p.receive(PointerSample(x:0.25,y:0.5),now:0)
        v.showPointer(p)
        precondition(cursor.contents != nil && !cursor.isHidden && cursor.position == CGPoint(x:250,y:300))
        let w = cursor.frame.width*v.zoomScale
        let initialPosition = cursor.position
        for style in PointerStyle.allCases {
            v.configurePointer(style,scale:1.5)
            precondition(cursor.frame.width*v.zoomScale > w && cursor.position == initialPosition)
            v.configurePointer(style,scale:0.65)
            precondition(cursor.frame.width*v.zoomScale < w && cursor.position == initialPosition)
        }
        v.configurePointer(.black,scale:1)
        v.setZoomScale(v.zoomScale*2,animated:false)
        v.layoutIfNeeded()
        precondition(abs(cursor.frame.width*v.zoomScale-w)<0.1)
        for i in 1...120 {
            _ = p.project(.padRelative("move",0.005,0),now:Double(i)/120)
            v.showPointer(p)
            precondition(abs(cursor.position.x-Double(250+5*i))<0.01 && cursor.animationKeys()?.isEmpty != false)
        }
        precondition(v.surface.image === frame)
        p.receive(PointerSample(x:0.25,y:0.5,shape:"text"),now:1.5)
        v.showPointer(p)
        precondition(cursor.anchorPoint == CGPoint(x:0.5,y:0.5))
        p.receive(nil,now:1.6)
        v.showPointer(p)
        precondition(cursor.isHidden)
        print("PASS iOS canvas: 120 moves without a video frame, independent layer, zoom size, legacy fallback")
    }
}
SWIFT
} > "$tmp/probe.swift"
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -target "$(uname -m)-apple-ios17.0-simulator" -parse-as-library "$tmp/probe.swift" -o "$tmp/probe"
xcrun simctl spawn "${1:-booted}" "$tmp/probe"
