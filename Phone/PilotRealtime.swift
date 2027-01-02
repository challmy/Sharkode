import SwiftUI
// Native adaptation of VoiceOrbs ParticlesOrb + OrbPill (amunozdev/voiceorbs).
// MIT License
//
// Copyright (c) 2026 Alexis Munoz
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

enum VoicePhase:Int,CaseIterable {
    case idle,connecting,listening,thinking,speaking,error,disabled
    var sheen:Bool {self == .connecting || self == .thinking}
}

private struct Grain {
    let x,y,z,ring,seed,tone:Double
    static let all:[Grain] = (0..<720).map { n -> Grain in
        let i=Double(n), y=1-i*2/719, a=Double.pi*(3-sqrt(5))*i
        let r=sqrt(max(0,1-y*y))
        func fraction(_ k:Double)->Double {(i*k).truncatingRemainder(dividingBy:1)}
        return Grain(x:cos(a)*r,y:y,z:sin(a)*r,ring:fraction(0.61803398875),
                     seed:fraction(0.7548776662)*2*Double.pi,tone:fraction(0.5436890126))
    }
}

// Keep angular position across state changes. Only the particle view redraws.
private final class Orbit {
    var last=0.0,angle=0.0,t=1.7,level=0.0
    var weights=[Double](repeating:0,count:7)
    func draw(_ context:inout GraphicsContext,size:CGSize,time:Double,phase:VoicePhase,input:Double,reduced:Bool) {
        let dt=min(0.05,max(0,time-last))
        let mix=last==0 || reduced ? 1:1-exp(-dt*9)
        last=time
        for i in weights.indices {weights[i]+=((phase.rawValue==i ? 1:0)-weights[i])*mix}
        let idle=weights[0],ring=weights[1],listen=weights[2],think=weights[3],speak=weights[4],error=weights[5]
        let c=Double(min(size.width,size.height))*0.5
        level+=(max(0,min(1,input))-level)*mix
        if !reduced {
            t+=dt*(1-weights[6]*0.96)
            angle+=dt*2.5*(idle*0.14+ring*0.3+listen*0.55+think*0.32+speak*0.24+error*0.08)*(1+listen*level*1.8)
        }
        let beat=0.5+0.5*sin(t*2.6)
        let pulse=think*0.35+ring*0.06
        let swell=idle*0.04+listen*0.055+speak*0.06
        let breath=idle*0.05+ring*0.02+listen*0.012+(speak+think)*0.01
        let radius=c*0.77*(1+breath*sin(t*1.1)+level*swell-pulse*(0.06+0.12*beat*beat*beat))
        let alpha=idle*0.72+ring*0.8+listen*0.92+think*0.78+speak*0.94+error*0.85+weights[6]*0.45
        let swirl=speak*0.1
        var bins=[Path](repeating:Path(),count:60)
        for (i,g) in Grain.all.enumerated() {
            let twist=angle+swirl*sin(t*1.6)
            let x=g.x*cos(twist)-g.z*sin(twist)
            let z=g.x*sin(twist)+g.z*cos(twist)
            let y=g.y*cos(0.32)-z*sin(0.32)
            let depth=(1+g.y*sin(0.32)+z*cos(0.32))*0.5
            var r=radius
            r*=1+listen*(0.02+level*0.03)*(0.5+0.5*sin(g.y*4.5-t*6.5))
            r*=1-pulse*0.16*(0.4+0.6*beat)*(0.5+0.5*sin(g.ring*6.283+t*3.1))
            let flow=0.5+0.5*sin(g.seed*3-t*3.4)
            r*=1-speak*0.02*flow*flow
            var px=x*r
            var py=y*r
            let limit=max(1,hypot(px,py)/(c*0.95+0.001))
            px/=limit;py/=limit
            if ring>0.001 {
                let a=Double(i)/720*6.283+t*1.75+0.05*sin(t*1.3+g.seed)
                let rr=c*(0.69+0.15*g.ring)*(1+0.05*sin(t+g.seed*1.7))
                px+=(cos(a)*rr-px)*ring
                py+=(sin(a)*rr-py)*ring
            }
            let opacity=(0.12+depth*depth*0.78)*(1-ring)+(0.35+g.tone*0.5)*ring
            let dot=((0.6+depth*1.5)*(1-ring)+(0.75+g.tone*0.9)*ring)*c/49
            let index=Int(g.tone*6)*10+min(9,Int(opacity*10))
            bins[index].addEllipse(in:CGRect(x:c+px-dot,y:c+py-dot,width:dot*2,height:dot*2))
        }
        for i in 0..<60 where !bins[i].isEmpty {
            let k=(Double(i/10)+0.5)/6
            let color=Color(red:(0.94-0.435*k)*(1-error)+error,green:(0.67-0.12*k)*(1-error)+0.27*error,blue:0.98-error*0.63)
            context.fill(bins[i],with:.color(color.opacity(min(1,alpha*(Double(i%10)+0.5)/8))))
        }
    }
}

