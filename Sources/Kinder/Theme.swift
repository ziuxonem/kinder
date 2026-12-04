import AppKit
import SwiftUI

/// Playful window backgrounds (View → Theme, or the palette button in the sidebar).
/// A theme tints each area and scatters a faint pattern behind it; text and selection stay as usual.
enum Theme: String, CaseIterable, Identifiable {
    case plain, kinder, sandbox, crayon, night, chalk

    var id: String { rawValue }

    var title: String {
        switch self {
        case .plain: "Plain"
        case .kinder: "Zwei Kinder"
        case .sandbox: "Sandkasten"
        case .crayon: "Malbuch"
        case .night: "Sternenhimmel"
        case .chalk: "Tafel"
        }
    }

    /// What the German name means, shown next to it in the menus.
    var hint: String {
        switch self {
        case .plain: "the usual macOS look"
        case .kinder: "the two kids from the icon"
        case .sandbox: "sandbox"
        case .crayon: "colouring book"
        case .night: "starry sky"
        case .chalk: "chalkboard"
        }
    }

    /// Night and chalkboard are dark scenes, so the whole window switches to dark mode.
    var forcesDark: Bool { self == .night || self == .chalk }

    /// Applies the theme's appearance to the app (dark for dark scenes, otherwise the system's).
    @MainActor func applyAppearance() {
        NSApp.appearance = forcesDark ? NSAppearance(named: .darkAqua) : nil
    }
}

/// Which part of the window a background is for. Each pane gets its own kid's colour in Zwei Kinder.
enum ThemeSurface: Equatable {
    case pane(Side), sidebar, tree, preview
}

private func rgb(_ hex: Int, _ alpha: Double = 1) -> Color {
    Color(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
          blue: Double(hex & 0xFF) / 255, opacity: alpha)
}

struct ThemeBackground: View {
    let theme: Theme
    let surface: ThemeSurface

    var body: some View {
        ZStack {
            base
            if theme != .plain {
                tint
                Canvas { ctx, size in ThemePattern.draw(theme, surface, in: &ctx, size: size) }
            }
        }
        .allowsHitTesting(false)
    }

    /// The normal background of this area (the sidebar's comes from the window's vibrancy).
    @ViewBuilder private var base: some View {
        switch surface {
        case .sidebar: Color.clear
        case .tree: Color(nsColor: .controlBackgroundColor)
        case .pane, .preview: Color(nsColor: .textBackgroundColor)
        }
    }

    private var tint: Color {
        let side: Bool = surface == .sidebar || surface == .tree
        switch theme {
        case .plain: return .clear
        case .kinder:
            switch surface {
            case .pane(.left): return rgb(0xFF7A59, 0.14)
            case .pane(.right): return rgb(0x4FA3F7, 0.14)
            default: return rgb(0xFFC83D, side ? 0.24 : 0.14)
            }
        case .sandbox: return rgb(0xE9C98B, side ? 0.34 : 0.24)
        case .crayon: return rgb(0xFFE7A3, side ? 0.30 : 0.18)
        case .night: return rgb(side ? 0x0C1229 : 0x131B38, side ? 0.88 : 1)
        case .chalk: return rgb(side ? 0x1B3325 : 0x24402F, side ? 0.9 : 1)
        }
    }
}

/// A 180-point tile of small shapes, repeated over the area.
enum ThemePattern {
    enum Shape {
        case smiley(Double), dot(Double), pebble(Double, Double), star(Double), sparkle(Double)
        case squiggle(Double), sun(Double), heart(Double), text(String)
    }
    struct Mark { let x: Double; let y: Double; let shape: Shape; let color: Int }

    static let tile = 180.0

