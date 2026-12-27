// 앱 아이콘 AppIcon.icns를 그린다(macOS 15 이상): swift make-icon.swift
import AppKit
import SwiftUI

func hex(_ value: Int) -> Color {
    Color(.sRGB, red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
}

struct Hand: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let hub = rect.width * 0.105, tip = rect.width * 0.042, length = rect.height * 0.30
        var path = Path()
        path.move(to: CGPoint(x: c.x - hub, y: c.y))
        path.addLine(to: CGPoint(x: c.x - tip, y: c.y - length))
        path.addArc(center: CGPoint(x: c.x, y: c.y - length), radius: tip, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: c.x + hub, y: c.y))
        path.addArc(center: c, radius: hub, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// 1024 캔버스. 아이콘 몸통은 가운데 824다.
struct Icon: View {
    let elapsed = 0.22 // 메뉴 막대 시계처럼 지난 시간은 연하게, 남은 시간은 진하게.
    let clock = 508.0, line = 70.0
    let body824 = RoundedRectangle(cornerRadius: 185, style: .continuous)
    let lit = LinearGradient(colors: [.white, hex(0xE9EEFA)], startPoint: .top, endPoint: .bottom)
    let shade = hex(0x1B1838).opacity(0.28)

    var body: some View {
        ZStack {
            // Claude 주황에서 Gemini 파랑으로 이어진다.
            MeshGradient(width: 3, height: 3,
                         points: [[0, 0], [0.5, 0], [1, 0], [0, 0.5], [0.5, 0.5], [1, 0.5], [0, 1], [0.5, 1], [1, 1]],
                         colors: [hex(0xF39A70), hex(0xE58672), hex(0xA98BC4),
                                  hex(0xE27A5C), hex(0xB67E9E), hex(0x5C93EC),
                                  hex(0xA075B0), hex(0x4C86EA), hex(0x0A7BFF)])
            LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: .center)
            Circle().stroke(.white.opacity(0.26), lineWidth: line).frame(width: clock, height: clock)
            Circle().trim(from: elapsed, to: 1).rotation(.degrees(-90)).stroke(style: StrokeStyle(lineWidth: line, lineCap: .round))
                .fill(lit).frame(width: clock, height: clock).shadow(color: shade, radius: 20, y: 14)
            Hand().fill(lit).frame(width: clock, height: clock).rotationEffect(.degrees(360 * elapsed))
                .shadow(color: shade, radius: 16, y: 12)
        }
        .frame(width: 824, height: 824)
        .clipShape(body824)
        .overlay {
            body824.strokeBorder(LinearGradient(colors: [.white.opacity(0.6), .white.opacity(0.08), .white.opacity(0.22)],
                                                startPoint: .top, endPoint: .bottom), lineWidth: 5)
        }
        .background { body824.fill(.black).shadow(color: .black.opacity(0.28), radius: 12, y: 10) }
        .frame(width: 1024, height: 1024)
    }
}

let icon = MainActor.assumeIsolated {
    let renderer = ImageRenderer(content: Icon())
    renderer.scale = 1
    return NSImage(cgImage: renderer.cgImage!, size: NSSize(width: 1024, height: 1024))
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = pt * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current!.imageInterpolation = .high
        icon.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let tool = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", "AppIcon.icns"])
tool.waitUntilExit()
try FileManager.default.removeItem(at: set)
exit(tool.terminationStatus)
