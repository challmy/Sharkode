"""Exercise the shipped ImageIO path with synthetic window pixels, never real screen content."""
from pathlib import Path
import subprocess
import tempfile

wire=Path("Mac/Pilot/Bailian.swift").read_text().split("import SwiftUI")[0]
check=r"""
import AppKit

func check(_ width:Int,_ height:Int,_ busy:Bool) {
    let canvas=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
                         space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    var seed:UInt32=0xDAFB
    let pixels=canvas.data!.assumingMemoryBound(to:UInt32.self)
    for i in 0..<(width*height) {
        seed=seed &* 1664525 &+ 1013904223
        pixels[i]=busy ? (seed >> 8) | 0xff000000 : 0xff664422
    }
    let source=canvas.makeImage()!
    let input=NSBitmapImageRep(cgImage:source)
    let legacy=input.representation(using:.jpeg,properties:[.compressionFactor:0.77])!
    let png=input.representation(using:.png,properties:[:])!
    guard let encoded=LiveWire.screenJPEG(png),let wire=LiveWire.jpegPayload(encoded),
          let decoded=NSBitmapImageRep(data:encoded) else{fatalError("no frame")}
    precondition(encoded.starts(with:[0xff,0xd8]) && encoded.count<=190000 && wire.utf8.count<=256000)
    let w=decoded.pixelsWide,h=decoded.pixelsHigh
    precondition(w<=min(width,1280) && h<=min(height,1080))
    precondition(abs(w*height-h*width)<=max(width,height))
    if busy && width>=1280 && height>=720 {precondition(legacy.count>190000)}
    print("PASS",width,height,busy ? "noise":"flat",legacy.count,"->",w,h,encoded.count)
}
for pair in [(1280,832),(1512,982),(3840,2160),(982,1512),(1280,1280),(512,320)] {
    autoreleasepool{check(pair.0,pair.1,true)}
}
check(1280,832,false)
precondition(LiveWire.screenJPEG(Data())==nil)
precondition(LiveWire.screenJPEG(Data([1,2,3]))==nil)
check(512,320,false)
"""
with tempfile.TemporaryDirectory() as tmp:
    script=Path(tmp)/"test.swift"
    script.write_text(wire+check)
    exe=Path(tmp)/"check"
    subprocess.run(["swiftc","-O",str(script),"-o",str(exe)],check=True)
    subprocess.run([str(exe)],check=True)