private struct ParticleVoice:View {
    let phase:VoicePhase
    let level:CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var engine=Orbit()
    var body:some View {
        TimelineView(.animation(paused:reduce || phase == .disabled)){ tick in
            Canvas { ctx,size in
                engine.draw(&ctx,size:size,time:tick.date.timeIntervalSinceReferenceDate,phase:phase,input:Double(level),reduced:reduce || phase == .disabled)
            }
        }.clipShape(Circle()).accessibilityHidden(true)
    }
}

private struct VoiceLine:View {
    let text:String
    let phase:VoicePhase
    let highContrast:Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var appeared=false
    var body:some View {
        HStack(spacing:0) {
            ForEach(Array(text.enumerated()),id:\.offset) { i,ch in
                Text(String(ch)).opacity(appeared || reduce ? 1:0).offset(y:appeared || reduce ? 0:7)
                    .blur(radius:appeared || reduce ? 0:3)
                    .animation(reduce ? nil:.timingCurve(0.2,0.8,0.2,1,duration:0.46).delay(0.08+Double(i)*0.016),value:appeared)
            }
        }.fixedSize().foregroundStyle(Color.primary.opacity(highContrast ? (phase.sheen ? 0.76:1) : (phase.sheen ? 0.46:0.78)))
        .overlay {
            if phase.sheen && !reduce {
                GeometryReader { geo in
                    TimelineView(.animation){tick in
                        let p=tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy:2.35)/2.35
                        LinearGradient(colors:[.clear,.primary,.clear],startPoint:.leading,endPoint:.trailing)
                            .offset(x:geo.size.width*(max(0,min(1,(p-0.12)/0.58))*2-1))
                    }
                }.mask(Text(text).fixedSize())
            }
        }.onAppear{appeared=true}
    }
}

struct VoicePill:View {
    @AppStorage("voiceEffect") private var effect=0
    var orb:Bool
    var level:CGFloat
    var phase:VoicePhase
    var text:String
    var embedded=false
    var standardVoice=false
    var pressed=false
    @Environment(\.colorScheme) private var scheme
    private var blackPill:Bool {standardVoice && !embedded && scheme == .light}
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body:some View {
        let compact=vertical == .compact || embedded
        let diameter:CGFloat=orb ? 46:compact ? 42:56
        if effect != 2 {
            GravityVoice(label:text,phase:phase,power:level,amber:effect==1,orb:orb,embedded:embedded,pressed:pressed)
                .frame(width:orb ? 48 : standardVoice ? (compact ? 148:188):(compact ? 202:250),height:orb ? 48:vertical == .compact ? 50:64)
                .mask {
                    if embedded && !orb {
                        LinearGradient(colors:[.clear,.white,.white,.white,.white,.white,.white,.white,.clear],startPoint:.top,endPoint:.bottom)
                    } else { Color.white }
                }
                .background { if !embedded {
                    if #available(iOS 26.0,*) {
                        Color.clear.glassEffect(.clear.tint(.black.opacity(0.72)).interactive(),in:Capsule())
                            .environment(\.colorScheme,.dark)
                    } else {
                        Capsule().fill(.ultraThinMaterial).environment(\.colorScheme,.dark)
                            .overlay(Capsule().fill(.black.opacity(0.42)))
                    }
                }}
                .clipShape(RoundedRectangle(cornerRadius:embedded && !orb ? 0:100,style:.circular)).contentShape(Capsule())
                .accessibilityElement(children:.ignore).accessibilityLabel(text)
        } else {
        HStack(spacing:compact ? 8:12) {
            ParticleVoice(phase:phase,level:level).frame(width:diameter,height:diameter).transaction{$0.animation=nil;$0.disablesAnimations=true}
            if !orb {
                VoiceLine(text:text,phase:phase,highContrast:standardVoice).id(text)
                    .environment(\.colorScheme,blackPill ? .dark:scheme)
                    .font(.system(size:compact ? 15:18,weight:.medium,design:.rounded))
                    .transition(reduce || standardVoice ? .opacity:.asymmetric(insertion:.opacity,removal:.opacity.combined(with:.offset(y:-8))))
                    .frame(width:standardVoice ? (compact ? 78:108):(compact ? 132:156),height:28,alignment:.center).clipped()
            }
        }
        .fixedSize(horizontal:true,vertical:true)
        .padding(.leading,orb ? 1:5).padding(.trailing,orb ? 1:compact ? 13:21)
        .frame(height:orb ? 48:compact ? 50:64)
        .background {
            if orb { Color.clear } else if blackPill {
                Capsule().fill(.black).shadow(color:.black.opacity(0.12),radius:6,y:3)
            } else if !embedded {Capsule().fill(.ultraThinMaterial).overlay(Capsule().fill(Color.primary.opacity(0.05)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14),lineWidth:1)).shadow(color:.black.opacity(0.09),radius:10,y:5)}}
        .opacity(phase == .disabled ? 0.6:1)

