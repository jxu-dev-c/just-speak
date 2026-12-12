import SwiftUI

/// Each half of the waveform closes into one quotation mark.
struct VoiceWaveform: View, Equatable {
  let frame: VoiceMotion.Frame

  var body: some View {
    Canvas { context, size in
      let scale = frame.reducedMotion ? 1 : 0.8 + 0.2 * frame.presence
      context.translateBy(x: size.width / 2, y: size.height / 2 + 5 * frame.dip)
      context.scaleBy(x: scale, y: -scale)
      for i in frame.levels.indices {
        drawBar(i, in: context)
      }
    }
    .frame(width: 88, height: 88)
    .shadow(color: .black.opacity(0.24), radius: 0.6, y: 0.7)
    .shadow(color: .black.opacity(0.18), radius: 4, y: 3)
    .opacity(frame.presence)
    .accessibilityHidden(true)
  }

  private func drawBar(_ i: Int, in context: GraphicsContext) {
    let fold = frame.fold
    let level = frame.levels[i]
    let energy = frame.reducedMotion ? 0.45 : level
    let x = (Double(i) - 2.5) * 7.5
    let radius = 2.5
    let end = (3 + 9 * energy) * VoiceMotion.Frame.envelope[i]
    let h = end + radius

    // The second quote follows the first by a beat, then they rest together.
    let right = i >= 3
    let phase = max(0, frame.processingTime - (right ? 0.15 : 0))
      .truncatingRemainder(dividingBy: 1.1)
    let lift = phase < 0.52 ? pow(sin(.pi * phase / 0.52), 2) : 0
    let center = right ? 11.0 : -11.0
    let depth = Double(2 - i % 3) / 2
    func quote(_ x: Double, _ y: Double) -> CGPoint {
      let layer = depth * (0.66 + 0.028 * y)
      return CGPoint(x: center + x - 2 * layer, y: y + 2.8 * layer + 3 * lift)
    }

    // Each cap and side of the bar maps to a cubic curve of the comma.
    func point(_ bx: Double, _ by: Double, _ qx: Double, _ qy: Double) -> CGPoint {
      let q = quote(qx, qy)
      return CGPoint(x: (x + bx) * (1 - fold) + q.x * fold, y: by * (1 - fold) + q.y * fold)
    }
    let k = radius * 0.552285  // Quarter-circle control distance
    var path = Path()
    path.move(to: point(0, -h, -7, -12.5))
    path.addCurve(to: point(-radius, -end, -2.8, -2.4),
                  control1: point(-k, -h, -4.2, -9.2), control2: point(-radius, -end - k, -2.6, -5.8))
    path.addCurve(to: point(-radius, end, -8, 5.3),
                  control1: point(-radius, -end / 3, -6.4, -1.4), control2: point(-radius, end / 3, -8, 1.2))
    path.addCurve(to: point(0, h, -0.5, 12.8),
                  control1: point(-radius, end + k, -8, 9.3), control2: point(-k, h, -5, 12.8))
    path.addCurve(to: point(radius, end, 8, 3.6),
                  control1: point(k, h, 4.6, 12.8), control2: point(radius, end + k, 8, 9))
    path.addCurve(to: point(radius, -end, 2.5, -8),
                  control1: point(radius, end / 3, 8, -1), control2: point(radius, -end / 3, 5.7, -5.3))
    path.addCurve(to: point(0, -h, -7, -12.5),
                  control1: point(radius, -end - k, -0.7, -10.7), control2: point(k, -h, -4.4, -12.2))
    path.closeSubpath()

    context.fill(path, with: .linearGradient(Self.ink, startPoint: point(0, -14, 2, -12),
                                             endPoint: point(0, 14, -2, 13 - lift * 5)))
    if frame.reducedMotion && fold == 0 {
      context.fill(path, with: .color(.white.opacity(level * 0.34)))
    }
    context.stroke(path, with: .linearGradient(Self.edge, startPoint: point(0, -h, 0, -13),
                                               endPoint: point(0, h, 0, 13)), lineWidth: 0.35 - 0.28 * fold)
  }

  private static let ink = Gradient(colors: [0x451049, 0xB60545, 0xFF3851, 0xFFAC5C].map { (rgb: UInt32) in
    Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
  })
  private static let edge = Gradient(colors: [.white.opacity(0.25), .white.opacity(0.68)])
}
