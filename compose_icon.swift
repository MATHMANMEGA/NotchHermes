import AppKit
import CoreGraphics
import ImageIO
import Foundation

// v5: Rebuild the icon deterministically:
//   1. Start from the original Hermes icon (keeps its black background + corner alpha).
//   2. Black out the whole interior (rgb=0, keep alpha) — girl removed.
//   3. Stamp ONLY the girl's pixels (luminance > T) shifted straight down by dy.
//   4. Draw the notch image centered in the freed top space.
let size = 1024
let notchPath = CommandLine.arguments[1]
let hermesPath = CommandLine.arguments[2]
let outPath = CommandLine.arguments[3]
let dy = 210          // px the girl is pushed down (her bottom crops off the canvas)
let T: Int = 30       // luminance threshold: above = girl/glow pixel

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let s = CGFloat(size)

guard let hermesNS = NSImage(contentsOfFile: hermesPath),
      let hermes = hermesNS.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("no hermes icon")
}

// Source buffer
let rctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                     bytesPerRow: 0, space: space,
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
rctx.draw(hermes, in: CGRect(x: 0, y: 0, width: s, height: s))
let src = rctx.data!.bindMemory(to: UInt8.self, capacity: size*size*4)

// Output buffer: start from the original (corner alpha), then black interior
let octx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                     bytesPerRow: 0, space: space,
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
octx.draw(hermes, in: CGRect(x: 0, y: 0, width: s, height: s))
let out = octx.data!.bindMemory(to: UInt8.self, capacity: size*size*4)

// 1) black out everything (keep alpha channel for corner shape)
for i in 0..<(size*size) {
    let o = i * 4
    out[o] = 0; out[o+1] = 0; out[o+2] = 0
}

// 2) stamp girl pixels shifted down by dy (buffer row 0 = image top)
for y in dy..<size {
    for x in 0..<size {
        let so = ((y - dy) * size + x) * 4
        guard src[so+3] > 40 else { continue }
        let lum = (Int(src[so]) + Int(src[so+1]) + Int(src[so+2])) / 3
        if lum > T {
            let oo = (y * size + x) * 4
            out[oo] = src[so]; out[oo+1] = src[so+1]
            out[oo+2] = src[so+2]; out[oo+3] = src[so+3]
        }
    }
}

let composed = octx.makeImage()!

// 3) notch centered near the top (CG y-up)
let fctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                     bytesPerRow: 0, space: space,
                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
fctx.interpolationQuality = .high
fctx.draw(composed, in: CGRect(x: 0, y: 0, width: s, height: s))
guard let notchNS = NSImage(contentsOfFile: notchPath),
      let notch = notchNS.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("no notch image")
}
let nw: CGFloat = 500
let nh = nw * CGFloat(notch.height) / CGFloat(notch.width)
let nx = (s - nw) / 2
let ny = s - 40 - nh
fctx.draw(notch, in: CGRect(x: nx, y: ny, width: nw, height: nh))

let img = fctx.makeImage()!
let url = URL(fileURLWithPath: outPath) as CFURL
let dest = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, img, nil)
CGImageDestinationFinalize(dest)

// 4) verify with region brightness stats (buffer row 0 = image top)
func bandBrightness(_ buf: UnsafeMutablePointer<UInt8>, _ y0: Int, _ y1: Int) -> Double {
    var sum = 0.0, n = 0.0
    for y in y0..<y1 {
        for x in 0..<size {
            let o = (y * size + x) * 4
            if buf[o+3] > 40 { sum += Double((Int(buf[o]) + Int(buf[o+1]) + Int(buf[o+2])) / 3); n += 1 }
        }
    }
    return n > 0 ? sum / n : -1
}
print(String(format: "top band (rows 0-209)   avg lum: %.1f  (want ~0, black)", bandBrightness(out, 0, dy)))
print(String(format: "mid band  (rows 300-500) avg lum: %.1f  (want high, girl torso)", bandBrightness(out, 300, 500)))
print(String(format: "low band  (rows 700-900) avg lum: %.1f  (want high, girl lower)", bandBrightness(out, 700, 900)))
var notchLum = 0.0; var notchN = 0.0
for y in 0..<dy { for x in 262..<762 { let o=(y*size+x)*4; if out[o+3]>40 { notchLum += Double((Int(out[o])+Int(out[o+1])+Int(out[o+2]))/3); notchN += 1 } } }
print(String(format: "top band center          avg lum: %.1f  (want >0: notch outline)", notchN > 0 ? notchLum/notchN : -1))
print("composed icon written to \(outPath)")