    static func marks(_ theme: Theme, _ surface: ThemeSurface) -> (marks: [Mark], opacity: Double) {
        switch theme {
        case .plain:
            return ([], 0)
        case .kinder:
            let c: Int
            switch surface {
            case .pane(.left): c = 0xE0583A
            case .pane(.right): c = 0x2F86E0
            default: c = 0xE0A21A
            }
            return ([Mark(x: 34, y: 38, shape: .smiley(10), color: c),
                     Mark(x: 128, y: 112, shape: .smiley(8), color: c),
                     Mark(x: 104, y: 26, shape: .dot(2.5), color: c),
                     Mark(x: 58, y: 136, shape: .dot(3), color: c),
                     Mark(x: 160, y: 58, shape: .dot(2), color: c),
                     Mark(x: 20, y: 96, shape: .dot(1.8), color: c)], 0.24)
        case .sandbox:
            return ([Mark(x: 30, y: 34, shape: .pebble(7, 4.5), color: 0xB88A4E),
                     Mark(x: 120, y: 30, shape: .pebble(4, 3), color: 0xC9A26B),
                     Mark(x: 80, y: 92, shape: .star(7), color: 0xE98A5B),
                     Mark(x: 150, y: 120, shape: .pebble(6, 4), color: 0xA87C46),
                     Mark(x: 40, y: 150, shape: .pebble(3, 2.4), color: 0xB88A4E),
                     Mark(x: 168, y: 20, shape: .dot(1.6), color: 0xB88A4E),
                     Mark(x: 100, y: 160, shape: .dot(1.8), color: 0xC9A26B)], 0.3)
        case .crayon:
            return ([Mark(x: 30, y: 30, shape: .star(8), color: 0xE2413B),
                     Mark(x: 112, y: 40, shape: .squiggle(30), color: 0x4FA3F7),
                     Mark(x: 150, y: 132, shape: .sun(7), color: 0xFFB72E),
                     Mark(x: 42, y: 122, shape: .heart(7), color: 0xFF7A59),
                     Mark(x: 96, y: 156, shape: .dot(3), color: 0x5DBB63),
                     Mark(x: 100, y: 92, shape: .star(5), color: 0x5DBB63)], 0.26)
        case .night:
            return ([Mark(x: 30, y: 30, shape: .sparkle(5), color: 0xFFF3C4),
                     Mark(x: 130, y: 100, shape: .sparkle(3.5), color: 0xFFFFFF),
                     Mark(x: 80, y: 20, shape: .dot(1.2), color: 0xFFFFFF),
                     Mark(x: 150, y: 50, shape: .dot(1.5), color: 0xFFFFFF),
                     Mark(x: 60, y: 90, shape: .dot(1), color: 0xFFFFFF),
                     Mark(x: 118, y: 150, shape: .dot(1.3), color: 0xFFF3C4),
                     Mark(x: 20, y: 150, shape: .dot(1), color: 0xFFFFFF),
                     Mark(x: 170, y: 168, shape: .dot(0.9), color: 0xFFFFFF)], 0.55)
        case .chalk:
            return ([Mark(x: 34, y: 42, shape: .text("ABC"), color: 0xFFFFFF),
                     Mark(x: 128, y: 74, shape: .text("1+1=2"), color: 0xFFFFFF),
                     Mark(x: 50, y: 130, shape: .squiggle(34), color: 0xFFFFFF),
                     Mark(x: 146, y: 150, shape: .star(6), color: 0xFFFFFF),
                     Mark(x: 96, y: 22, shape: .dot(1.5), color: 0xFFFFFF)], 0.13)
        }
    }

    static func draw(_ theme: Theme, _ surface: ThemeSurface, in ctx: inout GraphicsContext, size: CGSize) {
        let (marks, opacity) = marks(theme, surface)
        guard !marks.isEmpty else { return }
        ctx.opacity = opacity
        // Shift odd rows by half a tile so the repetition is less obvious.
        var row = 0
        var ty = 0.0
        while ty < size.height {
            var tx = row % 2 == 0 ? 0 : -tile / 2
            while tx < size.width {
                for m in marks { draw(m, at: CGPoint(x: tx + m.x, y: ty + m.y), in: &ctx) }
                tx += tile
            }
            ty += tile
            row += 1
        }
    }

