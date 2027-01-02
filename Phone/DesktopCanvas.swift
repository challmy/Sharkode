import SwiftUI
import UIKit
import AVFoundation
import CoreImage

private actor EdgeFrost {
    static let shared = EdgeFrost()
    private let context = CIContext(options:[.cacheIntermediates:false])
    func render(_ source: CIImage) -> CGImage? {
        let size=source.extent.size
        guard size.width > 0, size.height > 0 else {return nil}
        // The source occupies the centre fifth of a padded texture. A resize
        // only changes the crop, even while a new video sample is being blurred.
        let small=source.transformed(by:CGAffineTransform(translationX:-source.extent.minX,y:-source.extent.minY))
            .transformed(by:CGAffineTransform(scaleX:48/size.width,y:48/size.height))
        let area=CGRect(x:-96,y:-96,width:240,height:240)
        let frost=small.cropped(to:CGRect(x:1,y:1,width:46,height:46))
            .clampedToExtent().applyingGaussianBlur(sigma:3).cropped(to:area)
        return context.createCGImage(frost,from:area)
    }
}

func desktopSwipe(_ direction:String,windows:Bool)->Gesture {
    if !windows {return .spaceSwipe(direction)}
    if direction=="↑" {return .manualKey("Win|Tab")}
    if direction=="↓" {return .manualKey("Win|d")}
    return .manualKey("Win|⌃|"+direction)
}

enum PointerStyle: String, CaseIterable {
    case black, white, blue
    var name:String {
        switch self {case .black:return "经典黑";case .white:return "纯白";case .blue:return "海蓝"}
    }
    // Measure the leading edge of the rendered tip once per symbol/size change.
    // The SF Symbol canvas includes variable optical margins, even before outlining.
    static func hotSpot(_ shape:String, image:CGImage) -> CGPoint {
        guard shape == "arrow" || shape == "hand" else {return CGPoint(x:0.5,y:0.5)}
        let w=image.width,h=image.height
        guard let mask=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                                 space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels=mask.data?.assumingMemoryBound(to:UInt8.self) else{return .zero}
        mask.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        for y in 0..<h {
            let row=pixels.advanced(by:y*mask.bytesPerRow)
            guard let start=(0..<w).first(where:{row[4*$0+3]>=128}) else{continue}
            var end=start+1
            while end<w && row[4*end+3]>=128 {end+=1}
            return CGPoint(x:CGFloat(start+end)/(2*CGFloat(w)),y:(CGFloat(y)+0.5)/CGFloat(h))
        }
        return .zero
    }
    @MainActor func icon(_ pointerShape:String,scale:CGFloat) -> UIImage {
        let ink:UIColor = self == .black ? .black : self == .white ? .white : UIColor(red:0.05,green:0.4,blue:0.96,alpha:1)
        let outline:UIColor = self == .white ? .black : .white
        let symbol = ["text":"character.cursor.ibeam","hand":"hand.point.up.left.fill",
                      "horizontal":"arrow.left.and.right","vertical":"arrow.up.and.down",
                      "grab":"hand.raised.fill","cross":"plus","wait":"hourglass",
                      "nwse":"arrow.up.left.and.arrow.down.right","nesw":"arrow.up.right.and.arrow.down.left"][pointerShape] ?? "cursorarrow"
        let config = UIImage.SymbolConfiguration(pointSize:19 * scale, weight:.bold)
        let image = UIImage(systemName:symbol,withConfiguration:config) ?? UIImage(systemName:"cursorarrow")!
        let inset:CGFloat = 2
        let size = CGSize(width:image.size.width+4,height:image.size.height+4)
        let icon = UIGraphicsImageRenderer(size:size).image { context in
            let rect = CGRect(origin:CGPoint(x:inset,y:inset),size:image.size)
            if pointerShape == "text" {
                let path = UIBezierPath()
                let x = rect.midX
                path.move(to:CGPoint(x:x,y:rect.minY)); path.addLine(to:CGPoint(x:x,y:rect.maxY))
                for y in [rect.minY,rect.maxY] {
                    path.move(to:CGPoint(x:x-4,y:y)); path.addLine(to:CGPoint(x:x+4,y:y))
                }
                path.lineCapStyle = .round
                outline.setStroke(); path.lineWidth = 3.5; path.stroke()
                ink.setStroke(); path.lineWidth = 1.5; path.stroke()
                return
            }
            let white = image.withTintColor(outline,renderingMode:.alwaysOriginal)
            for dx in -1...1 { for dy in -1...1 {white.draw(in:rect.offsetBy(dx:CGFloat(dx),dy:CGFloat(dy)))} }
            image.withTintColor(ink,renderingMode:.alwaysOriginal).draw(in:rect)
        }
        return icon
    }
}

/// Keep the last zoom and pan position when a new frame has the same dimensions.
struct DesktopCanvas: UIViewRepresentable {
    @AppStorage("localPointerScale") private var pointerScale = 1.0
    @AppStorage("localPointerStyle") private var pointerStyle = PointerStyle.black
    let image: UIImage
    let videoFeed:CanvasVideoFeed
    let windowTitle: String?
    let precise: Bool
    @MainActor final class PreviewPinch {
        weak var canvas: CanvasView?
        func apply(_ pinch:UIPinchGestureRecognizer) {
            guard let canvas, pinch.state == .changed else {return}
            let point=pinch.location(in:pinch.view)
            let old=max(canvas.zoomScale,0.0001)
            let next=min(canvas.maximumZoomScale,max(canvas.minimumZoomScale,old*pinch.scale))
            pinch.scale=1
            let offset=canvas.contentOffset
            canvas.setZoomScale(next,animated:false)
            let inset=canvas.contentInset
            let x=(offset.x+point.x)*next/old-point.x
            let y=(offset.y+point.y)*next/old-point.y
            canvas.contentOffset=CGPoint(
                x:max(-inset.left,min(x,canvas.contentSize.width-canvas.bounds.width+inset.right)),
                y:max(-inset.top,min(y,canvas.contentSize.height-canvas.bounds.height+inset.bottom)))
        }
    }
    static func contact(_ point:CGPoint,from view:UIView,surface:UIView)->CGPoint? {
        let p=surface.convert(point,from:view)
        let b=surface.bounds
        guard !b.isEmpty,b.contains(p) else{return nil}
        return CGPoint(x:(p.x-b.minX)/b.width,y:(p.y-b.minY)/b.height)
    }
    var previewPinch:PreviewPinch?
    var loupeEnabled=false, inspectNext=false
    var inspected:(()->Void)?
    var fitInside=false
    var fitEntireScreen=false
    struct KeyboardFit: Equatable {
        var start:CGFloat=0, end:CGFloat=0, progress:CGFloat=0
    }
    var keyboardFit=KeyboardFit()
    var switchDesktop:((String)->Void)?
    let tap: (Double, Double) -> Void
    let scroll: @MainActor (Double, Double, Int) async -> Bool

    // Keep the backdrop in viewport coordinates. Zooming the scroll view or
    // resetting its contentOffset must never move the backing image.
    final class Viewport: UIView {
        let canvas = CanvasView()
        private let lens=UIImageView()
        private static let context=CIContext(options:[.cacheIntermediates:false])
        lazy var hold=UILongPressGestureRecognizer(target:self,action:#selector(inspect(_:)))
        var done:(()->Void)?
        private var sample:CIImage?
        func hideLens() {lens.removeFromSuperview();lens.image=nil;sample=nil}
        @objc private func inspect(_ g:UILongPressGestureRecognizer) {
            if g.state == .ended || g.state == .cancelled || g.state == .failed {
                hideLens()
                done?()
                return
            }
            let surface=canvas.surface
            if g.state == .began {
                if #available(iOS 17.4,*), !canvas.videoLayer.isHidden,
                   let pixels=canvas.videoLayer.sampleBufferRenderer.displayedPixelBuffer() {
                    sample=CIImage(cvPixelBuffer:pixels)
                } else if let image=surface.image { sample=CIImage(image:image) }
            }
            guard let sample, surface.bounds.width>0,surface.bounds.height>0 else{return}
            let point=g.location(in:surface)
            let frame=sample.extent
            let x=frame.minX+frame.width*min(1,max(0,point.x/surface.bounds.width))
            let y=frame.maxY-frame.height*min(1,max(0,point.y/surface.bounds.height))
            let side=min(142,bounds.width*0.46,bounds.height*0.55)
            let span=max(2,side*frame.width/(surface.bounds.width*canvas.zoomScale*2.4))
            let crop=CGRect(x:x-span/2,y:y-span/2,width:span,height:span)
            guard let tile=Self.context.createCGImage(sample.clampedToExtent(),from:crop) else{return}
            let finger=g.location(in:self)
            lens.image=UIImage(cgImage:tile)
            lens.bounds=CGRect(x:0,y:0,width:side,height:side)
            lens.layer.cornerRadius=side/2
            lens.layer.borderColor=UIColor.white.cgColor
            lens.layer.borderWidth=2
            lens.clipsToBounds=true
            lens.center=CGPoint(x:min(bounds.width-side/2,max(side/2,finger.x)),
                                y:finger.y>side+20 ? finger.y-side/2-20 : min(bounds.height-side/2,finger.y+side/2+24))
            if lens.superview==nil {addSubview(lens)}
        }
        override init(frame:CGRect) {
            super.init(frame:frame)
            clipsToBounds=true
            backgroundColor = .black
            addGestureRecognizer(hold)
            for tap in canvas.gestureRecognizers ?? [] where tap is DesktopTap {
                tap.require(toFail:hold)
            }
            for view in [canvas.frost as UIView, canvas] {
                view.frame=bounds
                view.autoresizingMask=[.flexibleWidth,.flexibleHeight]
                addSubview(view)
            }
        }
        required init?(coder:NSCoder) {fatalError("Programmatic view")}
    }

