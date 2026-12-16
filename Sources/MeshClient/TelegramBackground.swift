import SwiftUI

/// Фон чата в стиле Telegram: светло-голубовато-серая база (#E7EEF5) +
/// тонкий узор дудлов (пузыри сообщений, сердца, звёзды, три точки «печатает…»).
/// Тот же мотив и палитра, что и в Android-версии (ChatScreen.kt).
struct TelegramPatternBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    /// База: светло-голубовато-серый в светлой теме, тёмный сине-серый в
    /// тёмной (иначе светлый текст ввода невидим на зашитом светлом фоне)
    private var base: Color {
        colorScheme == .dark
            ? Color(red: 28 / 255.0, green: 43 / 255.0, blue: 58 / 255.0)
            : Color(red: 231 / 255.0, green: 238 / 255.0, blue: 245 / 255.0)
    }
    /// Дудлы: в тёмной теме едва заметны, в светлой — контрастнее
    private var motif: Color {
        colorScheme == .dark ? Color.white.opacity(0.07) : Color.white.opacity(0.40)
    }
    private static let spacing: CGFloat = 150
    private static let motifSize: CGFloat = 26

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(base))
            var row = 0
            var y: CGFloat = -Self.spacing
            while y < size.height + Self.spacing {
                let offsetX: CGFloat = row % 2 == 0 ? 0 : Self.spacing / 2
                var col = 0
                var x: CGFloat = -Self.spacing + offsetX
                while x < size.width + Self.spacing {
                    drawMotif(ctx, cx: x, cy: y, s: Self.motifSize,
                              index: (row * 7 + col * 3) % 4)
                    x += Self.spacing
                    col += 1
                }
                y += Self.spacing
                row += 1
            }
        }
    }

    /// Один мотив узора: 0 — пузырь, 1 — сердце, 2 — звезда, 3 — три точки
    private func drawMotif(_ ctx: GraphicsContext, cx: CGFloat, cy: CGFloat,
                           s: CGFloat, index: Int) {
        switch index {
        case 0:
            // Пузырь сообщения: скруглённый прямоугольник + хвостик
            let w = s
            let h = s * 0.68
            let rect = CGRect(x: cx - w / 2, y: cy - h / 2 - s * 0.06,
                              width: w, height: h)
            ctx.fill(Path(roundedRect: rect, cornerRadius: s * 0.2),
                     with: .color(motif))
            var tail = Path()
            tail.move(to: CGPoint(x: cx - s * 0.3, y: rect.maxY - s * 0.02))
            tail.addLine(to: CGPoint(x: cx - s * 0.38, y: rect.maxY + s * 0.24))
            tail.addLine(to: CGPoint(x: cx - s * 0.12, y: rect.maxY - s * 0.02))
            tail.closeSubpath()
            ctx.fill(tail, with: .color(motif))
        case 1:
            // Сердце (две кубические кривые Безье)
            var p = Path()
            p.move(to: CGPoint(x: cx, y: cy + s * 0.4))
            p.addCurve(to: CGPoint(x: cx, y: cy - s * 0.12),
                       control1: CGPoint(x: cx - s * 0.5, y: cy + s * 0.05),
                       control2: CGPoint(x: cx - s * 0.45, y: cy - s * 0.4))
            p.addCurve(to: CGPoint(x: cx, y: cy + s * 0.4),
                       control1: CGPoint(x: cx + s * 0.45, y: cy - s * 0.4),
                       control2: CGPoint(x: cx + s * 0.5, y: cy + s * 0.05))
            p.closeSubpath()
            ctx.fill(p, with: .color(motif))
        case 2:
            // Пятилучевая звезда
            var p = Path()
            let outer = s * 0.5
            let inner = s * 0.21
            for i in 0..<10 {
                let angle = Double(-90 + i * 36) * Double.pi / 180
                let radius = i % 2 == 0 ? outer : inner
                let pt = CGPoint(x: cx + radius * CGFloat(cos(angle)),
                                 y: cy + radius * CGFloat(sin(angle)))
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            ctx.fill(p, with: .color(motif))
        default:
            // «Печатает…» — три точки
            let r = s * 0.09
            for dx in [-0.28, 0.0, 0.28] {
                let dot = CGRect(x: cx + s * CGFloat(dx) - r, y: cy - r,
                                 width: r * 2, height: r * 2)
                ctx.fill(Path(ellipseIn: dot), with: .color(motif))
            }
        }
    }
}
