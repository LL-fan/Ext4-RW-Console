// Vector artwork for the drive and application icon. Rendered only at build time.
import AppKit
import CoreGraphics
import CoreText

let output=URL(fileURLWithPath:CommandLine.arguments[1])
let srgb=CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ value: UInt32, _ opacity: Double=1)->CGColor {
    CGColor(colorSpace:srgb, components:[CGFloat(value>>16)/255,CGFloat((value>>8)&255)/255,CGFloat(value&255)/255,opacity])!
}
func box(_ x:Double,_ y:Double,_ width:Double,_ height:Double,_ radius:Double)->CGPath {
    CGPath(roundedRect:CGRect(x:x,y:y,width:width,height:height),cornerWidth:radius,cornerHeight:radius,transform:nil)
}
func draw(_ c:CGContext, _ path:CGPath,_ colors:[UInt32],_ a:CGPoint,_ b:CGPoint,_ stops:[CGFloat]?=nil) {
    c.saveGState()
    c.addPath(path); c.clip()
    let g=CGGradient(colorsSpace:srgb,colors:colors.map{color($0)} as CFArray,locations:stops)!
    c.drawLinearGradient(g,start:a,end:b,options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
    c.restoreGState()
}
func fill(_ c:CGContext,_ p:CGPath,_ ink:CGColor){
    c.setFillColor(ink); c.addPath(p); c.fillPath()
}
func stroke(_ c:CGContext, _ p:CGPath, _ ink:CGColor,_ size:Double){
    c.setStrokeColor(ink); c.setLineWidth(size); c.addPath(p); c.strokePath()
}
func disk(_ c:CGContext, _ large: Bool) {
    // A small, solid-state drive in orthographic projection.
    let width=148.0, depth=142.0
    func plate(_ z:Double,_ inset:Double=0)->CGPath {
        var t=CGAffineTransform(a:0.886,b:0.288,c:-0.504,d:0.535,tx:86,ty:10+z)
        return box(inset,inset,width-2*inset,depth-2*inset,19-inset*0.8).copy(using:&t)!
    }
    c.saveGState()
    c.setShadow(offset:CGSize(width:0,height:9),blur:16,color:color(0x00112a,0.38))
    fill(c,plate(38),color(0x193056,0.38))
    c.restoreGState()
    func edge(_ bottom:Double, _ top:Double, _ shades:[UInt32]) {
        // Horizontal face divisions follow the curved edges of the casing.
        let p=CGMutablePath()
        for z in stride(from:bottom,through:top,by:-0.55) {p.addPath(plate(z))}
        p.addPath(plate(top))
        draw(c,p,shades,CGPoint(x:18,y:0),CGPoint(x:211,y:0),[0,0.09,0.56,0.667,0.728,0.79,0.96,1])
    }
    edge(42,39,[0x152943,0x0a1425,0x142640,0x284264,0x132443,0x101a2f,0x162943,0x40597e])
    edge(39,25,[0x3c526c,0x192a42,0x243751,0x3f546b,0x182b43,0x0d192e,0x20334d,0x425576])
    edge(25,22,[0x122638,0x07132b,0x071328,0x1c3450,0x0c1a33,0x030f23,0x09162d,0x1e3353])
    edge(22,20,[0xa9c3df,0x66809e,0xa6b6c9,0xc1d4ee,0x839bb4,0x3e526f,0x526d8b,0x8ca8c2])
    edge(20,2,[0xd7e4fb,0x99acc8,0xb8c9dd,0xe9f6ff,0x92a7c5,0x506684,0x6e88a7,0xb2c5db])
    edge(2,0,[0xf0f9ff,0xcfe2f8,0xf6fbff,0xf6fbff,0xe3ecf8,0x8da5c0,0xaecced,0xf2f7ff])
    draw(c,plate(0),[0xc9d9ed,0xf3faff,0xc2d1e6,0x95b1d6],.init(x:48,y:13),.init(x:181,y:118),[0,0.35,0.75,1])
    stroke(c,plate(0,0.7),color(0xffffff,0.83),0.9)
    stroke(c,plate(0,3.0),color(0x627f9c,0.27),0.5)
    c.saveGState()
    c.concatenate(CGAffineTransform(a:0.886,b:0.288,c:-0.504,d:0.535,tx:86,ty:10))
    for (x,y) in [(16.0,16.0),(132,16),(16,126),(132,126)] {
        fill(c,box(x-2.6,y-1.7,5.2,5.2,2.6),color(0xffffff,0.85))
        draw(c,box(x-2.6,y-2.6,5.2,5.2,2.6),[0x556b88,0xc7d5e9],.init(x:x,y:y-3),.init(x:x,y:y+2.5))
        fill(c,box(x-1.4,y-0.3,2.8,0.6,0.3),color(0x536781))
    }
    func marking(_ y:Double,_ tint:UInt32) {
        c.saveGState()
        c.translateBy(x:74,y:y)
        c.scaleBy(x:1,y:-1)
        let type=NSFont.systemFont(ofSize:large ? 51 : 43,weight:.bold)
        let text=NSAttributedString(string:"ext4", attributes:[.font:type,.kern:-1.9,.foregroundColor:NSColor(cgColor:color(tint))!])
        let line=CTLineCreateWithAttributedString(text)
        let w=CTLineGetTypographicBounds(line,nil,nil,nil)
        c.textMatrix = .identity
        c.textPosition = CGPoint(x:-w/2,y:0)
        CTLineDraw(line,c)
        c.restoreGState()
    }
    marking(87,0xffffff)
    marking(85.3,0x324c71)
    c.restoreGState()
    c.saveGState()
    c.concatenate(.init(a:0.886,b:0.288,c:0,d:1,tx:14.45,ty:86))
    fill(c,box(19,7,110,6.7,3),color(0xf6fdff,0.6))
    fill(c,box(19,6,110,6.5,3),color(0x2f4762))
    fill(c,box(20,7.3,108,3.9,1.95),color(0x0d192d))
    let light=box(26,8,22,2.7,1.35)
    c.setShadow(offset:.zero,blur:6,color:color(0x02fff0))
    fill(c,light,color(0x51fff1)); fill(c,box(26,8.3,22,1.3,0.6),color(0xe6fffc))
    c.restoreGState()
    c.saveGState()
    c.concatenate(.init(a:-0.504,b:0.535,c:0,d:1,tx:217.1,ty:52.6))
    for x in stride(from:35.0,to:110.0,by:6.0) {
        fill(c,box(x,6.7,2.4,9,1.2),color(0xc6ddff,0.35))
        fill(c,box(x,5.7,2.4,9,1.2),color(0x273e58))
    }
    c.restoreGState()
}
func generate(_ size:Int,_ icon:Bool,_ path:URL) throws {
    let w=size,h=icon ? size : size*196/232
    let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:srgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.translateBy(x:0,y:Double(h))
    c.scaleBy(x:CGFloat(w)/232,y:-CGFloat(w)/232)
    if icon {
        let shell=box(14,14,204,204,47)
        c.saveGState()
        c.setShadow(offset:CGSize(width:0,height:4),blur:8,color:color(0x000a1e,0.35))
        fill(c,shell,color(0x153d96))
        c.restoreGState()
        draw(c,shell,[0x42ccff,0x2365f0,0x0a37a0,0x132461],.init(x:48,y:10),.init(x:184,y:218))
        stroke(c,shell,color(0xffffff,0.43),1.5)
        c.translateBy(x:21,y:43)
        c.scaleBy(x:0.82,y:0.82)
    }
    disk(c,icon)
    let image=NSBitmapImageRep(cgImage:c.makeImage()!)
    try image.representation(using:.png,properties:[:])!.write(to:path)
}
try generate(928,false,output.appendingPathComponent("Drive.png"))
let icons=output.appendingPathComponent("Ext4.iconset")
try FileManager.default.createDirectory(at:icons,withIntermediateDirectories:true)
for n in [16,32,128,256,512] {
    for scale in [1,2] {
        let suffix=scale==1 ? "" : "@2x"
        try generate(n*scale,true,icons.appendingPathComponent("icon_\(n)x\(n)\(suffix).png"))
    }
}
