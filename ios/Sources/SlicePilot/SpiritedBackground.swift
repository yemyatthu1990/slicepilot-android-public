//
//  SpiritedBackground.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/components/CuteBackground.kt`:
//  subtle warm paper gradient, soft Sakura / LanternGold / RiverTeal ambient glow blobs, and
//  20 deterministic drifting spirits (soft gold motes + spinning 4-point sparkles).
//  Automatically respects iOS Reduce Motion and pauses whenever an opaque full-screen view
//  (3D preview, slicing, camera, model detail) covers the tab.
//

import SwiftUI

private struct FloatingSpirit {
    let x: Double
    let y: Double
    let radius: Double
    let speed: Double
    let phase: Double
    let kind: Int
}

struct SpiritedBackground: View {
    var darkTheme: Bool = false
    var animate: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let spirits: [FloatingSpirit] = {
        // Deterministic LCG seeded with 1708 (matching Android `Random(1708)`).
        var state: UInt64 = 1708
        func nextUnit() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        return (0..<20).map { _ in
            FloatingSpirit(
                x: nextUnit(),
                y: nextUnit(),
                radius: 10.0 + nextUnit() * 34.0,
                speed: 0.08 + nextUnit() * 0.22,
                phase: nextUnit() * 100.0,
                kind: nextUnit() < 0.5 ? 0 : 1
            )
        }
    }()

    var body: some View {
        let motionEnabled = animate && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !motionEnabled)) { context in
            let t = motionEnabled
                ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 24.0) / 24.0
                : 0.0
            Canvas { ctx, size in
                drawScene(ctx: &ctx, size: size, time: t)
            }
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }

    private func drawScene(ctx: inout GraphicsContext, size: CGSize, time: Double) {
        let paperTop = darkTheme ? Color(argb: 0xFF15181D) : Color(argb: 0xFFFFF7E8)
        let paperMid = darkTheme ? Color(argb: 0xFF1B2026) : Color(argb: 0xFFF8E7D8)
        let paperBottom = darkTheme ? Color(argb: 0xFF22303A) : Color(argb: 0xFFE8F3EE)
        let accentA = darkTheme ? Color(argb: 0xFFFFB49E) : Color.SakuraPink
        let accentB = darkTheme ? Color(argb: 0xFFF3C96B) : Color.LanternGold
        let accentC = darkTheme ? Color(argb: 0xFF7FD8CB) : Color.RiverTeal
        let sparkle = darkTheme ? Color(argb: 0xFFFFE7B8) : Color(argb: 0xFFFFD88A)

        let fullRect = CGRect(origin: .zero, size: size)
        ctx.fill(
            Path(fullRect),
            with: .linearGradient(
                Gradient(colors: [paperTop, paperMid, paperBottom]),
                startPoint: CGPoint(x: size.width * 0.5, y: 0),
                endPoint: CGPoint(x: size.width * 0.5, y: size.height)
            )
        )

        let minDim = min(size.width, size.height)
        drawSoftBlob(
            ctx: &ctx,
            center: CGPoint(x: size.width * 0.18, y: size.height * 0.16),
            radius: minDim * 0.42,
            color: accentA,
            alpha: darkTheme ? 0.16 : 0.24
        )
        drawSoftBlob(
            ctx: &ctx,
            center: CGPoint(x: size.width * 0.82, y: size.height * 0.28),
            radius: minDim * 0.36,
            color: accentB,
            alpha: darkTheme ? 0.14 : 0.20
        )
        drawSoftBlob(
            ctx: &ctx,
            center: CGPoint(x: size.width * 0.52, y: size.height * 0.86),
            radius: minDim * 0.48,
            color: accentC,
            alpha: darkTheme ? 0.12 : 0.18
        )

        for spirit in Self.spirits {
            let drift = (spirit.y + time * spirit.speed).truncatingRemainder(dividingBy: 1.0)
            let x = spirit.x * size.width + sin((time * 2.0 * .pi + spirit.phase) * 1.25) * 26.0
            let y = drift * size.height
            let pulse = 0.82 + 0.18 * sin((time * 2.0 * .pi + spirit.phase) * 2.1)
            let center = CGPoint(x: x, y: y)

            if spirit.kind == 0 {
                drawSoftBlob(
                    ctx: &ctx,
                    center: center,
                    radius: spirit.radius * pulse,
                    color: accentB,
                    alpha: darkTheme ? 0.12 : 0.18
                )
            } else {
                drawSparkle(
                    ctx: &ctx,
                    center: center,
                    radius: spirit.radius * 0.28 * pulse,
                    color: sparkle,
                    alpha: darkTheme ? 0.34 : 0.42,
                    spin: time + spirit.phase
                )
            }
        }
    }

    private func drawSoftBlob(
        ctx: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        color: Color,
        alpha: Double
    ) {
        let r = max(1, radius)
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        ctx.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(
                Gradient(colors: [color.opacity(alpha), .clear]),
                center: center,
                startRadius: 0,
                endRadius: r
            )
        )
    }

    private func drawSparkle(
        ctx: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        color: Color,
        alpha: Double,
        spin: Double
    ) {
        let stroke = max(1.0, radius * 0.14)
        let rad = Angle.degrees(spin * 38.0).radians
        let c = cos(rad)
        let s = sin(rad)
        func rot(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(x: center.x + dx * c - dy * s, y: center.y + dx * s + dy * c)
        }

        var mainArms = Path()
        mainArms.move(to: rot(-radius, 0)); mainArms.addLine(to: rot(radius, 0))
        mainArms.move(to: rot(0, -radius)); mainArms.addLine(to: rot(0, radius))
        ctx.stroke(mainArms, with: .color(color.opacity(alpha)), lineWidth: stroke)

        let d = radius * 0.55
        var diagArms = Path()
        diagArms.move(to: rot(-d, -d)); diagArms.addLine(to: rot(d, d))
        diagArms.move(to: rot(d, -d)); diagArms.addLine(to: rot(-d, d))
        ctx.stroke(diagArms, with: .color(color.opacity(alpha * 0.55)), lineWidth: stroke * 0.7)

        let dotR = radius * 0.18
        ctx.fill(
            Path(ellipseIn: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2)),
            with: .color(color.opacity(alpha))
        )
    }
}
