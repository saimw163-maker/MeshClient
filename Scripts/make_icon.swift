// make_icon.swift — генерация иконки MeshClient.app
// Мотив: mesh-сеть (узлы + связи) с пузырём сообщения в центре.
// Запуск: swift Scripts/make_icon.swift [outputIconsetDir]
// Затем: iconutil -c icns build/MeshClient.iconset -o build/AppIcon.icns

import CoreGraphics
import Foundation
import ImageIO

let outputDir = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "build/MeshClient.iconset"

try? FileManager.default.createDirectory(atPath: outputDir,
                                         withIntermediateDirectories: true)

// Палитра
let cyan = CGColor(red: 0.133, green: 0.827, blue: 0.933, alpha: 1)      // #22D3EE
let deepCyan = CGColor(red: 0.055, green: 0.455, blue: 0.565, alpha: 1)  // #0E7490
let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

func drawIcon(size s: CGFloat) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: Int(s), height: Int(s),
                        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // система координат: y вниз
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: 1, y: -1)

    // ---- Фон: скруглённый квадрат с диагональным градиентом ----
    let radius = s * 0.2237 // геометрия macOS-иконок
    let bgPath = CGPath(roundedRect: CGRect(x: 0, y: 0, width: s, height: s),
                        cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let bg = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.039, green: 0.122, blue: 0.239, alpha: 1), // тёмно-синий
        CGColor(red: 0.063, green: 0.271, blue: 0.494, alpha: 1), // синий
        CGColor(red: 0.024, green: 0.55, blue: 0.65, alpha: 1),   // бирюзовый
    ] as CFArray, locations: [0, 0.55, 1.0])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 0), end: CGPoint(x: s, y: s), options: [])
    // мягкий световой блик сверху
    let shine = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.12),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(shine, start: CGPoint(x: s / 2, y: 0),
                           end: CGPoint(x: s / 2, y: s * 0.65), options: [])
    ctx.restoreGState()

    // ---- Геометрия mesh-сети ----
    let center = CGPoint(x: s * 0.5, y: s * 0.52)
    let satellites: [(CGPoint, CGFloat)] = [
        (CGPoint(x: s * 0.26, y: s * 0.295), s * 0.048),
        (CGPoint(x: s * 0.745, y: s * 0.275), s * 0.042),
        (CGPoint(x: s * 0.215, y: s * 0.725), s * 0.042),
        (CGPoint(x: s * 0.775, y: s * 0.705), s * 0.048),
    ]

    // Тонкие белые связи по кольцу (mesh-каркас)
    ctx.setStrokeColor(white)
    ctx.setAlpha(0.30)
    ctx.setLineWidth(s * 0.007)
    let ring: [(Int, Int)] = [(0, 1), (2, 3), (0, 2), (1, 3)]
    for (i, j) in ring {
        ctx.move(to: satellites[i].0)
        ctx.addLine(to: satellites[j].0)
        ctx.strokePath()
    }

    // Основные голубые связи центр-нода ↔ спутники
    ctx.setStrokeColor(cyan)
    ctx.setAlpha(0.9)
    ctx.setLineWidth(s * 0.013)
    ctx.setLineCap(.round)
    for (pt, _) in satellites {
        ctx.move(to: center)
        ctx.addLine(to: pt)
        ctx.strokePath()
    }
    ctx.setAlpha(1)

    // Спутниковые узлы: свечение + белый круг
    for (pt, r) in satellites {
        ctx.setFillColor(cyan)
        ctx.setAlpha(0.22)
        ctx.addEllipse(in: CGRect(x: pt.x - r * 2, y: pt.y - r * 2,
                                  width: r * 4, height: r * 4))
        ctx.fillPath()
        ctx.setAlpha(1)
        ctx.setFillColor(white)
        ctx.addEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
        ctx.fillPath()
    }

    // ---- Центральный пузырь сообщения ----
    let glowR = s * 0.125
    ctx.setFillColor(cyan)
    ctx.setAlpha(0.25)
    ctx.addEllipse(in: CGRect(x: center.x - glowR, y: center.y - glowR,
                              width: glowR * 2, height: glowR * 2))
    ctx.fillPath()
    ctx.setAlpha(1)

    // тело пузыря + хвостик (единый путь)
    let bodyW = s * 0.135, bodyH = s * 0.112, bodyR = s * 0.034
    let body = CGRect(x: center.x - bodyW / 2, y: center.y - bodyH / 2,
                      width: bodyW, height: bodyH)
    let bubble = CGPath(roundedRect: body, cornerWidth: bodyR, cornerHeight: bodyR,
                        transform: nil)
    let tailMutable = CGMutablePath()
    tailMutable.move(to: CGPoint(x: body.minX + bodyW * 0.14, y: body.maxY - bodyH * 0.1))
    tailMutable.addLine(to: CGPoint(x: body.minX + bodyW * 0.02, y: body.maxY + bodyH * 0.30))
    tailMutable.addLine(to: CGPoint(x: body.minX + bodyW * 0.36, y: body.maxY - bodyH * 0.02))
    tailMutable.closeSubpath()
    let tail = tailMutable.copy()!
    ctx.setFillColor(white)
    ctx.addPath(bubble)
    ctx.addPath(tail)
    ctx.fillPath(using: .winding)

    // точки «печатает…» внутри пузыря
    ctx.setFillColor(deepCyan)
    let dotR = s * 0.0118
    for dx in [-0.035, 0.0, 0.035] {
        let p = CGPoint(x: center.x + s * dx, y: center.y)
        ctx.addEllipse(in: CGRect(x: p.x - dotR, y: p.y - dotR,
                                  width: dotR * 2, height: dotR * 2))
        ctx.fillPath()
    }

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL,
                                                      "public.png" as CFString, 1, nil) else {
        fputs("не удалось создать destination: \(path)\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        fputs("не удалось записать: \(path)\n", stderr)
        exit(1)
    }
}

// Стандартный набор iconset для macOS
let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    let image = drawIcon(size: CGFloat(px))
    writePNG(image, to: "\(outputDir)/\(name)")
    print("✓ \(name) (\(px)px)")
}
print("Готово: \(outputDir)")