    func makeUIView(context: Context) -> Viewport { Viewport() }
    func updateUIView(_ viewport: Viewport, context: Context) {
        let view = viewport.canvas
        previewPinch?.canvas=view
        view.isUserInteractionEnabled = !inspectNext
        viewport.done = inspectNext ? inspected : nil
        viewport.hold.minimumPressDuration = inspectNext ? 0 : 0.35
        viewport.hold.isEnabled = loupeEnabled
        if !loupeEnabled { viewport.hideLens() }
        view.accessibilityHint = context.environment.locale.interfaceText(previewPinch == nil ? "单指上下滑动阅读电脑内容，双指移动或缩放预览。" : "单指移动指针，轻点或双击操作，长按拖动，双指滚动或缩放预览。")
        view.accessibilityLabel = context.environment.locale.interfaceText("远程桌面画面")
        view.accessibilityValue = windowTitle
        view.precise = precise
        view.onTap = tap
        view.switchDesktop = switchDesktop
        view.onScroll = scroll
        view.fitInside=fitInside
        view.fitEntireScreen=fitEntireScreen
        view.keyboardFit=keyboardFit.progress>0 ? keyboardFit : KeyboardFit()
        view.configurePointer(pointerStyle, scale:pointerScale)
        view.setFrame(image)
        videoFeed.attach(view)
    }

    static func dismantleUIView(_ view: Viewport, coordinator: ()) {
        view.canvas.stopScrolling()
    }

    // A short swipe can finish inside UIKit's tap tolerance, even when
    // the finger returns to its starting point. Latch the first excursion.
    private final class DesktopTap: UITapGestureRecognizer {
        private var origin: CGPoint?
        override func touchesBegan(_ touches:Set<UITouch>, with event:UIEvent) {
            guard origin == nil, touches.count == 1 else {state = .failed;return}
            origin=touches.first?.location(in:windowView)
            super.touchesBegan(touches,with:event)
        }
        private var windowView:UIView? {view?.window}
        private func moved(_ touches:Set<UITouch>,_ event:UIEvent)->Bool {
            guard let origin, let touch=touches.first else {return true}
            return (event.coalescedTouches(for:touch) ?? [touch]).contains {
                let p=$0.location(in:windowView)
                return hypot(p.x-origin.x,p.y-origin.y) > 5
            }
        }
        override func touchesMoved(_ touches:Set<UITouch>, with event:UIEvent) {
            if moved(touches,event) {state = .failed;return}
            super.touchesMoved(touches,with:event)
        }
        override func touchesEnded(_ touches:Set<UITouch>, with event:UIEvent) {
            if moved(touches,event) {state = .failed;return}
            super.touchesEnded(touches,with:event)
        }
        override func reset(){origin=nil;super.reset()}
    }

    final class CanvasView: UIScrollView, UIScrollViewDelegate {
        fileprivate let frost = UIImageView()
        private let wash = CAGradientLayer()
        private let feather = CAGradientLayer()
        private var frostTask:Task<Void,Never>?
        private let tintView = UIView()
        private var tintLayer: CALayer {tintView.layer}
        private func alignFrost() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer {CATransaction.commit()}
            let w=min(1,bounds.width/max(1,contentSize.width)/5)
            let h=min(1,bounds.height/max(1,contentSize.height)/5)
            tintLayer.contentsRect=CGRect(x:(1-w)/2,y:(1-h)/2,width:w,height:h)
        }
        private var hasFrost = false
        private var frostDirty = true
        private var nextFrostTime:TimeInterval = 0
        // No polling while the desktop is idle. Keep at most one pending sample,
        // and read the newest displayed pixel buffer after the renderer has caught up.
        fileprivate func frameChanged() {
            frostDirty = true
            scheduleFrost()
        }
        private func scheduleFrost() {
            guard frostTask == nil, frostDirty, window != nil, bounds.width > 1, bounds.height > 1,
                  !hasFrost || surface.layer.mask != nil else {return}
            let delay = max(videoLayer.isHidden ? 0 : 0.04, nextFrostTime - CACurrentMediaTime())
            frostTask=Task { @MainActor [weak self] in
                if delay > 0 { do {try await Task.sleep(for:.seconds(delay))} catch {return} }
                guard let self, !Task.isCancelled else {return}
                defer {
                    if !Task.isCancelled {frostTask=nil;scheduleFrost()}
                }
                guard !hasFrost || surface.layer.mask != nil else {return}
                frostDirty=false
                nextFrostTime=CACurrentMediaTime() + 0.16
                var ci=surface.image?.ciImage ?? surface.image?.cgImage.map {CIImage(cgImage:$0)}
                if #available(iOS 17.4,*), !videoLayer.isHidden, let pixels=videoLayer.sampleBufferRenderer.displayedPixelBuffer() {
                    ci=CIImage(cvPixelBuffer:pixels)
                }
                guard let ci, let result=await EdgeFrost.shared.render(ci), !Task.isCancelled else {return}
                if hasFrost {
                    let fade=CATransition()
                    fade.type = .fade;fade.duration=0.15
                    tintLayer.add(fade,forKey:"edgeBlend")
                }
                alignFrost()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                tintLayer.contents=result
                CATransaction.commit()
                frost.image=nil
                hasFrost=true
            }
        }
        private var layingOutSurface = false

