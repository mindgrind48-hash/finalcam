import FinalCamCore
import SwiftUI
import UIKit

/// Lightweight live viewfinder overlays:
/// - Corner 64-bin Luminance Histogram
/// - Composition Grids (`3×3`, `Golden Ratio Phi`, `Square 1:1`)
/// - Center tilt-sensitive Horizon Level (`rollDegrees` from `CMMotionManager`)
/// - Highlight Clipping Zebras & Manual Focus Peaking overlays (rendered cleanly as `UIImage` masks)
struct ViewfinderHistogramView: View {
    let bins: [Float]

    var body: some View {
        Canvas { context, size in
            guard bins.count >= 16 else { return }
            let peak = max(1e-4, bins.max() ?? 1.0)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height))
            let step = size.width / CGFloat(max(1, bins.count - 1))
            for i in bins.indices {
                let h = CGFloat(min(1.0, bins[i] / peak)) * (size.height - 2)
                path.addLine(to: CGPoint(x: CGFloat(i) * step, y: size.height - h))
            }
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.closeSubpath()
            context.fill(path, with: .color(.white.opacity(0.68)))
            context.stroke(path, with: .color(.yellow.opacity(0.85)), lineWidth: 0.75)

            // Highlight clip tick on far right if top 2 bins spike.
            if let last = bins.last, last / peak > 0.35 {
                let rect = CGRect(x: size.width - 3, y: 0, width: 3, height: size.height)
                context.fill(Path(rect), with: .color(.red.opacity(0.88)))
            }
        }
        .frame(width: 82, height: 34)
        .padding(4)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(Color.white.opacity(0.22), lineWidth: 0.75))
        .allowsHitTesting(false)
    }
}

struct CompositionGridOverlay: View {
    let mode: CompositionGridMode

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            Path { path in
                switch mode {
                case .off:
                    break
                case .ruleOfThirds:
                    for f in [1.0 / 3.0, 2.0 / 3.0] {
                        path.move(to: CGPoint(x: w * f, y: 0))
                        path.addLine(to: CGPoint(x: w * f, y: h))
                        path.move(to: CGPoint(x: 0, y: h * f))
                        path.addLine(to: CGPoint(x: w, y: h * f))
                    }
                case .goldenRatio:
                    for f in [0.382, 0.618] {
                        path.move(to: CGPoint(x: w * f, y: 0))
                        path.addLine(to: CGPoint(x: w * f, y: h))
                        path.move(to: CGPoint(x: 0, y: h * f))
                        path.addLine(to: CGPoint(x: w, y: h * f))
                    }
                case .square:
                    let s = min(w, h)
                    let rect = CGRect(x: (w - s) * 0.5, y: (h - s) * 0.5, width: s, height: s)
                    path.addRect(rect)
                }
            }
            .stroke(Color.white.opacity(0.36), lineWidth: 0.85)
        }
        .allowsHitTesting(false)
    }
}

struct HorizonLevelOverlay: View {
    let rollDegrees: Double

    var body: some View {
        let clamped = max(-45.0, min(45.0, rollDegrees))
        let isLevel = abs(clamped) < 1.2
        let col: Color = isLevel ? .yellow : .white.opacity(0.75)
        ZStack {
            // Fixed center reference ticks
            HStack(spacing: 110) {
                Rectangle().fill(col.opacity(0.55)).frame(width: 14, height: 1.5)
                Rectangle().fill(col.opacity(0.55)).frame(width: 14, height: 1.5)
            }
            // Rotating level bar
            HStack(spacing: 18) {
                Rectangle().fill(col).frame(width: 44, height: isLevel ? 2.5 : 1.5)
                Circle().stroke(col, lineWidth: isLevel ? 2.0 : 1.2).frame(width: 8, height: 8)
                Rectangle().fill(col).frame(width: 44, height: isLevel ? 2.5 : 1.5)
            }
            .rotationEffect(.degrees(-clamped))
            .animation(.easeOut(duration: 0.08), value: clamped)

            Text(String(format: "%.0f°", abs(clamped)))
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundColor(col)
                .offset(y: 16)
        }
        .allowsHitTesting(false)
    }
}
