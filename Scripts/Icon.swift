// Build-time vector artwork. Only the finished icns is bundled.
import AppKit

let folder = URL(fileURLWithPath:CommandLine.arguments[1])
func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed:CGFloat((rgb >> 16) & 255)/255, green:CGFloat((rgb >> 8) & 255)/255,
            blue:CGFloat(rgb & 255)/255, alpha:1)
}
for dim in [16,32,128,256,512] {
    for retina in [false,true] {
        let side = dim * (retina ? 2 : 1)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:side,pixelsHigh:side,bitsPerSample:8,
                                      samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
                                      bytesPerRow:0,bitsPerPixel:0)!
        let graphics = NSGraphicsContext(bitmapImageRep:bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let cg = graphics.cgContext
        cg.scaleBy(x:CGFloat(side)/1024,y:CGFloat(side)/1024)
        let border = NSBezierPath(roundedRect:NSRect(x:100,y:100,width:824,height:824),xRadius:196,yRadius:196)
        cg.saveGState()
        cg.setShadow(offset:CGSize(width:0,height:-13),blur:20,color:NSColor.black.withAlphaComponent(0.30).cgColor)
        color(0x132D3C).setFill()
        border.fill()
        cg.restoreGState()
        cg.saveGState()
        border.addClip()
        cg.setShouldAntialias(false)
        for band in 0..<128 {
            let t = CGFloat(band) / 127
            NSColor(srgbRed:(8+14*t)/255,green:(26+33*t)/255,blue:(47+27*t)/255,alpha:1).setFill()
            cg.fill(CGRect(x:99,y:99 + CGFloat(band)*6.5,width:826,height:7))
        }
        cg.restoreGState()
        NSColor.white.withAlphaComponent(0.14).setStroke()
        border.lineWidth = 4
        border.stroke()
        func arc(_ radius: CGFloat, width: CGFloat, from: CGFloat, to: CGFloat, tint: NSColor) {
            let path = NSBezierPath()
            path.appendArc(withCenter:NSPoint(x:503,y:523),radius:radius,startAngle:from,endAngle:to,clockwise:false)
            path.lineWidth = width
            path.lineCapStyle = .round
            tint.setStroke()
            path.stroke()
        }
        arc(250,width:76,from:0,to:360,tint:color(0x314E60))
        arc(250,width:76,from:78,to:365,tint:color(0xE6F6FC))
        arc(144,width:60,from:0,to:360,tint:color(0x22495A))
        arc(144,width:60,from:90,to:293,tint:color(0x35E2BC))
        let hand = NSBezierPath()
        hand.move(to:NSPoint(x:566,y:458))
        hand.line(to:NSPoint(x:747,y:277))
        hand.lineWidth = 73
        hand.lineCapStyle = .round
        color(0x35E2BC).setStroke()
        hand.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(dim)x\(dim)" + (retina ? "@2x" : "") + ".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name))
    }
}