        private func updateFrost() {
            guard !layingOutSurface else {return}
            let horizontal = contentInset.left > 0.5
            let gap = horizontal ? contentInset.left : contentInset.top
            let visible = gap > 0.5 && zoomScale <= baseScale + 0.001
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            wash.isHidden = !visible
            if visible {
                let edge=min(0.5,Double(gap/max(1,horizontal ? bounds.width : bounds.height)))
                wash.frame=frost.bounds
                wash.startPoint = .zero
                wash.endPoint = horizontal ? CGPoint(x:1,y:0) : CGPoint(x:0,y:1)
                wash.locations=[0,NSNumber(value:edge),NSNumber(value:1-edge),1]
                // Feather only the last few screen points. Never crop the desktop
                // or change the coordinate map, and remove the mask when zoomed.
                let span = horizontal ? contentSize.width : contentSize.height
                let t = min(0.12, min(9,gap*0.55)/max(1,span))
                feather.frame=surface.bounds
                feather.startPoint = .zero
                feather.endPoint = horizontal ? CGPoint(x:1,y:0) : CGPoint(x:0,y:1)
                feather.locations = [0,NSNumber(value:Double(t*0.45)),NSNumber(value:Double(t)),
                                    NSNumber(value:Double(1-t)),NSNumber(value:Double(1-t*0.45)),1]
                if surface.layer.mask !== feather { surface.layer.mask=feather }
            } else if surface.layer.mask != nil { surface.layer.mask=nil }

            guard window != nil, bounds.height > 1, bounds.width > 1 else {
                frostTask?.cancel();frostTask=nil
                return
            }
            // Retain the previous texture while crossing the exact-fit threshold.
            // Render ahead once, so even the first drag already has a backing layer.
            alignFrost()
            scheduleFrost()
        }
        override func didMoveToWindow() {super.didMoveToWindow();updateFrost()}
        let surface = UIImageView()
        private let pointer = CALayer()
        private var pointerPoint: CGPoint?
        private var pointerShape = ""
        private var style = PointerStyle.black
        private var pointerScale:CGFloat = 1
        func configurePointer(_ selection:PointerStyle,scale:CGFloat) {
            let value = min(2,max(0.65,scale))
            guard selection != style || value != pointerScale else {return}
            style = selection; pointerScale = value
            let shape = pointerShape
            pointerShape = ""
            if !shape.isEmpty { renderPointer(shape) }
        }
        func showPointer(_ state: LocalPointer) {
            guard pointerPoint != state.point || pointerShape != state.shape else { return }
            pointerPoint = state.point
            if pointerShape != state.shape {renderPointer(state.shape)}
            else {placePointer()}
        }
        private func renderPointer(_ shape:String) {
                pointerShape = shape
                let icon = style.icon(pointerShape,scale:pointerScale)
                let size = icon.size
                guard let raster=icon.cgImage else{return}
                CATransaction.begin(); CATransaction.setDisableActions(true)
                pointer.contents = raster
                pointer.bounds = CGRect(origin:.zero,size:size)
                pointer.anchorPoint = PointerStyle.hotSpot(shape,image:raster)
                CATransaction.commit()
            placePointer()
        }
        private func placePointer() {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer {CATransaction.commit()}
            pointer.isHidden = pointerPoint == nil || pointerShape == "hidden"
            guard let p = pointerPoint else {return}
            let size = surface.bounds.size
            pointer.position = CGPoint(x:p.x*size.width,y:p.y*size.height)
            let scale = 1/max(0.001,zoomScale)
            pointer.setAffineTransform(CGAffineTransform(scaleX:scale,y:scale))
        }
        let videoLayer=AVSampleBufferDisplayLayer()
        var fitInside=false { didSet { if fitInside != oldValue {lastBounds = .zero;setNeedsLayout()} } }
        var fitEntireScreen=false
        var keyboardFit=KeyboardFit() {
            didSet { if keyboardFit != oldValue {fitDirty=true;setNeedsLayout()} }
        }
        private var fitDirty=false
        var onTap: ((Double, Double) -> Void)?
        var switchDesktop:((String)->Void)?
        private var switched=false
        @objc private func threeFinger(_ pan:UIPanGestureRecognizer) {
            if pan.state == .began {switched=false}
            guard !switched,pan.state == .began || pan.state == .changed || pan.state == .ended else {return}
            let d=pan.translation(in:self)
            guard abs(d.x)>=24,abs(d.x)>abs(d.y) else {return}
            switched=true
            switchDesktop?(d.x<0 ? "→":"←")
        }
        var onScroll: (@MainActor (Double, Double, Int) async -> Bool)?
        private var scrollTask: Task<Void, Never>?
        var precise = false
        private var pending = 0
        private var remoteAnchor: CGPoint?
        private var baseScale: CGFloat = 0
        private var lastBounds = CGSize.zero
        private var imageSpace = CGSize.zero
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            delaysContentTouches = false
            delegate = self
            contentInsetAdjustmentBehavior = .never
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            tintView.frame=frost.bounds
            tintView.autoresizingMask=[.flexibleWidth,.flexibleHeight]
            frost.addSubview(tintView)
            wash.colors=[UIColor.white.withAlphaComponent(0.65).cgColor,UIColor.clear.cgColor,UIColor.clear.cgColor,UIColor.white.withAlphaComponent(0.65).cgColor]
            frost.layer.addSublayer(wash)
            frost.contentMode = .scaleAspectFill
            frost.clipsToBounds=true
            frost.isUserInteractionEnabled=false
            feather.colors=[0.16,0.79,1,1,0.79,0.16].map { UIColor(white:1,alpha:$0).cgColor }
            addSubview(surface);videoLayer.videoGravity = .resize;surface.layer.addSublayer(videoLayer)
            surface.layer.addSublayer(pointer); pointer.isHidden = true
            let once = DesktopTap(target: self, action: #selector(click(_:)))
            once.delaysTouchesBegan = false
            once.delaysTouchesEnded = false
            addGestureRecognizer(once)
            panGestureRecognizer.minimumNumberOfTouches = 2
            panGestureRecognizer.maximumNumberOfTouches = 2
            let spaces=UIPanGestureRecognizer(target:self,action:#selector(threeFinger(_:)))
            spaces.minimumNumberOfTouches=3;spaces.maximumNumberOfTouches=3
            addGestureRecognizer(spaces)
            let remotePan = UIPanGestureRecognizer(target: self, action: #selector(wheel(_:)))
            remotePan.maximumNumberOfTouches = 1
            addGestureRecognizer(remotePan)
            once.require(toFail: remotePan)
            accessibilityIdentifier = "desktop"
            isAccessibilityElement = true
        }
        required init?(coder: NSCoder) { fatalError("Programmatic view") }
        func setFrame(_ image: UIImage) {
            guard surface.image !== image, image.size.height > 0 else { return }
            surface.image = image
            frameChanged()
            if !hasFrost {frost.image=image}
            let aspect = image.size.width / image.size.height
            let oldAspect = imageSpace.width / max(1, imageSpace.height)
            // Reading frames can have fewer pixels than resting frames. Keep the
            // same image coordinates for zoom, tap and drag across that transition.
            if imageSpace == .zero || abs(aspect - oldAspect) > 0.003 {
                imageSpace = image.size
                lastBounds = .zero
                setNeedsLayout()
            }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            let size = imageSpace
            guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return }
            if lastBounds != bounds.size || fitDirty {
                fitDirty=false
                UIView.performWithoutAnimation {
                layingOutSurface=true
                let priorSize = lastBounds
                let priorCenter = CGPoint(x: (contentOffset.x + priorSize.width/2) / max(contentSize.width, 1),
                                          y: (contentOffset.y + priorSize.height/2) / max(contentSize.height, 1))
                let userZoom = priorSize == .zero ? 1 : max(1, zoomScale / max(baseScale, 0.001))
                lastBounds = bounds.size
                // Grow the image with the viewport; preserve its aspect and the user's pan centre.
                let widthScale=bounds.width/size.width
                let heightScale=bounds.height/size.height
                if keyboardFit.progress>0 && keyboardFit.progress<1 {
                    // Interpolate endpoint scales, so a resized preview never
                    // zooms past its target while the keyboard changes height.
                    let start=keyboardFit.start/size.height
                    let from=fitInside ? min(widthScale,start) : fitEntireScreen ? start : max(widthScale,start)
                    let to=min(widthScale,keyboardFit.end/size.height)
                    baseScale=from+(to-from)*keyboardFit.progress
                } else {
                    baseScale = fitInside || keyboardFit.progress==1 ? min(widthScale,heightScale) : fitEntireScreen ? heightScale : max(widthScale,heightScale)
                }
                let scale = baseScale * userZoom
                minimumZoomScale = min(1, baseScale)
                maximumZoomScale = max(2, baseScale * 4)
                if surface.bounds.size != size {
                    zoomScale = 1
                    surface.frame = CGRect(origin: .zero, size: size)
                    contentSize = size
                }
                minimumZoomScale = baseScale
                zoomScale = min(maximumZoomScale, scale)
                centerSurface()
                let x = (priorSize == .zero ? 0.5 : priorCenter.x) * contentSize.width - bounds.width/2
                let y = (priorSize == .zero ? 0.5 : priorCenter.y) * contentSize.height - bounds.height/2
                setContentOffset(CGPoint(x: contentSize.width < bounds.width ? -contentInset.left : min(max(0,x), max(0,contentSize.width-bounds.width)),
                                         y: contentSize.height < bounds.height ? -contentInset.top : min(max(0,y), max(0,contentSize.height-bounds.height))), animated: false)
                layingOutSurface=false
                }
            }
            CATransaction.begin();CATransaction.setDisableActions(true);videoLayer.frame=surface.bounds;CATransaction.commit()
            centerSurface()
        }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { surface }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerSurface() }
        private func centerSurface() {
            placePointer()
            let y = max(0, (bounds.height - contentSize.height) / 2)
            let x = max(0, (bounds.width - contentSize.width) / 2)
            let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if inset != contentInset { contentInset = inset }
            updateFrost()
        }
        @objc private func click(_ g: UITapGestureRecognizer) {
            let p = g.location(in: surface)
            guard surface.bounds.contains(p) else { return }
            let ring = UIView(frame: CGRect(x: 0, y: 0, width: 26, height: 26))
            ring.center = g.location(in: self)
            ring.layer.cornerRadius = 13
            ring.layer.borderWidth = 2
            ring.layer.borderColor = UIColor.white.cgColor
            ring.backgroundColor = UIColor.black.withAlphaComponent(0.35)
            ring.isUserInteractionEnabled = false
            addSubview(ring)
            UIView.animate(withDuration: 0.22, animations: { ring.alpha = 0 }) { _ in ring.removeFromSuperview() }
            onTap?(p.x / surface.bounds.width, p.y / surface.bounds.height)
        }
        func stopScrolling() {
            scrollTask?.cancel()
            pending = 0
        }

        @objc private func wheel(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began {
                remoteAnchor = nil
                let position = gesture.location(in: surface)
                guard surface.bounds.contains(position) else { return }
                remoteAnchor = CGPoint(x: position.x / surface.bounds.width, y: position.y / surface.bounds.height)
                pending = 0
            }
            if gesture.state == .cancelled || gesture.state == .failed { pending = 0; return }
            guard gesture.state == .began || gesture.state == .changed || gesture.state == .ended else { return }
            guard remoteAnchor != nil else {return}
            let distance = gesture.translation(in: self).y
            // Convert the drag to a fraction of the entire window even when zoomed.
            let unit = precise ? max(1, surface.bounds.height * zoomScale) / 10_000 : 12
            let amount = Int(distance / unit)
            guard amount != 0 else { return }
            gesture.setTranslation(CGPoint(x: 0, y: distance - CGFloat(amount) * unit), in: self)
            if pending.signum() != amount.signum() { pending = 0 }
            let limit = precise ? 12_000 : 24
            pending = min(limit, max(-limit, pending + amount))
            guard scrollTask == nil else { return }
            scrollTask = Task { [weak self] in
                guard let self else { return }
                defer { scrollTask = nil }
                while pending != 0 && !Task.isCancelled, let anchor = self.remoteAnchor {
                    let limit = precise ? 12_000 : 10
                    let batch = min(limit, max(-limit, pending))
                    pending -= batch
                    guard await onScroll?(anchor.x, anchor.y, batch) == true else {
                        pending = 0
                        return
                    }
                }
            }
        }
    }
}

