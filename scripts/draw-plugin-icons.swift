#!/usr/bin/env swift
// Draws the icons of the preinstalled plug-ins (App/PreinstalledPlugins/*/icon.png) and of the sample, in the app
// icon's manner: one colour, white shapes. Run it from the repository's top: swift scripts/draw-plugin-icons.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let side: CGFloat = 240

func colour(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

/// A browser window with `draw`'s shape in its page. The origin is at the top left.
func icon(_ hex: UInt32, _ path: String, draw: (CGContext) -> Void) {
    let context = CGContext(data: nil, width: Int(side), height: Int(side), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.translateBy(x: 0, y: side)
    context.scaleBy(x: 1, y: -1)
    let ground = colour(hex), white = colour(0xFFFFFF)
    context.setFillColor(ground)
    context.fill(CGRect(x: 0, y: 0, width: side, height: side))
    context.setFillColor(white)
    context.addPath(CGPath(roundedRect: CGRect(x: 34, y: 46, width: 172, height: 148), cornerWidth: 26, cornerHeight: 26, transform: nil))
    context.fillPath()
    // The bar's buttons, and the line below them.
    context.setFillColor(ground)
    for x in [58, 78, 98] as [CGFloat] { context.fillEllipse(in: CGRect(x: x - 6, y: 58, width: 12, height: 12)) }
    context.fill(CGRect(x: 34, y: 80, width: 172, height: 8))
    context.setStrokeColor(ground)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setLineWidth(16)
    draw(context)
    let file = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(file, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(file) else { fatalError("cannot write \(path)") }
}

icon(0x1478F0, "App/PreinstalledPlugins/webdownload/icon.png") { context in
    context.move(to: CGPoint(x: 120, y: 106))
    context.addLine(to: CGPoint(x: 120, y: 168))
    context.move(to: CGPoint(x: 93, y: 142))
    context.addLine(to: CGPoint(x: 120, y: 169))
    context.addLine(to: CGPoint(x: 147, y: 142))
    context.strokePath()
}

icon(0xE0365F, "App/PreinstalledPlugins/web-media/icon.png") { context in
    context.move(to: CGPoint(x: 104, y: 114))
    context.addLine(to: CGPoint(x: 104, y: 166))
    context.addLine(to: CGPoint(x: 146, y: 140))
    context.closePath()
    context.drawPath(using: .fillStroke)
}

icon(0x7A4FE0, "Samples/indium-plugin-hello/icon.png") { context in
    for (tip, back) in [(68, 90), (172, 150)] as [(CGFloat, CGFloat)] {
        context.move(to: CGPoint(x: back, y: 116))
        context.addLine(to: CGPoint(x: tip, y: 140))
        context.addLine(to: CGPoint(x: back, y: 164))
    }
    context.move(to: CGPoint(x: 125, y: 112))
    context.addLine(to: CGPoint(x: 115, y: 168))
    context.strokePath()
}
