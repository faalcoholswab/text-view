import SwiftUI

/// A stable, local bookbinding for documents with no embedded cover.
/// The artwork never reads the document or adds an image to the cover cache.
struct BookInk {
    let top: Color
    let bottom: Color
    let light: Color
    let motif: Int

    init(seed: UInt8) {
        switch seed % 6 {
        case 0: // Midnight blue
            top = Color(red: 0.10, green: 0.18, blue: 0.32)
            bottom = Color(red: 0.18, green: 0.39, blue: 0.56)
            light = Color(red: 1, green: 0.84, blue: 0.60)
        case 1: // Terracotta
            top = Color(red: 0.50, green: 0.19, blue: 0.14)
            bottom = Color(red: 0.77, green: 0.40, blue: 0.25)
            light = Color(red: 1, green: 0.86, blue: 0.62)
        case 2: // Fir
            top = Color(red: 0.06, green: 0.25, blue: 0.24)
            bottom = Color(red: 0.12, green: 0.46, blue: 0.40)
            light = Color(red: 0.81, green: 0.94, blue: 0.70)
        case 3: // Plum
            top = Color(red: 0.27, green: 0.16, blue: 0.32)
            bottom = Color(red: 0.57, green: 0.33, blue: 0.48)
            light = Color(red: 1, green: 0.78, blue: 0.70)
        case 4: // Lapis
            top = Color(red: 0.15, green: 0.19, blue: 0.46)
            bottom = Color(red: 0.30, green: 0.42, blue: 0.73)
            light = Color(red: 0.74, green: 0.88, blue: 1)
        default: // Ochre
            top = Color(red: 0.41, green: 0.25, blue: 0.12)
            bottom = Color(red: 0.70, green: 0.48, blue: 0.15)
            light = Color(red: 1, green: 0.93, blue: 0.74)
        }
        motif = Int(seed % 3)
    }
}

struct BookJacket: View {
    let title: String
    let author: String?
    let ink: BookInk

    let width: CGFloat

    var body: some View {
        let w = width
        let h = width * 1.5
        let ink = ink
        Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(rect), with: .linearGradient(
                Gradient(colors: [ink.top, ink.bottom]), startPoint: .zero, endPoint: CGPoint(x: w, y: h)
            ))
            let sun = CGRect(x: w * (ink.motif == 1 ? 0.195 : 0.555), y: h * 0.63 - w * 0.125,
                             width: w * 0.25, height: w * 0.25)
            context.fill(Path(ellipseIn: sun), with: .color(ink.light))
            context.fill(JacketRelief(motif: ink.motif, foreground: false).path(in: rect), with: .color(ink.light.opacity(0.46)))
            context.fill(JacketRelief(motif: ink.motif, foreground: true).path(in: rect), with: .color(ink.top.opacity(0.85)))
            if w < 74 {
                let foil = CGRect(x: w * 0.18, y: h * 0.15, width: w * 0.38, height: max(1, w * 0.025))
                context.fill(Path(foil), with: .color(ink.light.opacity(0.9)))
            }
            let spine = CGRect(x: 0, y: 0, width: w * 0.085, height: h)
            context.fill(Path(spine), with: .linearGradient(
                Gradient(colors: [.black.opacity(0.22), .white.opacity(0.14), .black.opacity(0.13), .clear]),
                startPoint: .zero, endPoint: CGPoint(x: spine.width, y: 0)
            ))
        }
        .frame(width: w, height: h)
        .overlay(alignment: .topLeading) {
            if w >= 74 {
                VStack(alignment: .leading, spacing: w * 0.055) {
                    Text(verbatim: title)
                        .font(.system(size: w * 0.155, weight: .semibold, design: .serif))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .minimumScaleFactor(0.77)
                        .foregroundStyle(.white)
                    if let author, !author.isEmpty {
                        Text(verbatim: author)
                            .font(.system(size: max(9, w * 0.09), weight: .medium))
                            .lineLimit(1)
                            .foregroundStyle(.white)
                            .layoutPriority(1)
                    }
                }
                .frame(width: w * 0.78, height: h * 0.445, alignment: .topLeading)
                .offset(x: w * 0.13, y: h * 0.08)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct JacketRelief: Shape {
    let motif: Int
    let foreground: Bool

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * w, y: y * h)
        }
        var path = Path()
        if motif == 1 {
            path.move(to: point(0, foreground ? 0.77 : 0.87))
            path.addLine(to: point(1, foreground ? 0.95 : 0.52))
        } else if motif == 2 {
            path.move(to: point(0, foreground ? 0.98 : 0.75))
            path.addLine(to: point(foreground ? 0.48 : 0.28, foreground ? 0.70 : 0.57))
            path.addLine(to: point(1, foreground ? 0.87 : 0.94))
        } else if foreground {
            path.move(to: point(0, 0.91))
            path.addCurve(to: point(1, 0.67), control1: point(0.48, 0.69), control2: point(0.65, 0.85))
        } else {
            path.move(to: point(0, 0.69))
            path.addCurve(to: point(1, 0.88), control1: point(0.49, 0.57), control2: point(0.51, 0.92))
        }
        path.addLine(to: point(1, 1))
        path.addLine(to: point(0, 1))
        path.closeSubpath()
        return path
    }
}