private struct RemoteKeyPress:ButtonStyle {
    var changed:(Bool)->Void
    func makeBody(configuration:Configuration)->some View {
        configuration.label.background(configuration.isPressed ? Color.primary.opacity(0.20):.clear,in:RoundedRectangle(cornerRadius:5))
            .scaleEffect(configuration.isPressed ? 0.94:1)
            .onChange(of:configuration.isPressed){_, down in changed(down)}
    }
}
struct PhoneInputBar: View {
    static let height:CGFloat = 54
    @ObservedObject var model: PhoneModel
    var offersVirtualKeyboard = false
    let close: (Bool) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    private var valid: Bool {
        model.online && !model.sending && !text.isEmpty && text.utf8.count <= 4096
    }
    private func submit() {
        guard valid else {return}
        let message = text, state = model.snapshot, target = model.target
        Task { @MainActor in
            guard model.target == target else {return}
            await model.act(.manualText(message),displayed:state)
            if model.error.isEmpty && model.target == target && text == message { text="" }
        }
    }
    var body: some View {
        HStack(spacing:8) {
            Button { focused=false; close(false) } label: {
                Image(systemName:"keyboard.chevron.compact.down")
                    .font(.system(size:19,weight:.medium))
                    .frame(width:44,height:44).contentShape(Rectangle())
            }.accessibilityLabel("收起输入法").accessibilityIdentifier("ime-dismiss")
            if offersVirtualKeyboard {
                Button { focused=false; close(true) } label: {
                    VStack(spacing:2) {
                        Image(systemName:"keyboard").font(.system(size:17,weight:.medium))
                        Text("虚拟键盘").font(.system(size:10,weight:.medium)).lineLimit(1).minimumScaleFactor(0.7)
                    }.frame(width:48,height:44).contentShape(Rectangle())
                }.disabled(!text.isEmpty)
                    .accessibilityLabel("虚拟键盘").accessibilityIdentifier("ime-to-virtual")
            }
            TextField("输入到电脑",text:$text)
                .focused($focused).submitLabel(.send).onSubmit(submit)
                .padding(.horizontal,14).frame(height:40).background(Color(uiColor:.tertiarySystemFill),in:Capsule())
            Button(action:submit) {
                Image(systemName:"arrow.up.circle.fill").font(.system(size:32)).frame(width:44,height:44)
            }.disabled(!valid).accessibilityLabel("输入")
        }.buttonStyle(.plain)
            .foregroundStyle(Color(uiColor:.label))
            .padding(.horizontal,4).frame(height:48)
            .background(Color(uiColor:.secondarySystemBackground),in:Capsule())
            .overlay(Capsule().strokeBorder(Color(uiColor:.separator),lineWidth:0.5).allowsHitTesting(false))
            .padding(.horizontal,6).frame(height:Self.height)
            .task { await Task.yield(); focused=true }
    }
}

enum DirectControlLayout {
    static func rail(_ size:CGSize)->CGFloat {
        guard size.width > size.height,size.width>=360 else{return 0}
        return min(118,max(76,size.width*0.115),(size.width-224)/2)
    }
}

private struct SideControlFace:View {
    // nil is the trackpad. Keep contrast independent of wallpaper and system theme.
    let right:Bool?
    var legendInset:CGFloat=0
    var body:some View {
        let shell=RoundedRectangle(cornerRadius:17,style:.continuous)
        ZStack {
            shell.fill(LinearGradient(colors:[Color(white:0.195),Color(white:0.105)],startPoint:.top,endPoint:.bottom))
            if let right {
                VStack(spacing:6) {
                    ZStack(alignment:.top) {
                        RoundedRectangle(cornerRadius:8).stroke(.white,lineWidth:1.5).frame(width:18,height:25)
                        HStack(spacing:1.5) {
                            ForEach(0..<2,id: \.self) { index in
                                Rectangle().fill(.white.opacity(index == (right ? 1:0) ? 1:0.18))
                            }
                        }.frame(width:13,height:9).clipShape(UnevenRoundedRectangle(topLeadingRadius:6,topTrailingRadius:6)).padding(.top,2.5)
                    }
                    Text(right ? "右键":"左键").font(.system(size:14,weight:.semibold))
                }
            } else {
                VStack(spacing:6) {
                    Image(systemName:"hand.draw").font(.system(size:23,weight:.medium))
                    Text("触摸板").font(.system(size:12,weight:.semibold))
                }.padding(.leading,legendInset)
                VStack {
                    ForEach(0..<2,id: \.self) { i in
                        if i==1 {Spacer(minLength:0)}
                        VStack(spacing:5) {
                            ForEach(0..<3,id: \.self) { _ in
                                HStack(spacing:5){ForEach(0..<5,id: \.self){_ in Circle().frame(width:2,height:2)}}
                            }
                        }.opacity(0.35)
                    }
                }.padding(.vertical,15)
            }
        }.foregroundStyle(.white).overlay(shell.strokeBorder(.white.opacity(0.20),lineWidth:1))
    }
}

struct ManualGlassPad: View {
    @ObservedObject var model:PhoneModel
    @State private var cursor=CGPoint(x:0.5,y:0.5)
    @State private var origin:CGPoint?
    // Queued deltas have no visual state. Mutating them should not redraw every key.
    private final class InputBuffer {
        var button:String?
        var dragging=false
        var workerID=UUID()
        var pulse:Task<Void,Never>?
        var command:PhoneModel.CommandSession?
        var queue: [Gesture] = []
        var worker: Task<Void, Never>?
    }
    @FocusState private var keyboardFocus:Bool
    var acceptsHardwareInput = true
    private var hardwareActive:Bool {
        UIDevice.current.userInterfaceIdiom == .pad && acceptsHardwareInput && keyHeight == nil &&
        phase == .active && model.online && !model.switchingPreview && model.snapshot?.inputEnabled == true
    }

    private func forwardKey(_ key:KeyPress)->KeyPress.Result {
        guard hardwareActive else{return .ignored}
        let special:[KeyEquivalent:String] = [.upArrow:"↑",.downArrow:"↓",.leftArrow:"←",.rightArrow:"→",
            .return:"↩",.delete:"⌫",.escape:"Esc",.tab:"Tab",.space:"space"]
        var parts=[String]()
        if key.modifiers.contains(.command) {parts.append(windowsKeys ? "Win":"⌘")}
        if key.modifiers.contains(.control) {parts.append("⌃")}
        if key.modifiers.contains(.option) {parts.append("⌥")}
        if let name=special[key.key] {
            if key.modifiers.contains(.shift) {parts.append("⇧")}
            enqueue(.manualKey((parts+[name]).joined(separator:"|")))
        } else if !parts.isEmpty {
            let name=String(key.key.character).lowercased()
            guard name.count==1,name.first?.isASCII==true,name != "|" else{return .ignored}
            if key.modifiers.contains(.shift) {parts.append("⇧")}
            enqueue(.manualKey((parts+[name]).joined(separator:"|")))
        } else {
            guard !key.characters.isEmpty,key.characters.rangeOfCharacter(from:.controlCharacters)==nil,
                key.characters.unicodeScalars.allSatisfy({$0.properties.generalCategory != .privateUse}) else{return .ignored}
            enqueue(.manualText(key.characters))
        }
        return .handled
    }
    @State private var input = InputBuffer()
    @State private var heldKey:String?
    @State private var heldSince=Date.distantFuture
    @State private var extended=false
    @AppStorage("stationHaptics") private var haptics=true
    @State private var shift=false
    @AppStorage("pointerGain") private var gain=0.55
    @State private var caps=false
    @State private var mods=Set<String>()
    @State private var commandID:UUID?
    @Environment(\.scenePhase) private var phase
    private func stopCommand() {
        commandID=nil;mods.remove("⌘")
        if let session=input.command {
            input.command=nil
            Task {try? await session.send(.up)}
        }
    }
    private func cancelPad(){
        let release=input.dragging
        input.dragging=false
        input.workerID=UUID()
        input.pulse?.cancel();input.button=nil
        input.worker?.cancel();input.worker=nil;input.queue.removeAll()
        if release, model.online {enqueue(.padRelative("dragUp",0,0))}
        mods.removeAll(); shift=false; caps=false; heldKey=nil
        stopCommand()
    }
    @Environment(\.verticalSizeClass) private var vertical
    var showKeys = true
    var availableDeckHeight:CGFloat?
    var keyHeight:CGFloat?
    var previewPinch:DesktopCanvas.PreviewPinch?
    var direct=false
    var rail:CGFloat=0
    var padExtension:CGFloat=0

