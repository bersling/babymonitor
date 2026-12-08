// Renders the app icon: a crescent moon on a night sky, with sound waves.
//   swift make-icon.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024.0
let space = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!

func colour(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
	CGColor(colorSpace: space, components: [r, g, b, a])!
}

// sky: deep indigo, a little lighter at the top
let sky = CGGradient(colorsSpace: space, colors: [colour(0.16, 0.15, 0.42), colour(0.07, 0.06, 0.20)] as CFArray,
                     locations: [0, 1])!
ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: size), end: CGPoint(x: 0, y: 0), options: [])

// moon: a disc with a second, offset disc cut out of it
let moon = colour(1.0, 0.86, 0.55)
let centre = CGPoint(x: size * 0.40, y: size * 0.50)
let radius = size * 0.27
ctx.saveGState()
ctx.addArc(center: centre, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.clip()
ctx.addRect(CGRect(x: 0, y: 0, width: size, height: size))
ctx.addArc(center: CGPoint(x: centre.x + size * 0.13, y: centre.y + size * 0.10), radius: size * 0.23,
           startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.setFillColor(moon)
ctx.fillPath(using: .evenOdd)
ctx.restoreGState()

// sound waves to the right of the moon
ctx.setStrokeColor(moon)
ctx.setLineCap(.round)
ctx.setLineWidth(size * 0.035)
for (i, r) in [0.33, 0.41, 0.49].enumerated() {
	ctx.setAlpha(0.9 - Double(i) * 0.25)
	ctx.addArc(center: centre, radius: size * r, startAngle: -0.45, endAngle: 0.25, clockwise: false)
	ctx.strokePath()
}
ctx.setAlpha(1)

// a few stars
ctx.setFillColor(colour(1, 1, 1, 0.8))
for (x, y, r) in [(0.18, 0.82, 0.012), (0.80, 0.84, 0.016), (0.70, 0.18, 0.010), (0.26, 0.20, 0.009)] {
	ctx.fillEllipse(in: CGRect(x: size * (x - r), y: size * (y - r), width: size * r * 2, height: size * r * 2))
}

let url = URL(fileURLWithPath: "BabyMonitor/Assets.xcassets/AppIcon.appiconset/icon.png")
let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
CGImageDestinationFinalize(dest)
print("wrote \(url.path)")
