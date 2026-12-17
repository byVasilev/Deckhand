// Рисует иконку Deckhand (1024×1024) и сохраняет PNG.
// Тёмная графитовая панель из четырёх ячеек — по одной на каждую функцию:
// нагрузка (полоски), скриншоты (видоискатель), полка (лоток), диск (кольцо заполнения).
// Использование: swift make_icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

func rgb(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255, alpha: a)
}
let green = rgb(0x5FD38D), amber = rgb(0xF5B041), red = rgb(0xFF6B6B), blue = rgb(0x6AAEFF)

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// --- Фон: графитовый «сквиркл» по сетке иконок macOS
let bgRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 185, yRadius: 185)
ctx.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowBlurRadius = 28
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.set()
rgb(0x1C1D20).setFill()
bgPath.fill()
ctx.restoreGState()

ctx.saveGState()
bgPath.addClip()
NSGradient(colors: [rgb(0x34363C), rgb(0x1F2024), rgb(0x16171A)], atLocations: [0, 0.55, 1],
           colorSpace: .deviceRGB)!.draw(in: bgRect, angle: -90)
// мягкий голубой отсвет сверху
NSGradient(colors: [rgb(0x6AAEFF, 0.16), rgb(0x6AAEFF, 0)])!
    .draw(fromCenter: NSPoint(x: 512, y: 860), radius: 0, toCenter: NSPoint(x: 512, y: 860), radius: 560, options: [])
ctx.restoreGState()
rgb(0xFFFFFF, 0.08).setStroke()
let edge = NSBezierPath(roundedRect: bgRect.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
edge.lineWidth = 4
edge.stroke()

// --- Сетка 2×2
let gap: CGFloat = 36
let pad: CGFloat = 92
let cell = (bgRect.width - pad * 2 - gap) / 2
func cellRect(col: Int, row: Int) -> CGRect {   // row 0 — верхний ряд
    CGRect(x: bgRect.minX + pad + CGFloat(col) * (cell + gap),
           y: bgRect.maxY - pad - cell - CGFloat(row) * (cell + gap),
           width: cell, height: cell)
}
func drawCell(_ r: CGRect, glow: NSColor) {
    let p = NSBezierPath(roundedRect: r, xRadius: 58, yRadius: 58)
    ctx.saveGState()
    p.addClip()
    NSGradient(colors: [rgb(0x34363C), rgb(0x2A2C31)])!.draw(in: r, angle: -90)
    NSGradient(colors: [glow.withAlphaComponent(0.20), glow.withAlphaComponent(0)])!
        .draw(fromCenter: NSPoint(x: r.midX, y: r.midY), radius: 0,
              toCenter: NSPoint(x: r.midX, y: r.midY), radius: cell * 0.75, options: [])
    ctx.restoreGState()
    rgb(0xFFFFFF, 0.07).setStroke()
    p.lineWidth = 3
    p.stroke()
}
func roundedLine(from a: NSPoint, to b: NSPoint, width: CGFloat, color: NSColor) {
    let p = NSBezierPath()
    p.move(to: a); p.line(to: b)
    p.lineWidth = width
    p.lineCapStyle = .round
    p.lineJoinStyle = .round
    color.setStroke()
    p.stroke()
}

// 1. Нагрузка: три полоски
let c1 = cellRect(col: 0, row: 0)
drawCell(c1, glow: amber)
let bars: [(CGFloat, NSColor)] = [(0.9, red), (0.62, amber), (0.36, green)]
let barH: CGFloat = 30, barW = cell - 96
for (i, b) in bars.enumerated() {
    let y = c1.maxY - 74 - CGFloat(i) * 62 - barH
    let track = CGRect(x: c1.minX + 48, y: y, width: barW, height: barH)
    rgb(0x1C1D20).setFill()
    NSBezierPath(roundedRect: track, xRadius: barH / 2, yRadius: barH / 2).fill()
    b.1.setFill()
    NSBezierPath(roundedRect: CGRect(x: track.minX, y: y, width: barW * b.0, height: barH),
                 xRadius: barH / 2, yRadius: barH / 2).fill()
}

// 2. Скриншоты: уголки видоискателя и точка
let c2 = cellRect(col: 1, row: 0)
drawCell(c2, glow: blue)
let f = c2.insetBy(dx: 62, dy: 62)
let L: CGFloat = 48, W: CGFloat = 20
for (corner, dx, dy) in [(NSPoint(x: f.minX, y: f.maxY), 1.0, -1.0), (NSPoint(x: f.maxX, y: f.maxY), -1.0, -1.0),
                         (NSPoint(x: f.minX, y: f.minY), 1.0, 1.0), (NSPoint(x: f.maxX, y: f.minY), -1.0, 1.0)] {
    let p = NSBezierPath()
    p.move(to: NSPoint(x: corner.x, y: corner.y + dy * L))
    p.line(to: corner)
    p.line(to: NSPoint(x: corner.x + dx * L, y: corner.y))
    p.lineWidth = W; p.lineCapStyle = .round; p.lineJoinStyle = .round
    blue.setStroke(); p.stroke()
}
rgb(0xE8E9EB).setFill()
NSBezierPath(ovalIn: CGRect(x: c2.midX - 26, y: c2.midY - 26, width: 52, height: 52)).fill()

// 3. Полка: лоток со стрелкой внутрь
let c3 = cellRect(col: 0, row: 1)
drawCell(c3, glow: green)
let tray = NSBezierPath()
let tx0 = c3.minX + 56, tx1 = c3.maxX - 56, ty = c3.minY + 66, th: CGFloat = 76
tray.move(to: NSPoint(x: tx0, y: ty + th))
tray.line(to: NSPoint(x: tx0, y: ty))
tray.line(to: NSPoint(x: tx1, y: ty))
tray.line(to: NSPoint(x: tx1, y: ty + th))
tray.lineWidth = 20; tray.lineCapStyle = .round; tray.lineJoinStyle = .round
rgb(0xE8E9EB).setStroke(); tray.stroke()
roundedLine(from: NSPoint(x: c3.midX, y: c3.maxY - 58), to: NSPoint(x: c3.midX, y: ty + 46), width: 20, color: green)
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: c3.midX - 40, y: ty + 86))
arrow.line(to: NSPoint(x: c3.midX, y: ty + 46))
arrow.line(to: NSPoint(x: c3.midX + 40, y: ty + 86))
arrow.lineWidth = 20; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
green.setStroke(); arrow.stroke()

// 4. Диск: кольцо заполнения
let c4 = cellRect(col: 1, row: 1)
drawCell(c4, glow: blue)
let center = NSPoint(x: c4.midX, y: c4.midY), radius: CGFloat = cell / 2 - 66
let ring = NSBezierPath()
ring.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
ring.lineWidth = 26
rgb(0x1C1D20).setStroke(); ring.stroke()
let fill = NSBezierPath()
fill.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 0.72 * 360, clockwise: true)
fill.lineWidth = 26; fill.lineCapStyle = .round
blue.setStroke(); fill.stroke()
rgb(0xE8E9EB).setFill()
NSBezierPath(ovalIn: CGRect(x: center.x - 14, y: center.y - 14, width: 28, height: 28)).fill()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("saved", out)