    private func press(_ button:String, _ down:Bool) {
        if down {
            guard input.button==nil,!input.dragging,model.online else{return}
            input.button=button
            enqueue(.padRelative(button,0,0))
            input.pulse=Task { @MainActor in
                while !Task.isCancelled {
                    do {try await Task.sleep(for:.milliseconds(500))} catch {return}
                    guard input.button==button else{return}
                    enqueue(.padRelative("dragMove",0,0))
                }
            }
        } else if input.button==button {
            input.pulse?.cancel();input.button=nil
            enqueue(.padRelative("dragUp",0,0))
        }
    }
    @ViewBuilder private func mouseButton(_ right:Bool)->some View {
        let key=right ? "rightDown":"dragDown"
        let canHold=right ? model.snapshot?.supportsRightDrag==true : model.snapshot?.supportsLiveDrag==true
        ZStack {
            SideControlFace(right:right)
            SideContact { down,cancelled in
                if canHold {press(key,down)}
                else if !down && !cancelled && input.button==nil {enqueue(.padRelative(right ? "secondary":"click",0,0))}
            }
        }.accessibilityElement(children:.ignore).accessibilityLabel(right ? "右键":"左键")
        .accessibilityAddTraits(.isButton).accessibilityAction {enqueue(.padRelative(right ? "secondary":"click",0,0))}
    }
    private var macGestures:Bool { model.snapshot?.supportsMacGestures == true || model.snapshot?.hostPlatform == "macos" }
    private var relative:Bool { model.snapshot?.supportsRelativePad == true }
    private func enqueue(_ raw:Gesture) {
        guard model.online else{return}
        let event = model.videoFeed.project(raw)
        if case .padRelative("dragMoveTo",_,_) = event,
           case .padRelative("dragMoveTo",_,_)? = input.queue.last {input.queue.removeLast()}
        if case let .padRelative(kind,dx,dy)=event, (kind=="move" || kind=="wheel" || kind=="dragMove"),
           case let .padRelative(previous,x,y)?=input.queue.last,kind==previous {
            input.queue[input.queue.count-1] = .padRelative(kind,max(-2048,min(2048,x+dx)),max(-2048,min(2048,y+dy)));return
        }
        if case let .click(x,y) = event, case let .pointerMove(px,py)? = input.queue.last,
           x == px && y == py {input.queue.removeLast()}
        if case .pointerMove = event, case .pointerMove? = input.queue.last { input.queue.removeLast() }
        if case .padWheel(let x,let y,let dx,let dy)=event,case .padWheel(_,_,let px,let py)?=input.queue.last {
            input.queue[input.queue.count-1] = .padWheel(x,y,max(-2048,min(2048,dx+px)),max(-2048,min(2048,dy+py)));return
        }
        if case .manualText(let text) = event, case .manualText(let previous)? = input.queue.last,
           previous.utf8.count + text.utf8.count <= 4096 {
            input.queue[input.queue.count-1] = .manualText(previous+text)
            return
        }
        guard input.queue.count<64 else{cancelPad();model.error="输入太快，请稍候再试。";return}
        input.queue.append(event)
        guard input.worker==nil else{return}
        let workerID=input.workerID
        input.worker=Task { @MainActor in
            defer {if workerID==input.workerID {input.worker=nil}}
            while !input.queue.isEmpty && !Task.isCancelled {
                if model.sending {try? await Task.sleep(for:.milliseconds(5));continue}
                let next=input.queue.removeFirst()
                if let (phase,id)=next.commandHold {
                    if phase == .down {input.command=model.commandSession(id)}
                    guard let session=input.command,session.id==id else {
                        input.queue.removeAll();stopCommand();return
                    }
                    do {
                        try await session.send(phase)
                        if Task.isCancelled {
                            Task {try? await session.send(.up)}
                            return
                        }
                        if phase == .up {input.command=nil}
                    } catch {
                        if Task.isCancelled {Task {try? await session.send(.up)};return}
                        input.queue.removeAll();stopCommand()
                        model.error="⌘ 状态未确认，已停止组合键操作。"
                        return
                    }
                    continue
                }
                if next.isPointerMotion || next.isContinuousDelta {
                    if !(await model.padMove(next)) {
                        // Never discard the release when a preceding drag sample failed.
                        input.queue.removeAll { event in
                            if case .padRelative("dragUp", _, _) = event { return false }
                            if event.commandHold != nil {return false}
                            return true
                        }
                    }
                    continue
                }
                if case let .padRelative(kind,_,_)=next, ["dragDown","dragDownTo","rightDown","rightDownTo"].contains(kind) {input.dragging=true}
                await model.act(next,displayed:model.snapshot)
                if workerID==input.workerID,case .padRelative("dragUp",_,_)=next {input.dragging=false}
                guard workerID == input.workerID else { return }
                if !model.error.isEmpty {
                    if input.dragging { cancelPad() }
                    else { input.queue.removeAll();stopCommand() }
                    return
                }
            }
        }
    }
    private func output(_ k:String)->String {
        let a=Array("`1234567890-=[]\\;',./"),b=Array("~!@#$%^&*()_+{}|:\"<>?")
        if shift,let i=a.firstIndex(where:{String($0)==k}) {return String(b[i])}
        return (caps != shift) ? k.uppercased():k
    }
    private func press(_ k:String){
        let repeating=heldKey==k && Date().timeIntervalSince(heldSince)>0.25
        if repeating && (input.worker != nil || !input.queue.isEmpty || model.sending || !model.online) {return}
        if haptics && !repeating {UISelectionFeedbackGenerator().selectionChanged()}
        switch k {
        case "Fn","ABC":extended.toggle();return
        case "⇧":shift.toggle();return
        case "⇪":caps.toggle();return
        case "中/英":enqueue(.manualKey("inputSource"));return
        case "⌘" where model.snapshot?.supportsCommandHold==true:
            guard model.online else{return}
            if let id=commandID {
                commandID=nil;mods.remove(k);enqueue(.command(.up,id))
            } else {
                let id=UUID();commandID=id;mods.insert(k);enqueue(.command(.down,id))
            }
            return
        case "⌘","⌥","⌃","Win":if mods.contains(k){mods.remove(k)}else{mods.insert(k)};return
        default:break
        }
        let letter=k.count==1 && k.first?.isLetter==true
        let uppercase=letter ? caps != shift : shift
        let prefix=["⌃","⌥","⌘","Win"].filter{mods.contains($0)} + (uppercase ? ["⇧"]:[])
        enqueue(.manualKey((prefix+[k]).joined(separator:"|")))
        mods=commandID == nil ? [] : ["⌘"];shift=false
    }
    private var windowsKeyboard:Bool {
        model.snapshot?.hostPlatform == "windows" || (model.snapshot?.hostPlatform == nil && model.snapshot?.supportsManualInput == true && model.snapshot?.supportsMacGestures != true)
    }
    private var windowsKeys:Bool { windowsKeyboard && model.snapshot?.supportsWindowsKeys == true }
    private var modifiers:[String] { windowsKeys ? ["⌃","Win","⌥"] : windowsKeyboard ? ["⌃","⌥"] : ["⌃","⌥","⌘"] }
    private func keyName(_ k:String)->String {
        if k=="↩" {return "Enter"}
        if windowsKeyboard,let name=["⌃":"Ctrl","⌥":"Alt","⇧":"Shift","⇪":"Caps","⌫":"Bksp","space":"Space"][k]{return name}
        return k.count==1 ? output(k):k
    }
    private func row(_ keys:[String],_ height:CGFloat)->some View {
        GeometryReader { g in
            let weights=keys.map{ k -> CGFloat in
                switch k {case "space":return 6;case "⇧":return 2.25;case "↩","⇪","中/英":return 1.85;case "Tab","⌫","⌘","Ctrl","Win","⌃","⌥":return 1.5;default:return 1}
            }
            let unit=max(1,(g.size.width-CGFloat(keys.count-1)*2)/weights.reduce(0,+))
            HStack(spacing:2){ForEach(keys.indices,id:\.self){i in
                let k=keys[i]
                Button{press(k)} label:{
                    Text(keyName(k))
                    .font(.system(size:keyName(k).count>1 || k=="↩" ? 11:16,weight:.medium)).minimumScaleFactor(0.6)
                    .frame(width:unit*weights[i],height:height)
                    .foregroundStyle(k=="⌘" && commandID != nil ? Color.white : Color.primary)
                    .background(k=="⌘" && commandID != nil ? Color.black : Color.primary.opacity((mods.contains(k) || k=="⇧" && shift || k=="⇪" && caps) ? 0.28:0.09),in:RoundedRectangle(cornerRadius:4))
                }.accessibilityLabel(keyName(k)).accessibilityAddTraits(mods.contains(k) ? .isSelected : []).buttonStyle(RemoteKeyPress { down in
                    if down {heldKey=k;heldSince=Date()} else if heldKey==k {heldKey=nil}
                })
                  .buttonRepeatBehavior((k=="space" || k=="⌫" || ["←","→","↑","↓"].contains(k) || k.first?.isLetter == true && k.count==1 || k.first?.isNumber == true) && mods.isEmpty && !shift ? .enabled:.disabled)
            }}
        }.frame(height:height)
    }
    var body:some View {
        let normal:CGFloat = vertical == .compact ? 20:36
        let h = keyHeight ?? min(normal,max(12,((availableDeckHeight ?? 400)-58)/4.8))
        VStack(spacing:3){
            if showKeys && extended {
            row(["Esc"]+(1...12).map{"F"+String($0)},h*0.8)
            row(Array("`1234567890-=").map(String.init)+["⌫"],h)
            row(Array("[]\\;',./").map(String.init)+(windowsKeys ? ["Home","End","Del"]:["Tab"]),h)
            row(["ABC","⇪","⇧"] + modifiers + ["←","↑","↓","→","↩"],h)
            } else if showKeys {
            row(Array("1234567890").map(String.init),h*0.8)
            row(["Tab"]+Array("qwertyuiop").map(String.init),h)
            row(["中/英"]+Array("asdfghjkl;").map(String.init),h)
            row(["⇧"]+Array("zxcvbnm,.").map(String.init)+["⌫"],h)
            row(["Fn"] + (windowsKeyboard ? modifiers : ["⌘"]) + ["space","←","→","↩"],h)
            }
            if keyHeight == nil {
            GeometryReader { g in
                ZStack{
                    Color.clear
                    if previewPinch == nil {
                    RoundedRectangle(cornerRadius:16).fill(.primary.opacity(0.045))
                    Image(systemName:"hand.draw").foregroundStyle(.tertiary)
                    if !relative {Image(systemName:"cursorarrow").position(x:cursor.x*g.size.width,y:cursor.y*g.size.height)}
                    }
                }.overlay {
                    PadTouches(previewPinch:previewPinch,direct:direct,absolute:{kind,p in
                        guard input.button==nil else{return}
                        switch kind {
                        case "tap":enqueue(.click(p.x,p.y))
                        default:enqueue(.padRelative(kind,p.x,p.y))
                        }
                    },hover:{point in
                        guard hardwareActive else{return}
                        cursor=point
                        enqueue(.pointerMove(point.x,point.y))
                    },move:{ d in
                        if direct {return}
                        if relative {enqueue(.padRelative("move",d.x*gain/max(1,g.size.width),d.y*gain/max(160,g.size.height)));return}
                        cursor=CGPoint(x:min(1,max(0,cursor.x+d.x*gain/max(1,g.size.width))),y:min(1,max(0,cursor.y+d.y*gain/max(160,g.size.height))))
                        enqueue(.pointerMove(cursor.x,cursor.y))
                    },wheel:{d in
                        let x=Int(d.x.rounded()),y=Int(d.y.rounded())
                        if x != 0 || y != 0 {enqueue(relative ? .padRelative("wheel",Double(x),Double(y)) : .padWheel(cursor.x,cursor.y,x,y))}
                    },tap:{secondary in guard input.button==nil else{return};enqueue(relative ? .padRelative(secondary ? "secondary":"click",0,0) : (secondary ? .secondaryClick(cursor.x,cursor.y):.click(cursor.x,cursor.y)))},
                    swipe:{dir in enqueue(desktopSwipe(dir,windows:model.snapshot?.hostPlatform=="windows"))},
                    mac:macGestures,
                    zoom:{enqueue(.manualKey((windowsKeyboard ? "⌃":"⌘") + ($0 ? "|=":"|-")))},
                    rotate:{enqueue(.padRotate($0))},
                    lookup:{enqueue(.manualKey("⌃|⌘|d"))},
                    liveDrag:model.snapshot?.supportsLiveDrag == true, phase:{ kind,d in
                        enqueue(.padRelative(kind,d.x*gain/max(1,g.size.width),d.y*gain/max(160,g.size.height)))
                    },drag:{ d in
                        if relative {enqueue(.padRelative("drag",d.x*gain/max(1,g.size.width),d.y*gain/max(160,g.size.height)));return}
                        let end=CGPoint(x:min(1,max(0,cursor.x+d.x*gain/max(1,g.size.width))),y:min(1,max(0,cursor.y+d.y*gain/max(160,g.size.height))))
                        enqueue(.padDrag(cursor.x,cursor.y,end.x,end.y));cursor=end
                    }).padding(.horizontal,rail)
                    if rail>0 {
                        HStack(spacing:0) {
                            ZStack {
                                SideControlFace(right:nil,legendInset:padExtension)
                                SideContact(contact:{_,_ in},movement:{delta in
                                    guard input.button != nil || !input.dragging else{return}
                                    enqueue(.padRelative(input.button==nil ? "move":"dragMove",delta.x*gain/max(160,g.size.width-2*rail-padExtension),delta.y*gain/max(160,g.size.height)))
                                },tap:{if input.button==nil {enqueue(.padRelative("click",0,0))}})
                            }.padding([.vertical,.trailing],4).frame(width:rail+padExtension).accessibilityLabel("侧边触摸板")
                            Spacer(minLength:0)
                            let wheelHeight=min(144,max(44,g.size.height*0.29))
                            let buttonHeight=max(1,(g.size.height-wheelHeight-20)/2)
                            VStack(spacing:6){
                                mouseButton(false).frame(height:buttonHeight)
                                SideWheel(enabled:model.online) { y in
                                    enqueue(relative ? .padRelative("wheel",0,Double(y)) : .padWheel(cursor.x,cursor.y,0,y))
                                }.frame(height:wheelHeight).id(model.snapshot?.instance)
                                mouseButton(true).frame(height:buttonHeight)
                            }.padding(4).frame(width:rail)
                        }.frame(height:g.size.height).onDisappear {
                            if let key=input.button {press(key,false)}
                        }
                    }
                }
            }.id(model.snapshot?.supportsLiveDrag == true).id(macGestures).accessibilityLabel("触摸板")
                .focusable(hardwareActive).focusEffectDisabled().focused($keyboardFocus)
                .onKeyPress(phases:[.down,.repeat],action:forwardKey)
                .onChange(of:hardwareActive,initial:true) {_,enabled in keyboardFocus=enabled}
            }
        }.padding(previewPinch != nil ? 0:10)
        .task(id:commandID) {
            guard let id=commandID else{return}
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(1500))} catch {return}
                guard commandID==id,model.online else{return}
                if !input.queue.contains(where:{$0.commandHold?.0 == .keep}) {enqueue(.command(.keep,id))}
            }
        }
        .onChange(of:phase){_,value in if value != .active {cancelPad()}}
        .onChange(of:model.online){_,value in if !value {cancelPad()}}
        .onChange(of:model.target?.id){_,_ in cancelPad()}
        .onChange(of:model.snapshot?.instance){_,_ in cancelPad()}
        .onDisappear{cancelPad()}
    }
}