        .contentShape(Capsule()).accessibilityElement(children:.ignore).accessibilityLabel(text)
    }
    }
}

// Keep the original stroke coordinates so the same trajectory works in reverse.
struct GravityInk {
    var dots:[CGPoint]=[]
    var width:CGFloat=0
    var size:CGFloat=0
    init(_ label:String, size:CGFloat) {
        self.size=size
        let font=UIFont.systemFont(ofSize:size,weight:.medium)
        let attrs:[NSAttributedString.Key:Any]=[.font:font,.foregroundColor:UIColor.white]
        let str=label as NSString
        width=ceil(str.size(withAttributes:attrs).width)
        let w=Int(width)+2,h=Int(ceil(font.lineHeight))+2
        guard w>2,w<600 else{return}
        let format=UIGraphicsImageRendererFormat()
        format.scale=1
        let image=UIGraphicsImageRenderer(size:CGSize(width:w,height:h),format:format).image{_ in
            str.draw(at:CGPoint(x:1,y:1),withAttributes:attrs)
        }
        guard let cg=image.cgImage,let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w,space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue),let data=ctx.data else{return}
        ctx.draw(cg,in:CGRect(x:0,y:0,width:w,height:h))
        let a=data.assumingMemoryBound(to:UInt8.self)
        for y in 0..<h {for x in 0..<w where a[y*w+x]>75 {
            dots.append(CGPoint(x:CGFloat(x)-CGFloat(w)/2,y:CGFloat(y)-CGFloat(h)/2))
        }}
    }
}

