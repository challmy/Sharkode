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
    var orb:Bool
    var level:CGFloat
    var phase:VoicePhase
    var text:String
    var embedded=false
    var standardVoice=false
    @Environment(\.colorScheme) private var scheme
    private var blackPill:Bool {standardVoice && !embedded && scheme == .light}
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body:some View {
        let compact=vertical == .compact || embedded
        let diameter:CGFloat=orb ? 46:compact ? 42:56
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