struct PadHoldMotion {
    private let origin: CGPoint
    private var previous: CGPoint
    private var travel: CGFloat = 0
    init(at point: CGPoint) { origin = point; previous = point }
    mutating func isSliding(to point: CGPoint) -> Bool {
        travel += hypot(point.x-previous.x,point.y-previous.y)
        previous = point
        return hypot(point.x-origin.x,point.y-origin.y) >= 4 || travel >= 9
    }
}

private struct SideWheel:View {
    var enabled=true
    let scroll:(Int)->Void
    @Environment(\.scenePhase) private var scene
    @State private var offset:CGFloat=0
    @State private var held=false
    @State private var pulse:Task<Void,Never>?
    // Positive wheel deltas scroll up on both hosts. Measure from touch-down.
    static func step(_ distance:CGFloat)->Int {
        let travel=min(1,max(0,(abs(distance)-5)/40))
        guard travel>0 else{return 0}
        return (distance<0 ? 1 : -1)*Int((2+38*travel*travel).rounded())
    }
    private func stop(){
        pulse?.cancel();pulse=nil;held=false;offset=0
    }
    private func move(_ dy:CGFloat){
        guard held,enabled else{return}
        let previous=Self.step(offset)
        offset+=dy
        let next=Self.step(offset)
        if next==0 {pulse?.cancel();pulse=nil;return}
        if previous.signum() != next.signum() {scroll(next)}
        if pulse==nil {
            pulse=Task { @MainActor in
                while !Task.isCancelled {
                    do {try await Task.sleep(for:.milliseconds(33))} catch {return}
                    guard !Task.isCancelled,held else{return}
                    let pixels=Self.step(offset)
                    if pixels != 0 {scroll(pixels)}
                }
            }
        }
    }
    var body:some View {
        let shell=RoundedRectangle(cornerRadius:17,style:.continuous)
        ZStack {
            shell.fill(Color(white:0.12)).overlay(shell.strokeBorder(.white.opacity(0.2)))
            GeometryReader { g in
                let travel=max(0,g.size.height/2-32)
                VStack(spacing:0){
                    Image(systemName:"chevron.up").foregroundStyle(offset < -5 ? Color.mint:.white)
                    Spacer(minLength:0)
                    VStack(spacing:3) {
                        ForEach(0..<3,id: \.self) { i in
                            Capsule().frame(width:i==1 ? 22:16,height:2).opacity(i==1 ? 1:0.65)
                        }
                    }.foregroundStyle(held ? Color.mint:.white)
                    .frame(width:38,height:min(24,g.size.height*0.42))
                    .background(.white.opacity(0.12),in:Capsule())
                    .offset(y:travel*max(-1,min(1,offset/45)))
                    .animation(held ? nil:.spring(duration:0.24,bounce:0.18),value:held)
                    Spacer(minLength:0)
                    Image(systemName:"chevron.down").foregroundStyle(offset > 5 ? Color.mint:.white)
                }.font(.system(size:10,weight:.semibold)).padding(.vertical,min(8,g.size.height*0.06))
                .frame(maxWidth:.infinity,maxHeight:.infinity)
            }.allowsHitTesting(false)
            SideContact(contact:{down,_ in stop();held=down && enabled},movement:{move($0.y)})
        }.accessibilityElement(children:.ignore).accessibilityLabel("滚轮，按住向上或向下推可连续滚动")
        .accessibilityAdjustableAction { direction in scroll(direction == .increment ? 60 : -60) }
        .onChange(of:scene){_,value in if value != .active {stop()}}
        .onChange(of:enabled){_,value in if !value {stop()}}
        .onDisappear{stop()}
    }
}

