#!/usr/bin/env swift
// Генератор иконки Mole GUI.
//
// Сетка иконок macOS: холст 1024×1024, контент 824×824, радиус 185. Мотив
// выбирается флагом `--motif`:
//   broom   — метла и искры (очистка);
//   gauge   — кольцо заполнения диска (сколько занято и что освободилось);
//   sparkle — крупная искра (результат очистки);
//   mole    — мордочка крота (маскот приложения).
//
// Запуск:
//   xcrun swift scripts/make-icon.swift --motif gauge
//   xcrun swift scripts/make-icon.swift --motif gauge --install
// Без `--install` пишется только build/icon-<motif>.png (превью для
// утверждения); с `--install` — MoleGUI/Resources/AppIcon.icns.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
func flagValue(_ flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

let motif = flagValue("--motif") ?? "broom"
let install = arguments.contains("--install")
let known = ["broom", "gauge", "sparkle", "mole"]
guard known.contains(motif) else {
    FileHandle.standardError.write(Data("make-icon: unknown motif \(motif) (use \(known.joined(separator: ", ")))\n".utf8))
    exit(2)
}

let canvas = 1024
let inset = 100.0
let content = Double(canvas) - inset * 2
let radius = 185.0

guard let ctx = CGContext(
    data: nil, width: canvas, height: canvas,
    bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    FileHandle.standardError.write(Data("make-icon: cannot create context\n".utf8))
    exit(1)
}

// Координаты с началом в левом верхнем углу.
ctx.translateBy(x: 0, y: Double(canvas))
ctx.scaleBy(x: 1, y: -1)
ctx.setAllowsAntialiasing(true)
ctx.interpolationQuality = .high

func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, a])!
}

func roundedRect(_ rect: CGRect, _ r: Double) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
}

let body = roundedRect(
    CGRect(x: inset, y: inset, width: content, height: content), radius)

// MARK: - Фон

func background(_ top: CGColor, _ middle: CGColor, _ bottom: CGColor, glowCenter: CGPoint, glowRadius: Double) {
    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    let gradient = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [top, middle, bottom] as CFArray,
        locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: inset, y: inset),
        end: CGPoint(x: Double(canvas) - inset, y: Double(canvas) - inset),
        options: [])
    let glow = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [color(1, 1, 1, 0.16), color(1, 1, 1, 0.0)] as CFArray,
        locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glow,
        startCenter: glowCenter, startRadius: 10,
        endCenter: glowCenter, endRadius: glowRadius,
        options: [.drawsBeforeStartLocation])
    ctx.restoreGState()
}

let white = color(0.97, 0.99, 0.97)

func sparkle(center: CGPoint, length: Double, width w: Double, alpha: Double, color c: CGColor? = nil) {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: center.x, y: center.y - length))
    path.addQuadCurve(
        to: CGPoint(x: center.x + length, y: center.y),
        control: CGPoint(x: center.x + w, y: center.y - w))
    path.addQuadCurve(
        to: CGPoint(x: center.x, y: center.y + length),
        control: CGPoint(x: center.x + w, y: center.y + w))
    path.addQuadCurve(
        to: CGPoint(x: center.x - length, y: center.y),
        control: CGPoint(x: center.x - w, y: center.y + w))
    path.addQuadCurve(
        to: CGPoint(x: center.x, y: center.y - length),
        control: CGPoint(x: center.x - w, y: center.y - w))
    path.closeSubpath()
    if let c {
        ctx.setFillColor(c)
    } else {
        ctx.setFillColor(color(0.97, 0.99, 0.97, alpha))
    }
    ctx.addPath(path)
    ctx.fillPath()
}

// MARK: - Мотивы