    private static func draw(_ m: Mark, at p: CGPoint, in ctx: inout GraphicsContext) {
        let color = rgb(m.color)
        let line = StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
        switch m.shape {
        case .smiley(let r):
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(color), style: line)
            for ex in [-r * 0.38, r * 0.38] {
                ctx.fill(Path(ellipseIn: CGRect(x: p.x + ex - 1.3, y: p.y - r * 0.3 - 1.3, width: 2.6, height: 2.6)), with: .color(color))
            }
            var smile = Path()
            smile.move(to: CGPoint(x: p.x - r * 0.45, y: p.y + r * 0.2))
            smile.addQuadCurve(to: CGPoint(x: p.x + r * 0.45, y: p.y + r * 0.2), control: CGPoint(x: p.x, y: p.y + r * 0.7))
            ctx.stroke(smile, with: .color(color), style: line)
        case .dot(let r):
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(color))
        case .pebble(let rx, let ry):
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - rx, y: p.y - ry, width: 2 * rx, height: 2 * ry)), with: .color(color))
        case .star(let r):
            ctx.fill(star(at: p, points: 5, outer: r, inner: r * 0.45), with: .color(color))
        case .sparkle(let r):
            ctx.fill(star(at: p, points: 4, outer: r, inner: r * 0.28), with: .color(color))
        case .squiggle(let w):
            var path = Path()
            path.move(to: CGPoint(x: p.x - w / 2, y: p.y))
            let step = w / 4
            for i in 0..<4 {
                let x0 = p.x - w / 2 + Double(i) * step
                path.addQuadCurve(to: CGPoint(x: x0 + step, y: p.y),
                                  control: CGPoint(x: x0 + step / 2, y: p.y + (i % 2 == 0 ? -5 : 5)))
            }
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        case .sun(let r):
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), with: .color(color))
            var rays = Path()
            for i in 0..<8 {
                let a = Double(i) * .pi / 4
                rays.move(to: CGPoint(x: p.x + cos(a) * (r + 3), y: p.y + sin(a) * (r + 3)))
                rays.addLine(to: CGPoint(x: p.x + cos(a) * (r + 7), y: p.y + sin(a) * (r + 7)))
            }
            ctx.stroke(rays, with: .color(color), style: line)
        case .heart(let r):
            var h = Path()
            h.move(to: CGPoint(x: p.x, y: p.y + r))
            h.addCurve(to: CGPoint(x: p.x, y: p.y - r * 0.4), control1: CGPoint(x: p.x - r * 1.6, y: p.y),
                       control2: CGPoint(x: p.x - r * 0.6, y: p.y - r * 1.4))
            h.addCurve(to: CGPoint(x: p.x, y: p.y + r), control1: CGPoint(x: p.x + r * 0.6, y: p.y - r * 1.4),
                       control2: CGPoint(x: p.x + r * 1.6, y: p.y))
            ctx.fill(h, with: .color(color))
        case .text(let s):
            ctx.draw(Text(s).font(.system(size: 17, weight: .medium, design: .rounded)).foregroundStyle(color), at: p)
        }
    }

    private static func star(at p: CGPoint, points: Int, outer: Double, inner: Double) -> Path {
        var path = Path()
        for i in 0..<(points * 2) {
            let r = i % 2 == 0 ? outer : inner
            let a = Double(i) * .pi / Double(points) - .pi / 2
            let pt = CGPoint(x: p.x + cos(a) * r, y: p.y + sin(a) * r)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }
}

/// Theme picker: a palette button for the sidebar header.
struct ThemeMenuButton: View {
    let store: Store
    @State private var hovering = false

    var body: some View {
        Menu {
            ThemePicker(store: store)
        } label: {
            Image(systemName: "paintpalette")
                .font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .focusable(false)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 24, height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.primary.opacity(0.1) : .clear))
        .foregroundStyle(.secondary)
        .onHover { hovering = $0 }
        .help("Theme: \(store.theme.title)")
    }
}

/// The list of themes, for menus.
struct ThemePicker: View {
    let store: Store

    var body: some View {
        Picker("Theme", selection: Binding(get: { store.theme }, set: { store.theme = $0 })) {
            ForEach(Theme.allCases) { t in
                Text(t == .plain || t == .kinder ? "\(t.title) — \(t.hint)" : "\(t.title) (\(t.hint))").tag(t)
            }
        }
        .pickerStyle(.inline)
    }
}