private struct SideContact:UIViewRepresentable {
    var contact:(Bool,Bool)->Void
    var movement:((CGPoint)->Void)?
    var tap:(()->Void)?
    func makeUIView(context:Context)->ContactView { ContactView() }
    func updateUIView(_ view:ContactView,context:Context){view.owner=self}
    static func dismantleUIView(_ view:ContactView,coordinator:()){view.end(true)}
    final class ContactView:UIView {
        var owner:SideContact?
        private var last:CGPoint?
        private var travel:CGFloat=0
        override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent?){
            last=touches.first?.location(in:self);travel=0
            backgroundColor=UIColor.systemTeal.withAlphaComponent(0.24)
            layer.cornerRadius=17;layer.cornerCurve = .continuous
            layer.borderWidth=1.5;layer.borderColor=UIColor.systemMint.cgColor
            owner?.contact(true,false)
        }
        override func touchesMoved(_ touches:Set<UITouch>,with event:UIEvent?){
            guard let p=touches.first?.location(in:self),let old=last else{return}
            let d=CGPoint(x:p.x-old.x,y:p.y-old.y)
            travel+=hypot(d.x,d.y);last=p
            owner?.movement?(d)
        }
        func end(_ cancelled:Bool) {
            guard last != nil else{return}
            last=nil;backgroundColor = .clear;layer.borderWidth=0
            owner?.contact(false,cancelled)
            if !cancelled && travel<4 {owner?.tap?()}
        }
        override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent?){end(false)}
        override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent?){end(true)}
    }
}

private struct PadTouches:UIViewRepresentable {
    let previewPinch:DesktopCanvas.PreviewPinch?
    var direct:Bool
    var absolute:(String,CGPoint)->Void
    let hover:(CGPoint)->Void
    let move:(CGPoint)->Void, wheel:(CGPoint)->Void, tap:(Bool)->Void, swipe:(String)->Void
    let mac:Bool,zoom:(Bool)->Void,rotate:(Bool)->Void,lookup:()->Void
    var liveDrag:Bool, phase:(String,CGPoint)->Void,drag:(CGPoint)->Void
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeUIView(context:Context)->UIView {
        let v=UIView();v.isMultipleTouchEnabled=true
        let hold=UILongPressGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.hold(_:)));hold.minimumPressDuration=0.32
        if liveDrag {
            let drag=HeldDrag(target:nil,action:nil)
            drag.emit={ [weak coordinator=context.coordinator,weak drag] kind,delta in
                guard let coordinator,let drag else{return}
                if coordinator.pad.direct {
                    if kind=="dragDown" { coordinator.directDrag=coordinator.place("dragDownTo",drag.last,drag.view) }
                    else if coordinator.directDrag {
                        if kind=="dragUp" {coordinator.directDrag=false;coordinator.pad.phase(kind,.zero)}
                        else if delta == .zero {coordinator.pad.phase(kind,.zero)}
                        else {_=coordinator.place("dragMoveTo",CGPoint(x:drag.last.x+delta.x,y:drag.last.y+delta.y),drag.view)}
                    }
                } else {coordinator.pad.phase(kind,delta)}
            }
            v.addGestureRecognizer(drag)
        } else {v.addGestureRecognizer(hold)}
        let pinch=UIPinchGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pinch(_:)));v.addGestureRecognizer(pinch)
        let twist=UIRotationGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.twist(_:)));if mac {v.addGestureRecognizer(twist)}
        let pan=UIPanGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches=2
        do {
            let spaces=SpacePan(target:context.coordinator,action:#selector(Coordinator.space(_:)))
            spaces.minimumNumberOfTouches=3;spaces.maximumNumberOfTouches=4
            spaces.delegate=context.coordinator
            context.coordinator.spaces=spaces
            v.addGestureRecognizer(spaces)
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            pan.allowedScrollTypesMask = .all
            if previewPinch != nil {
                v.addGestureRecognizer(UIHoverGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.hover(_:))))
            }
            let right=UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.secondary))
            right.allowedTouchTypes=[NSNumber(value:UITouch.TouchType.indirectPointer.rawValue)]
            right.buttonMaskRequired = .secondary
            v.addGestureRecognizer(right)
        }
        v.addGestureRecognizer(pan)
        if let drag=v.gestureRecognizers?.compactMap({$0 as? HeldDrag}).first {pan.require(toFail:drag)}
        for n in 1...(mac ? 3:2) {let t=UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.hit(_:)));t.numberOfTouchesRequired=n;t.delaysTouchesBegan=false;t.delaysTouchesEnded=false;v.addGestureRecognizer(t)}
        return v
    }
    func updateUIView(_ view:UIView,context:Context){context.coordinator.pad=self}
    // A second finger can lift and reposition without changing the anchor.
    final class HeldDrag: UIGestureRecognizer {
        var emit: ((String,CGPoint)->Void)?
        private var anchor: UITouch?, steering: UITouch?
        private var origin = CGPoint.zero
        fileprivate var last = CGPoint.zero
        private var timer: Timer?
        private var held = false
        private let feedback = UIImpactFeedbackGenerator(style:.medium)
        private let ring = CAShapeLayer()
        private let holdDuration = 0.32
        private let indicatorDelay = 0.12
        private var motion = PadHoldMotion(at:.zero)
        private func armTimer(_ interval:TimeInterval, repeating:Bool, action:@escaping @MainActor ()->Void) {
            timer?.invalidate()
            let next=Timer(timeInterval:interval,repeats:repeating){ _ in MainActor.assumeIsolated { action() } }
            timer=next
            RunLoop.main.add(next,forMode:.common)
        }
        private func showProgress(at point:CGPoint) {
            guard let view else{return}
            let center=CGPoint(x:min(max(16,point.x),max(16,view.bounds.width-16)),y:max(16,point.y-32))
            ring.path=UIBezierPath(arcCenter:center,radius:11,startAngle:-.pi/2,endAngle:1.5 * .pi,clockwise:true).cgPath
            ring.lineWidth=3
            ring.lineCap = .round
            ring.fillColor=UIColor.systemBackground.withAlphaComponent(0.85).cgColor
            ring.strokeColor=UIColor.label.cgColor
            view.layer.addSublayer(ring)
            let fill=CABasicAnimation(keyPath:"strokeEnd")
            fill.fromValue=0;fill.toValue=1;fill.duration=holdDuration-indicatorDelay
            ring.add(fill,forKey:"hold")
        }
        override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent) {
            guard anchor == nil else {
                if held, steering == nil, touches.count == 1 {
                    steering=touches.first
                    last=steering!.location(in:view)
                } else if !held { finish(); state = .failed }
                return
            }
            guard touches.count == 1, let finger=touches.first else {state = .failed;return}
            anchor=finger
            origin=finger.location(in:view)
            feedback.prepare()
            motion=PadHoldMotion(at:origin)
            armTimer(indicatorDelay,repeating:false){ [weak self] in
                guard let self, state == .possible else { return }
                showProgress(at:origin)
                armTimer(holdDuration-indicatorDelay,repeating:false){ [weak self] in self?.beginDrag() }
            }
        }
        private func beginDrag() {
            guard state == .possible,let anchor else{return}
            last=anchor.location(in:view)
            state = .began
            guard state == .began else{return}
            held=true
            if UserDefaults.standard.object(forKey:"stationHaptics") as? Bool ?? true {feedback.impactOccurred()}
            emit?("dragDown",.zero)
            armTimer(0.6,repeating:true){ [weak self] in self?.emit?("dragMove",.zero) }
        }
        override func touchesMoved(_ touches:Set<UITouch>,with event:UIEvent) {
            guard let finger=steering ?? anchor,touches.contains(finger) else{return}
            let point=finger.location(in:view)
            if !held {
                for sample in event.coalescedTouches(for:finger) ?? [finger] {
                    if motion.isSliding(to:sample.location(in:view)) {
                        finish()
                        state = .failed
                        break
                    }
                }
                return
            }
            emit?("dragMove",CGPoint(x:point.x-last.x,y:point.y-last.y))
            last=point
            state = .changed
        }
        override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent) {
            if let anchor,touches.contains(anchor) { finish();state = state == .possible ? .failed : .ended }
            else if let steering,touches.contains(steering) {self.steering=nil;last=anchor?.location(in:view) ?? last}
        }
        override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent) {finish();state = .cancelled}
        private func finish() {
            timer?.invalidate();timer=nil
            ring.removeAllAnimations();ring.removeFromSuperlayer()
            if held {held=false;emit?("dragUp",.zero)}
        }
        override func reset(){finish();anchor=nil;steering=nil;super.reset()}
    }
    final class SpacePan:UIPanGestureRecognizer {
        private var contacts=Set<UITouch>()
        private(set) var multiple=false
        override func touchesBegan(_ touches:Set<UITouch>,with event:UIEvent){
            if contacts.isEmpty {multiple=false}
            contacts.formUnion(touches);if contacts.count>=3 {multiple=true}
            super.touchesBegan(touches,with:event)
        }
        override func touchesEnded(_ touches:Set<UITouch>,with event:UIEvent){contacts.subtract(touches);super.touchesEnded(touches,with:event)}
        override func touchesCancelled(_ touches:Set<UITouch>,with event:UIEvent){contacts.subtract(touches);super.touchesCancelled(touches,with:event)}
        override func reset(){contacts.removeAll();super.reset()}
    }
    final class Coordinator:NSObject,UIGestureRecognizerDelegate {
        weak var spaces:SpacePan?
        func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith otherGestureRecognizer:UIGestureRecognizer)->Bool {
            gestureRecognizer.view === otherGestureRecognizer.view && (gestureRecognizer === spaces || otherGestureRecognizer === spaces)
        }
        var pad:PadTouches
        init(_ pad:PadTouches){self.pad=pad}
        @MainActor @objc func hover(_ gesture:UIHoverGestureRecognizer){
            guard let surface=pad.previewPinch?.canvas?.surface,gesture.state == .changed || gesture.state == .began else{return}
            let point=gesture.location(in:surface)
            guard surface.bounds.contains(point) else{return}
            pad.hover(CGPoint(x:point.x/surface.bounds.width,y:point.y/surface.bounds.height))
        }
        @objc func secondary(){pad.tap(true)}
        var directDrag=false
        @MainActor func place(_ kind:String,_ p:CGPoint,_ view:UIView?)->Bool {
            guard let surface=pad.previewPinch?.canvas?.surface,let view,view.window != nil,
                  surface.window===view.window else{return false}
            guard let point=DesktopCanvas.contact(p,from:view,surface:surface) else{return false}
            pad.absolute(kind,point)
            return true
        }
        @MainActor @objc func hit(_ t:UITapGestureRecognizer){
            if t.numberOfTouchesRequired==3 {pad.lookup()}
            else if pad.direct && t.numberOfTouchesRequired==1 {_=place("tap",t.location(in:t.view),t.view)}
            else {pad.tap(t.numberOfTouchesRequired==2)}
        }
        var start=CGPoint.zero
        @objc func hold(_ p:UILongPressGestureRecognizer){
            let pt=p.location(in:p.view)
            if p.state == .began {start=pt}
            if p.state == .ended {let d=CGPoint(x:pt.x-start.x,y:pt.y-start.y);if hypot(d.x,d.y)>3 {pad.drag(d)}else{pad.tap(true)}}
        }
        @MainActor @objc func pinch(_ p:UIPinchGestureRecognizer){
            guard spaces?.multiple != true else {return}
            if let preview=pad.previewPinch {preview.apply(p);return}
            if p.state == .changed && (p.scale>1.22 || p.scale<0.82){pad.zoom(p.scale>1);p.scale=1}
        }
        @objc func twist(_ p:UIRotationGestureRecognizer){if spaces?.multiple != true,p.state == .ended,abs(p.rotation)>0.45{pad.rotate(p.rotation>0)}}
        private var wheelRemainder=CGPoint.zero
        var fingers=0, didSwipe=false
        @objc func space(_ p:SpacePan){
            if p.state == .began {didSwipe=false}
            let d=p.translation(in:p.view)
            if !didSwipe,(p.state == .began || p.state == .changed || p.state == .ended),max(abs(d.x),abs(d.y))>=24 {
                didSwipe=true
                pad.swipe(abs(d.x)>abs(d.y) ? (d.x<0 ? "→":"←"):(d.y<0 ? "↑":"↓"))
            }
        }
        @objc func pan(_ p:UIPanGestureRecognizer){
            if p.state == .began {fingers=p.numberOfTouches == 0 ? 2:p.numberOfTouches;wheelRemainder = .zero}
            if p.numberOfTouches>fingers {fingers=p.numberOfTouches;p.setTranslation(.zero,in:p.view)}
            let d=p.translation(in:p.view)
            if spaces?.multiple != true && (p.state == .began || p.state == .changed || p.state == .ended) {
                p.setTranslation(.zero,in:p.view)
                if fingers==1 && d != .zero {pad.move(d)}
                else if fingers==2 {
                    wheelRemainder.x += d.x
                    wheelRemainder.y += d.y
                    let pixels=CGPoint(x:wheelRemainder.x.rounded(.towardZero),y:wheelRemainder.y.rounded(.towardZero))
                    wheelRemainder.x -= pixels.x
                    wheelRemainder.y -= pixels.y
                    if pixels != .zero {pad.wheel(pixels)}
                }
            }
        }
    }
}

