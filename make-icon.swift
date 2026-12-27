// 설치된 Claude 앱 아이콘에 계기판을 얹어 AppIcon.icns를 만든다: swift make-icon.swift
import AppKit

func canvas(_ px: Int, _ draw: () -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let full = NSRect(x: 0, y: 0, width: 1024, height: 1024)
let claude = canvas(1024) { NSWorkspace.shared.icon(forFile: "/Applications/Claude.app").draw(in: full) }

// 1024 캔버스에서 아이콘 몸통은 100...924(824px). 계기판은 그 3/5 크기로 오른쪽 아래에 둔다.
let size = 824.0 * 3 / 5
let margin = 36.0
let gauge = NSRect(x: 924 - margin - size, y: 100 + margin, width: size, height: size)

let icon = canvas(1024) {
    claude.draw(in: full)
    // 계기판 둘레의 흰 무늬를 배경색으로 비운다. 배경은 세로 그라데이션이라 줄마다 무늬 없는 곳의 색을 쓴다.
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(ovalIn: gauge.insetBy(dx: -26, dy: -26)).addClip()
    for y in 205..<800 { // 흰 무늬가 있는 높이만
        claude.colorAt(x: 170, y: 1023 - y)?.setFill()
        NSRect(x: 170, y: y, width: 724, height: 1).fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    let style = NSImage.SymbolConfiguration(pointSize: 400, weight: .semibold)
        .applying(.init(paletteColors: [NSColor(white: 0.98, alpha: 1)]))
    NSImage(systemSymbolName: "gauge.with.needle", accessibilityDescription: nil)!.withSymbolConfiguration(style)!.draw(in: gauge)
}

// 색을 반전한다: 주황 바탕은 흰색으로, 흰 무늬와 계기판은 원래 바탕의 주황으로.
let px = icon.bitmapData!, base = claude.bitmapData!
for y in 0..<1024 {
    let b = min(max(y, 224), 818) * claude.bytesPerRow + 170 * 4 // 무늬 없는 곳의 바탕색
    let orange = (0..<3).map { Double(base[b + $0]) }
    for x in 0..<1024 {
        let p = y * icon.bytesPerRow + x * 4
        let alpha = Double(px[p + 3])
        guard alpha > 0, Double(px[p]) > alpha / 2 else { continue } // 그림자는 그대로 둔다.
        var ink = 0.0
        if (130..<894).contains(x), (130..<894).contains(y) {
            let whiteness = (Double(px[p + 2]) - orange[2]) / (250 - orange[2])
            ink = min(max((whiteness - 0.25) / 0.75, 0), 1) // 테두리의 옅은 광택은 무늬로 보지 않는다.
        }
        for c in 0..<3 { px[p + c] = UInt8((250 + (orange[c] - 250) * ink) * alpha / 255) }
    }
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let image = canvas(pt * scale) { icon.draw(in: NSRect(x: 0, y: 0, width: pt * scale, height: pt * scale)) }
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let tool = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", "AppIcon.icns"])
tool.waitUntilExit()
try FileManager.default.removeItem(at: set)
exit(tool.terminationStatus)