func drawBroom() {
    background(
        color(0.09, 0.14, 0.28), color(0.10, 0.28, 0.31), color(0.13, 0.40, 0.37),
        glowCenter: CGPoint(x: 400, y: 300), glowRadius: 620)

    ctx.saveGState()
    ctx.translateBy(x: 534, y: 540)
    ctx.rotate(by: -0.34)

    ctx.setFillColor(white)
    ctx.addPath(roundedRect(CGRect(x: -26, y: -330, width: 52, height: 400), 26))
    ctx.fillPath()

    ctx.setFillColor(color(0.97, 0.99, 0.97, 0.86))
    ctx.addPath(roundedRect(CGRect(x: -78, y: 62, width: 156, height: 54), 18))
    ctx.fillPath()

    let bristle = CGMutablePath()
    bristle.move(to: CGPoint(x: -78, y: 116))
    bristle.addLine(to: CGPoint(x: 78, y: 116))
    bristle.addLine(to: CGPoint(x: 138, y: 292))
    bristle.addLine(to: CGPoint(x: -138, y: 292))
    bristle.closeSubpath()
    ctx.setFillColor(white)
    ctx.addPath(bristle)
    ctx.fillPath()

    ctx.setBlendMode(.clear)
    for offset in [-92.0, -46.0, 0.0, 46.0, 92.0] {
        let slit = CGMutablePath()
        let topX = offset * 0.55
        slit.move(to: CGPoint(x: topX - 7, y: 126))
        slit.addLine(to: CGPoint(x: topX + 7, y: 126))
        slit.addLine(to: CGPoint(x: offset + 7, y: 292))
        slit.addLine(to: CGPoint(x: offset - 7, y: 292))
        slit.closeSubpath()
        ctx.addPath(slit)
        ctx.fillPath()
    }
    ctx.setBlendMode(.normal)
    ctx.restoreGState()

    sparkle(center: CGPoint(x: 306, y: 320), length: 46, width: 10, alpha: 0.95)
    sparkle(center: CGPoint(x: 372, y: 244), length: 24, width: 6, alpha: 0.8)
}

func drawGauge() {
    background(
        color(0.07, 0.12, 0.26), color(0.09, 0.25, 0.34), color(0.10, 0.36, 0.36),
        glowCenter: CGPoint(x: 512, y: 420), glowRadius: 640)

    let center = CGPoint(x: 512, y: 520)
    let ringRadius = 286.0
    let lineWidth = 76.0
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(.round)

    // Дорожка — весь круг.
    ctx.setStrokeColor(color(0.97, 0.99, 0.97, 0.18))
    ctx.addEllipse(in: CGRect(
        x: center.x - ringRadius, y: center.y - ringRadius,
        width: ringRadius * 2, height: ringRadius * 2))
    ctx.strokePath()

    // Заполненная часть: от верхней точки по часовой стрелке на 252°.
    // Точки считаются вручную, чтобы направление не зависело от системы
    // координат (холст перевёрнут по y).
    func point(_ degrees: Double) -> CGPoint {
        let radians = degrees * Double.pi / 180
        return CGPoint(
            x: center.x + ringRadius * cos(radians),
            y: center.y + ringRadius * sin(radians))
    }
    let sweep = 252.0
    let steps = 120
    let progress = CGMutablePath()
    progress.move(to: point(-90))
    for step in 1...steps {
        progress.addLine(to: point(-90 + sweep * Double(step) / Double(steps)))
    }
    ctx.setStrokeColor(white)
    ctx.addPath(progress)
    ctx.strokePath()

    // Внутри — доля свободного места: светлое кольцо и тёмный центр.
    ctx.setLineWidth(26)
    ctx.setStrokeColor(color(0.97, 0.99, 0.97, 0.85))
    ctx.addEllipse(in: CGRect(x: center.x - 96, y: center.y - 96, width: 192, height: 192))
    ctx.strokePath()
}

func drawSparkle() {
    background(
        color(0.10, 0.10, 0.30), color(0.16, 0.24, 0.44), color(0.12, 0.38, 0.40),
        glowCenter: CGPoint(x: 512, y: 460), glowRadius: 660)

    // Тонкое кольцо удерживает крупную форму на маленьких размерах.
    ctx.setLineWidth(30)
    ctx.setStrokeColor(color(0.97, 0.99, 0.97, 0.18))
    ctx.addEllipse(in: CGRect(x: 262, y: 262, width: 500, height: 500))
    ctx.strokePath()

    sparkle(center: CGPoint(x: 512, y: 512), length: 250, width: 52, alpha: 1)
    sparkle(center: CGPoint(x: 716, y: 300), length: 70, width: 16, alpha: 0.9)
    sparkle(center: CGPoint(x: 322, y: 716), length: 46, width: 11, alpha: 0.75)
}

