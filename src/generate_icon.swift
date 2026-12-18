import AppKit
import CoreGraphics
import Foundation

let outPath = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
let size: CGFloat = 256
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(size),
    pixelsHigh: Int(size),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!

NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
let cg = ctx.cgContext

let canvas = CGRect(x: 0, y: 0, width: size, height: size)
cg.clear(canvas)

// 圆角底座
let bgRect = CGRect(x: 8, y: 8, width: size - 16, height: size - 16)
let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 56, yRadius: 56)

let grad = NSGradient(colors: [
    NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 1.0), // #10B981
    NSColor(calibratedRed: 0.05, green: 0.65, blue: 0.91, alpha: 1.0), // #0EA5E9
])!
grad.draw(in: bgPath, angle: -45)

// 微妙内高光边框
NSColor.white.withAlphaComponent(0.28).setStroke()
bgPath.lineWidth = 3.0
bgPath.stroke()

// 中央简化图片卡片
let cardRect = CGRect(x: 58, y: 66, width: 140, height: 112)
let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 20, yRadius: 20)
NSColor.white.withAlphaComponent(0.96).setFill()
cardPath.fill()

// 卡片内渐变天际色山峰与太阳
let innerRect = cardRect.insetBy(dx: 12, dy: 12)
let innerClip = NSBezierPath(roundedRect: innerRect, xRadius: 11, yRadius: 11)
NSGraphicsContext.saveGraphicsState()
innerClip.addClip()

let skyGrad = NSGradient(colors: [
    NSColor(calibratedRed: 0.85, green: 0.98, blue: 0.94, alpha: 1.0),
    NSColor(calibratedRed: 0.86, green: 0.95, blue: 1.00, alpha: 1.0),
])!
skyGrad.draw(in: innerRect, angle: 90)

// 山峰
let mtn = NSBezierPath()
mtn.move(to: NSPoint(x: innerRect.minX - 4, y: innerRect.minY))
mtn.line(to: NSPoint(x: innerRect.minX + 36, y: innerRect.minY + 46))
mtn.line(to: NSPoint(x: innerRect.minX + 64, y: innerRect.minY + 24))
mtn.line(to: NSPoint(x: innerRect.minX + 90, y: innerRect.minY + 56))
mtn.line(to: NSPoint(x: innerRect.maxX + 4, y: innerRect.minY))
mtn.close()
NSColor(calibratedRed: 0.06, green: 0.68, blue: 0.54, alpha: 0.92).setFill()
mtn.fill()

// 太阳
let sun = NSBezierPath(ovalIn: NSRect(x: innerRect.minX + 18, y: innerRect.maxY - 30, width: 16, height: 16))
NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.22, alpha: 1.0).setFill()
sun.fill()

NSGraphicsContext.restoreGraphicsState()

// 上下向内压缩箭头（白色粗线条）
func drawDownArrow(tipY: CGFloat) {
    let p = NSBezierPath()
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    p.lineWidth = 10
    p.move(to: NSPoint(x: 128, y: tipY + 26))
    p.line(to: NSPoint(x: 128, y: tipY))
    p.move(to: NSPoint(x: 111, y: tipY + 14))
    p.line(to: NSPoint(x: 128, y: tipY))
    p.line(to: NSPoint(x: 145, y: tipY + 14))
    NSColor.white.setStroke()
    p.stroke()
}

func drawUpArrow(tipY: CGFloat) {
    let p = NSBezierPath()
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    p.lineWidth = 10
    p.move(to: NSPoint(x: 128, y: tipY - 26))
    p.line(to: NSPoint(x: 128, y: tipY))
    p.move(to: NSPoint(x: 111, y: tipY - 14))
    p.line(to: NSPoint(x: 128, y: tipY))
    p.line(to: NSPoint(x: 145, y: tipY - 14))
    NSColor.white.setStroke()
    p.stroke()
}

drawDownArrow(tipY: 196)
drawUpArrow(tipY: 48)

NSGraphicsContext.restoreGraphicsState()

let pngData = rep.representation(using: .png, properties: [:])!
try pngData.write(to: URL(fileURLWithPath: outPath))
print("ICON_GENERATED:", outPath, pngData.count, "bytes")