@MainActor final class CanvasVideoFeed {
    private weak var canvas:DesktopCanvas.CanvasView?
    private var pointer = LocalPointer()
    func receivePointer(_ sample:PointerSample?) {
        pointer.receive(sample,now:ProcessInfo.processInfo.systemUptime)
        canvas?.showPointer(pointer)
    }
    func sentPointer(_ id: UUID) { pointer.sent(id) }
    func project(_ raw:Gesture) -> Gesture {
        let gesture = pointer.project(raw,now:ProcessInfo.processInfo.systemUptime)
        canvas?.showPointer(pointer)
        return gesture
    }
    private weak var layer:AVSampleBufferDisplayLayer?
    private var latest:CMSampleBuffer?
    private var format:CMVideoFormatDescription?
    private var compressedFormat:CMVideoFormatDescription?
    private var headers:[Data]?
    private var synchronized = false
    private weak var compressedLayer:AVSampleBufferDisplayLayer?

    // Let the display renderer pipeline hardware decoding directly. A new renderer
    // must start with an IDR, even when its dimensions match the previous layer.
    func enqueueVideo(_ frame:DesktopFrame, visible:Bool) -> Bool {
        guard let layer, let bytes=frame.avcPayload else {return false}
        let renderer=layer.sampleBufferRenderer
        if compressedLayer !== layer || renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush()
            synchronized=false
            compressedLayer=layer
        }
        if let sets=frame.avcParameterSets {
            if headers != sets {
                compressedFormat=try? WindowVideoSample.format(sets)
                headers=sets
            }
            synchronized=compressedFormat != nil
        }
        guard synchronized, let compressedFormat,
              let sample=try? WindowVideoSample.make(bytes,format:compressedFormat,captured:frame.sampledAt ?? 0),
              let array=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:true) else {return false}
        let flags=unsafeBitCast(CFArrayGetValueAtIndex(array,0),to:CFMutableDictionary.self)
        let key=visible ? kCMSampleAttachmentKey_DisplayImmediately : kCMSampleAttachmentKey_DoNotDisplay
        CFDictionarySetValue(flags,Unmanaged.passUnretained(key).toOpaque(),Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        renderer.enqueue(sample)
        if visible {canvas?.frameChanged()}
        latest=nil
        layer.isHidden=false
        return true
    }
    @available(iOS 17.4, *)
    func rendererCounts() async -> (total:Int,dropped:Int)? {
        guard let layer, let metrics=await layer.sampleBufferRenderer.videoPerformanceMetrics,
              layer === self.layer else {return nil}
        return (Int(metrics.totalNumberOfFrames),Int(metrics.numberOfDroppedFrames))
    }
    func visibleBuffer()->CVPixelBuffer? {
        guard #available(iOS 17.4,*),let layer,!layer.isHidden,layer.superlayer != nil else{return nil}
        return layer.sampleBufferRenderer.displayedPixelBuffer()
    }
    func displayedImage() -> UIImage? {
        guard #available(iOS 17.4,*), let layer, !layer.isHidden,
              let buffer=layer.sampleBufferRenderer.displayedPixelBuffer() else {return nil}
        return UIImage(ciImage:CIImage(cvPixelBuffer:buffer))
    }
    func attach(_ view:DesktopCanvas.CanvasView){
        let next=view.videoLayer
        canvas=view
        view.showPointer(pointer)
        guard next !== layer else{return}
        layer=next;next.isHidden=latest==nil
        if let latest {next.sampleBufferRenderer.enqueue(latest)}
    }
    func clear(){ receivePointer(nil);synchronized=false;compressedLayer=nil;latest=nil; format=nil;layer?.sampleBufferRenderer.flush();layer?.isHidden=true }
    func show(_ pixels:CVPixelBuffer){
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!,imageBuffer:pixels) {
            var f:CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:pixels,formatDescriptionOut:&f)==noErr else{return}
            format=f
        }
        guard let format else{return}
        var timing=CMSampleTimingInfo(duration:.invalid,presentationTimeStamp:CMClockGetTime(CMClockGetHostTimeClock()),decodeTimeStamp:.invalid)
        var sample:CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:pixels,formatDescription:format,sampleTiming:&timing,sampleBufferOut:&sample)==noErr,let sample else{return}
        if let a=CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:true) {
            let dict=unsafeBitCast(CFArrayGetValueAtIndex(a,0),to:CFMutableDictionary.self)
            CFDictionarySetValue(dict,Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        latest=sample
        guard let layer else{return}
        layer.isHidden=false
        if layer.sampleBufferRenderer.requiresFlushToResumeDecoding {layer.sampleBufferRenderer.flush()}
        layer.sampleBufferRenderer.enqueue(sample)
        canvas?.frameChanged()
    }
}