private struct GravityVoice:View {
    let label:String
    let phase:VoicePhase
    let power:CGFloat
    let amber,orb,embedded:Bool
    var pressed=false
    @State private var burst:Double=0
    @Environment(\.accessibilityReduceMotion) var reduce
    @Environment(\.scenePhase) var scene
    @State private var old:GravityInk?
    @State private var fresh:GravityInk?
    @State private var start:TimeInterval=0
    var body:some View {
        GeometryReader { proxy in
            let font:CGFloat=embedded || proxy.size.height<55 ? 15:18
            TimelineView(.animation(paused:reduce || scene != .active || phase == .disabled)){ tick in
                Canvas { c,s in
                    let now=tick.date.timeIntervalSinceReferenceDate
                    let t=reduce ? 0:now.truncatingRemainder(dividingBy:3600)
                    let elapsed=reduce || phase == .disabled ? 1:max(0,now-start)
                    let unit=embedded && !orb ? min(50,s.height):s.height
                    let x=orb ? s.width/2:unit*0.79
                    let y=s.height/2
                    let center=CGPoint(x:x,y:y)
                    let tint:Color=phase == .error ? .red:amber ? Color(red:1,green:0.65,blue:0.26):Color(red:0.55,green:0.81,blue:1)
                    let release=now-burst
                    let flash=reduce ? 0 : max(0,1-release/0.36)
                    let r:CGFloat=unit*(orb ? 0.193:0.222)*(1+0.11*flash)
                    func disk(_ radius:CGFloat)->Path {Path(ellipseIn:CGRect(x:x-radius,y:y-radius,width:2*radius,height:2*radius))}
                    c.fill(disk(4*r),with:.radialGradient(Gradient(colors:[tint.opacity(0.66),tint.opacity(0.23),.clear]),center:center,startRadius:r*0.85,endRadius:r*3.15))
                    GravityDisk.draw(in:&c,center:center,radius:r,time:t,active:phase == .listening || pressed,amber:amber,compact:orb,tint:tint,power:reduce ? 0:min(1,max(0,power)))
                    if release>=0 && release<0.56 && !reduce {
                        let p=CGFloat(release/0.56)
                        var sparks=Path()
                        for i in 0..<145 {
                            let a=CGFloat(i)*2.399963
                            let speed=1.7+1.6*abs(sin(a*13))
                            let distance=r*(1+speed*(1-pow(1-p,3)))
                            let end=CGPoint(x:x+distance*cos(a),y:y+distance*sin(a)*0.78)
                            sparks.move(to:end)
                            sparks.addLine(to:CGPoint(x:end.x+cos(a)*3*(1-p),y:end.y+sin(a)*3*(1-p)))
                        }
                        c.stroke(sparks,with:.color(tint.opacity(1-p)),lineWidth:0.84)
                        c.stroke(disk(r*(1+2*p)),with:.color(.white.opacity((1-p)*0.65)),lineWidth:1.25*(1-p))
                    }
                    let tx=(x+0.57*unit+s.width-10)/2
                    let room=max(1,s.width-12-x-0.55*unit)
                    if !orb && elapsed<0.64 {
                        if let old {scatter(&c,old,CGFloat(elapsed/0.27),false,center,r,tx,room,tint)}
                        if let fresh {scatter(&c,fresh,CGFloat((elapsed-0.08)/0.52),true,center,r,tx,room,tint)}
                    }
                    c.opacity=1
                    c.stroke(disk(r),with:.color(.white.opacity(0.85)),lineWidth:1.4)
                    c.fill(disk(r),with:.color(.black))
                    if !orb {
                        let line=c.resolve(Text(label).font(.system(size:font,weight:.medium)).foregroundColor(.white))
                        let scale=min(1,room/max(1,line.measure(in:s).width))
                        c.translateBy(x:tx,y:y)
                        c.scaleBy(x:scale,y:scale)
                        c.opacity=min(1,max(0,(elapsed-0.50)/0.14))
                        c.draw(line,at:.zero)
                    }
                }
            }.onChange(of:pressed){was,isDown in
                if was && !isDown && !reduce && phase != .error {burst=Date.timeIntervalSinceReferenceDate}
            }.onChange(of:label){before,after in
                guard !orb && !reduce else{return}
                old=GravityInk(before,size:font)
                fresh=GravityInk(after,size:font)
                start=Date.timeIntervalSinceReferenceDate
            }
        }.opacity(phase == .disabled ? 0.6:1)
    }
    private func scatter(_ c:inout GraphicsContext,_ ink:GravityInk,_ progress:CGFloat,_ returning:Bool,_ center:CGPoint,_ r:CGFloat,_ tx:CGFloat,_ room:CGFloat,_ tint:Color){
        guard progress<1,ink.width>0 else{return}
        let scale=min(1,room/ink.width)
        var light=Path(),ice=Path()
        for (i,d) in ink.dots.enumerated(){
            let seed=CGFloat((i*7919)%997)/997
            let delay=(0.5-d.x/ink.width)*0.35+seed*0.12
            let p=min(1,max(0,((returning ? 1-progress:progress)-delay)/0.53))
            if p>=1 {continue}
            let k=p*p*(3-2*p),a=5.2*k+seed*0.65
            let wave=sin(.pi*k)
            let px=(tx+d.x*scale)*(1-k)+(center.x+r*cos(a))*k
            let py=center.y+d.y*scale*(1-k)-wave*(r*(1+seed)+d.y*0.2)+sin(a)*r*k
            if !returning {
                let angle=CGFloat(i)*2.399963
                let reach=p*p*(5+seed*24)
                let q=(0.55+0.2*seed)*(1-p)
                let dx=tx+d.x*scale+reach*cos(angle)
                let dy=center.y+d.y*scale+reach*sin(angle)
                light.addEllipse(in:CGRect(x:dx-q,y:dy-q,width:q*2,height:q*2))
                continue
            }
            let q=CGFloat(0.48)+seed*0.39
            let box=CGRect(x:px-q,y:py-q,width:q*2,height:q*2)
            if i%3==0{ice.addEllipse(in:box)}else{light.addEllipse(in:box)}
        }
        c.opacity=returning ? min(1,max(0,Double((1-progress)*3.3))):1
        c.fill(ice,with:.color(tint));c.fill(light,with:.color(.white))
    }
}

