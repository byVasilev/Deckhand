// Рисует иконку HeatWatch (1024×1024) и сохраняет PNG.
// Использование: swift make_icon.swift out.png
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

func rgb(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255, alpha: a)
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// --- Фон: графитовый «сквиркл» по сетке иконок macOS (824 из 1024, отступ 100)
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
NSGradient(colors: [rgb(0x34363C), rgb(0x1E1F23), rgb(0x16171A)],
           atLocations: [0, 0.55, 1], colorSpace: .deviceRGB)!.draw(in: bgRect, angle: -90)
// мягкий тёплый отсвет снизу
NSGradient(colors: [rgb(0xFF6B4A, 0.22), rgb(0xFF6B4A, 0)])!
    .draw(fromCenter: NSPoint(x: 430, y: 250), radius: 0, toCenter: NSPoint(x: 430, y: 250), radius: 520, options: [])
ctx.restoreGState()

// тонкая светлая кромка
rgb(0xFFFFFF, 0.08).setStroke()
let edge = NSBezierPath(roundedRect: bgRect.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
edge.lineWidth = 4
edge.stroke()

// --- Термометр
let tubeX: CGFloat = 340, tubeW: CGFloat = 150
let tubeBottom: CGFloat = 330, tubeTop: CGFloat = 800
let bulbC = NSPoint(x: tubeX + tubeW / 2, y: 300), bulbR: CGFloat = 125

func thermoPath(inset: CGFloat) -> NSBezierPath {
    let tube = NSBezierPath(roundedRect: CGRect(x: tubeX + inset, y: tubeBottom, width: tubeW - inset * 2,
                                                height: tubeTop - tubeBottom - inset),
                            xRadius: (tubeW - inset * 2) / 2, yRadius: (tubeW - inset * 2) / 2)
    let bulb = NSBezierPath(ovalIn: CGRect(x: bulbC.x - bulbR + inset, y: bulbC.y - bulbR + inset,
                                           width: (bulbR - inset) * 2, height: (bulbR - inset) * 2))
    tube.append(bulb)
    return tube
}

// корпус (стекло)
ctx.saveGState()
let glass = thermoPath(inset: 0)
glass.windingRule = .nonZero
rgb(0x3A3D44).setFill()
glass.fill()
ctx.restoreGState()

// внутренняя полость
let cavity = thermoPath(inset: 26)
rgb(0x15161A).setFill()
cavity.fill()

// «ртуть»: градиент зелёный → жёлтый → красный снизу вверх, заполнена на ~70%
ctx.saveGState()
cavity.addClip()
let mercuryTop: CGFloat = 640
NSBezierPath(rect: CGRect(x: 0, y: 0, width: size, height: mercuryTop)).addClip()
NSGradient(colors: [rgb(0xFF6B6B), rgb(0xFF6B6B), rgb(0xF5B041), rgb(0x5FD38D)],
           atLocations: [0, 0.3, 0.62, 1], colorSpace: .deviceRGB)!
    .draw(in: CGRect(x: 0, y: 170, width: size, height: mercuryTop - 170), angle: -90)
// блик на колбе
NSGradient(colors: [NSColor.white.withAlphaComponent(0.45), NSColor.white.withAlphaComponent(0)])!
    .draw(fromCenter: NSPoint(x: bulbC.x - 40, y: bulbC.y + 40), radius: 0,
          toCenter: NSPoint(x: bulbC.x - 40, y: bulbC.y + 40), radius: 90, options: [])
ctx.restoreGState()

// поверхность ртути
ctx.saveGState()
cavity.addClip()
rgb(0xFFFFFF, 0.35).setFill()
NSBezierPath(rect: CGRect(x: tubeX, y: mercuryTop - 6, width: tubeW, height: 6)).fill()
ctx.restoreGState()

// блик на трубке
ctx.saveGState()
let shine = NSBezierPath(roundedRect: CGRect(x: tubeX + 40, y: 420, width: 18, height: 330), xRadius: 9, yRadius: 9)
rgb(0xFFFFFF, 0.16).setFill()
shine.fill()
ctx.restoreGState()

// деления шкалы
rgb(0x9A9DA3, 0.9).setFill()
for i in 0..<6 {
    let y = 430 + CGFloat(i) * 68
    let w: CGFloat = i % 2 == 0 ? 64 : 40
    NSBezierPath(roundedRect: CGRect(x: tubeX + tubeW + 22, y: y, width: w, height: 14), xRadius: 7, yRadius: 7).fill()
}

// --- Полоски нагрузки справа (как в приложении)
let bars: [(CGFloat, UInt32)] = [(0.92, 0xFF6B6B), (0.62, 0xF5B041), (0.38, 0x5FD38D)]
let barX: CGFloat = 640, barW: CGFloat = 200, barH: CGFloat = 40
for (i, b) in bars.enumerated() {
    let y = 640 - CGFloat(i) * 92
    rgb(0x34363B).setFill()
    NSBezierPath(roundedRect: CGRect(x: barX, y: y, width: barW, height: barH), xRadius: barH / 2, yRadius: barH / 2).fill()
    let fill = NSBezierPath(roundedRect: CGRect(x: barX, y: y, width: barW * b.0, height: barH),
                            xRadius: barH / 2, yRadius: barH / 2)
    ctx.saveGState()
    fill.addClip()
    NSGradient(colors: [rgb(b.1, 0.7), rgb(b.1)])!.draw(in: fill.bounds, angle: 0)
    ctx.restoreGState()
}

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("saved", out)
