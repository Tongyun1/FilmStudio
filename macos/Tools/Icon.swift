import AppKit
let out = URL(fileURLWithPath:CommandLine.arguments[1])
for point in [16,32,128,256,512] {
    for density in 1...2 {
        let pixels = point*density, scale = CGFloat(pixels)/1024
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:bitmap)!
        NSGraphicsContext.current!.cgContext.scaleBy(x:scale,y:scale)
        let tile = NSBezierPath(roundedRect:NSRect(x:76,y:76,width:872,height:872),xRadius:196,yRadius:196)
        NSGradient(starting:NSColor(srgbRed:0.08,green:0.34,blue:0.38,alpha:1),ending:NSColor(srgbRed:0.025,green:0.09,blue:0.16,alpha:1))!.draw(in:tile,angle:-75)
        let mint = NSColor(srgbRed:0.35,green:0.97,blue:0.81,alpha:1)
        mint.setFill()
        let body = NSBezierPath(roundedRect:NSRect(x:227,y:243,width:570,height:354),xRadius:58,yRadius:58)
        body.fill()
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by:226,yBy:612);transform.rotate(byDegrees:10);transform.concat()
        NSColor.white.setFill()
        NSBezierPath(roundedRect:NSRect(x:0,y:0,width:570,height:96),xRadius:23,yRadius:23).fill()
        NSColor(srgbRed:0.05,green:0.2,blue:0.24,alpha:1).setFill()
        for start in [98,244,390] {
            let x = CGFloat(start)
            let slice = NSBezierPath()
            slice.move(to:.init(x:x,y:0));slice.line(to:.init(x:x+62,y:0));slice.line(to:.init(x:x+117,y:96));slice.line(to:.init(x:x+55,y:96));slice.close();slice.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor(srgbRed:0.04,green:0.18,blue:0.22,alpha:1).setFill()
        let play = NSBezierPath()
        play.move(to:.init(x:450,y:316));play.line(to:.init(x:450,y:524));play.line(to:.init(x:625,y:420));play.close();play.fill()
        let path = "icon_\(point)x\(point)"+(density == 2 ? "@2x":"")+".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:out.appendingPathComponent(path))
    }
}