func drawMole() {
    background(
        color(0.16, 0.11, 0.10), color(0.24, 0.17, 0.14), color(0.30, 0.22, 0.17),
        glowCenter: CGPoint(x: 512, y: 360), glowRadius: 620)

    let fur = color(0.78, 0.66, 0.55)
    let muzzle = color(0.90, 0.80, 0.69)
    let dark = color(0.16, 0.11, 0.10)

    // Тело-голова.
    ctx.setFillColor(fur)
    ctx.fillEllipse(in: CGRect(x: 262, y: 300, width: 500, height: 520))

    // Морда.
    ctx.setFillColor(muzzle)
    ctx.fillEllipse(in: CGRect(x: 372, y: 470, width: 280, height: 250))

    // Глаза.
    ctx.setFillColor(dark)
    ctx.fillEllipse(in: CGRect(x: 392, y: 392, width: 58, height: 58))
    ctx.fillEllipse(in: CGRect(x: 574, y: 392, width: 58, height: 58))
    ctx.setFillColor(color(1, 1, 1, 0.9))
    ctx.fillEllipse(in: CGRect(x: 408, y: 406, width: 18, height: 18))
    ctx.fillEllipse(in: CGRect(x: 590, y: 406, width: 18, height: 18))

    // Нос.
    ctx.setFillColor(color(0.85, 0.48, 0.50))
    ctx.fillEllipse(in: CGRect(x: 466, y: 560, width: 92, height: 74))

    // Усы.
    ctx.setLineWidth(7)
    ctx.setLineCap(.round)
    ctx.setStrokeColor(color(0.97, 0.99, 0.97, 0.55))
    for (dx, dy) in [(-1.0, -0.18), (-1.0, 0.05), (-1.0, 0.28)] {
        ctx.move(to: CGPoint(x: 470, y: 592))
        ctx.addLine(to: CGPoint(x: 470 + 190 * dx, y: 592 + 110 * dy))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: 554, y: 592))
        ctx.addLine(to: CGPoint(x: 554 - 190 * dx, y: 592 + 110 * dy))
        ctx.strokePath()
    }

    // Лапки.
    ctx.setFillColor(color(0.62, 0.50, 0.40))
    ctx.fillEllipse(in: CGRect(x: 318, y: 706, width: 150, height: 96))
    ctx.fillEllipse(in: CGRect(x: 556, y: 706, width: 150, height: 96))

    sparkle(center: CGPoint(x: 742, y: 300), length: 46, width: 11, alpha: 0.9)
}

switch motif {
case "gauge": drawGauge()
case "sparkle": drawSparkle()
case "mole": drawMole()
default: drawBroom()
}

guard let image = ctx.makeImage() else {
    FileHandle.standardError.write(Data("make-icon: cannot render\n".utf8))
    exit(1)
}

func writePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else {
        FileHandle.standardError.write(Data("make-icon: cannot write \(path)\n".utf8))
        exit(1)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        FileHandle.standardError.write(Data("make-icon: cannot finalize \(path)\n".utf8))
        exit(1)
    }
}

extension CGImage {
    func resized(to pixels: Int) -> CGImage? {
        guard let space = CGContext(
            data: nil, width: pixels, height: pixels,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        space.interpolationQuality = .high
        space.draw(self, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return space.makeImage()
    }
}

let repo = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let buildDir = repo.appendingPathComponent("build")
try? FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
let preview = buildDir.appendingPathComponent("icon-\(motif).png")
writePNG(image, to: preview.path)
print("make-icon: \(preview.path)")

if install {
    let iconset = buildDir.appendingPathComponent("AppIcon.iconset")
    try? FileManager.default.removeItem(at: iconset)
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

    let variants: [(name: String, pixels: Int)] = [
        ("icon_16x16", 16), ("icon_16x16@2x", 32),
        ("icon_32x32", 32), ("icon_32x32@2x", 64),
        ("icon_128x128", 128), ("icon_128x128@2x", 256),
        ("icon_256x256", 256), ("icon_256x256@2x", 512),
        ("icon_512x512", 512), ("icon_512x512@2x", 1024),
    ]
    for variant in variants {
        guard let scaled = image.resized(to: variant.pixels) else {
            FileHandle.standardError.write(Data("make-icon: cannot resize \(variant.pixels)\n".utf8))
            exit(1)
        }
        writePNG(scaled, to: iconset.appendingPathComponent("\(variant.name).png").path)
    }

    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = [
        "-c", "icns", iconset.path,
        "-o", repo.appendingPathComponent("MoleGUI/Resources/AppIcon.icns").path,
    ]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else {
        FileHandle.standardError.write(Data("make-icon: iconutil failed\n".utf8))
        exit(1)
    }
    print("make-icon: MoleGUI/Resources/AppIcon.icns written")
}
