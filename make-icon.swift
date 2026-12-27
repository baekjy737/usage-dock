// 앱 아이콘 AppIcon.icns를 그린다: swift make-icon.swift
import AppKit
import SwiftUI

func canvas(_ px: Int, _ draw: () -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let orange = NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255, alpha: 1)
let ink = NSColor(srgbRed: 0xFA / 255, green: 0xF9 / 255, blue: 0xF5 / 255, alpha: 1)
let elapsed = 0.22 // 메뉴 막대 시계처럼 지난 시간은 연하게, 남은 시간은 진하게 그린다.

/// 1024 기준 좌표로 그린다. 아이콘 몸통은 100...924.
func drawIcon() {
    let ctx = NSGraphicsContext.current!.cgContext
    let body = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: CGRect(x: 100, y: 100, width: 824, height: 824))
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    ctx.addPath(body.cgPath)
    ctx.setFillColor(orange.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    let center = NSPoint(x: 512, y: 512)
    for (from, alpha) in [(0.0, 0.35), (elapsed, 1.0)] {
        let ring = NSBezierPath()
        ring.appendArc(withCenter: center, radius: 250, startAngle: 90 - 360 * from, endAngle: -270, clockwise: true)
        ring.lineWidth = 56
        ring.lineCapStyle = from == 0 ? .butt : .round
        ink.withAlphaComponent(alpha).setStroke()
        ring.stroke()
    }

    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: -2 * .pi * elapsed)
    ink.setFill()
    let hand = NSBezierPath()
    hand.move(to: NSPoint(x: -52, y: 0))
    hand.line(to: NSPoint(x: -15, y: 172))
    hand.appendArc(withCenter: NSPoint(x: 0, y: 172), radius: 15, startAngle: 180, endAngle: 0, clockwise: true)
    hand.line(to: NSPoint(x: 52, y: 0))
    hand.close()
    hand.fill()
    NSBezierPath(ovalIn: NSRect(x: -52, y: -52, width: 104, height: 104)).fill()
}

let icon = NSImage(size: NSSize(width: 1024, height: 1024))
icon.addRepresentation(canvas(1024, drawIcon))

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let image = canvas(pt * scale) {
            NSGraphicsContext.current!.imageInterpolation = .high
            icon.draw(in: NSRect(x: 0, y: 0, width: pt * scale, height: pt * scale))
        }
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let tool = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", "AppIcon.icns"])
tool.waitUntilExit()
try FileManager.default.removeItem(at: set)
exit(tool.terminationStatus)
