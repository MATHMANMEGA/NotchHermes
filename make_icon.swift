import CoreGraphics
import ImageIO
import Foundation

let size = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                    bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

let s = CGFloat(size)

// macOS automatically masks to a rounded rect; draw a full-bleed square.
// Background: vertical gradient, near-black -> dark slate (matches the notch look).
let bgColors = [CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1),
                CGColor(srgbRed: 0.13, green: 0.15, blue: 0.19, alpha: 1)] as CFArray
let grad = CGGradient(colorsSpace: space, colors: bgColors, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: s/2, y: s), end: CGPoint(x: s/2, y: 0), options: [])

// Faint concentric "signal" arcs behind the bubble (echoes the Hermes globe mark)
ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
ctx.setLineWidth(14)
for r: CGFloat in [0.42, 0.30, 0.18] {
    ctx.addArc(center: CGPoint(x: s/2, y: s*0.46), radius: s*r,
               startAngle: .pi*0.15, endAngle: .pi*0.85, clockwise: false)
    ctx.strokePath()
}

// Chat bubble (filled, cream/white) centered slightly above middle
let bubbleRect = CGRect(x: s*0.24, y: s*0.46, width: s*0.52, height: s*0.34)
let bPath = CGMutablePath()
let bw = bubbleRect.width, bh = bubbleRect.height, r = bh/2
bPath.addRoundedRect(in: bubbleRect, cornerWidth: r, cornerHeight: r)
// tail: small triangle bottom-left
let tail = CGMutablePath()
tail.move(to: CGPoint(x: bubbleRect.minX + r*0.9, y: bubbleRect.minY))
tail.addLine(to: CGPoint(x: bubbleRect.minX + r*0.9, y: bubbleRect.minY - s*0.08))
tail.addLine(to: CGPoint(x: bubbleRect.minX + r*1.9, y: bubbleRect.minY))
tail.closeSubpath()

ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.97, blue: 0.94, alpha: 1))
ctx.addPath(bPath); ctx.fillPath()
ctx.addPath(tail); ctx.fillPath()

// Notch tab: a small dark notch cut into the top of the bubble area — the app's signature.
// Draw it as a dark rounded rect overlapping the bubble top edge.
let notch = CGRect(x: s*0.42, y: bubbleRect.maxY - s*0.07, width: s*0.16, height: s*0.09)
ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
let nPath = CGMutablePath()
nPath.addRoundedRect(in: notch, cornerWidth: s*0.03, cornerHeight: s*0.03)
ctx.addPath(nPath); ctx.fillPath()

// Three dots inside bubble (typing indicator)
ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
let dotY = bubbleRect.midY
let dotR = s*0.035
let spacing = s*0.075
for i in -1...1 {
    let rect = CGRect(x: s*0.5 + CGFloat(i)*spacing - dotR, y: dotY - dotR,
                      width: dotR*2, height: dotR*2)
    ctx.addEllipse(in: rect); ctx.fillPath()
}

let img = ctx.makeImage()!
let url = URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL
let dest = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, img, nil)
CGImageDestinationFinalize(dest)
print("icon written")