// Project a rotating, rippled disk. Far and near arcs bend in opposite
// directions around the silhouette. Blur entire depth slices, not individual glyphs.
private enum GravityDisk {
    struct Star {
        var x,y,scale,light:Double
        var glyph:Int
    }
    static func draw(in c:inout GraphicsContext,center:CGPoint,radius r:CGFloat,time t:Double,active:Bool,amber:Bool,compact:Bool,tint:Color,power:CGFloat) {
        let glyphs=amber ? []:Array("0X19S+7:").map{c.resolve(Text(String($0)).font(.system(size:4.4,weight:.semibold,design:.monospaced)).foregroundColor(.white))}
        var layers=[[Star]](repeating:[],count:5)
        let angle = -0.13+(active ? 0.23:0.115)*sin(t*2.45)
        let tilt = 0.112+0.060*sin(t*2.05)
        let aspect=compact ? 0.59:0.93
        let roll=sin(angle),co=cos(angle)
        for ring in 0..<12 {
            let band=Double(ring)/11
            let radius=1.09+2.98*band
            let count=Int(22+band*49)
            let phase=t*(1.48-0.98*band)+Double(ring)*0.23
            for i in 0..<count {
                let theta=Double(i)*2*Double.pi/Double(count)+phase
                let z=radius*sin(theta)
                let perspective=8/(8-z)
                let x=radius*cos(theta)*perspective*aspect+band*(0.51+power*0.22)*sin(t*2.3)
                let edge=abs(x)/(4.25*aspect)
                if edge>=1 {continue}
                let bend=exp(-x*x*0.68)
                let elevation=(0.115+0.08*power)*sin(theta*3+t*2.1+band*4)+0.045*sin(theta*5-t+band*6)
                let arc=(z<0 ? -1.0:1.0)*bend*(0.80+band*0.47)
                let y=(z*tilt+elevation)*perspective+arc
                let dist=hypot(x,y)
                if dist<0.95 {continue}
                let face=cos(theta)
                let energy=pow(max(0,1-band),1.18)
                let sweep=pow(max(0,cos(atan2(y,x)-t*3.1)),6)
                let glow=(0.32+0.62*energy)*(1-edge*edge)*(0.85+0.36*sweep+0.13*power)
                let size=(0.43+0.49*energy)*perspective
                let plane=z < -2.25 ? 0:z < -0.65 ? 1:z < 0.4 ? 2:z < 2.6 ? 3:4
                let fade=compact ? 1:min(1,max(0,(3.28*aspect-x)/1.15))
                let light=fade*glow*(0.91+0.09*face)*[0.58,0.84,0.91,1.0,0.52][plane]
                layers[plane].append(Star(x:x*co-y*roll,y:y*co+x*roll,scale:size,light:light,glyph:(i+ring*3)%8))
            }
        }
        var field=c
        field.translateBy(x:center.x,y:center.y)
        field.blendMode = .plusLighter
        let band=CGRect(x:-3.92*r*aspect,y:-0.64*r,width:7.84*r*aspect,height:1.28*r)
        var flare=field
        flare.rotate(by:.radians(angle))
        flare.scaleBy(x:1,y:0.23)
        flare.fill(Path(ellipseIn: CGRect(x:band.minX,y:band.minX,width:band.width,height:band.width)),with:.radialGradient(Gradient(colors:[tint.opacity(0.9),tint.opacity(0.32),.clear]),center:.zero,startRadius:r*0.7,endRadius:band.width/2))
        let hot=CGPoint(x:r*1.18*cos(t*3.1+angle),y:r*1.18*sin(t*3.1+angle))
        let extent=r*(0.85+0.28*power)
        field.fill(Path(ellipseIn:CGRect(x:hot.x-extent,y:hot.y-extent,width:extent*2,height:extent*2)),with:.radialGradient(Gradient(colors:[.white.opacity(0.54),tint.opacity(0.20),.clear]),center:hot,startRadius:0,endRadius:extent))
        for k in layers.indices {
            var depth=field
            let blur:CGFloat=[0.88,0.37,0.13,0,0.82][k]
            if blur>0 {depth.addFilter(.blur(radius:r*blur/10))}
            depth.drawLayer { layer in
                for dot in layers[k] {
                    let x=r*dot.x,y=r*dot.y
                    layer.opacity=min(1,dot.light)
                    if amber {
                        let q=r*0.107*dot.scale
                        layer.fill(Path(ellipseIn:CGRect(x:x-q,y:y-q,width:q*2,height:q*2)),with:.color(Color(red:1,green:0.78,blue:0.44)))
                    } else {
                        var stamp=layer
                        stamp.translateBy(x:x,y:y)
                        stamp.scaleBy(x:r*dot.scale/12,y:r*dot.scale/12)
                        stamp.draw(glyphs[dot.glyph],at:.zero)
                    }
                }
            }
        }
        for j in 0..<3 {
            let rr=r*(1.01+CGFloat(j)*0.075)
            field.stroke(Path(ellipseIn:CGRect(x:-rr,y:-rr,width:2*rr,height:2*rr)),with:.color(tint.opacity(0.42/Double(j+1))),lineWidth:r*0.09)
        }
    }
}
