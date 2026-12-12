import SwiftUI

/// Two fans share a spine. Every leaf curls into one layer of the closing
/// quotation marks, so there is no cut between listening and transcription.
struct VoiceFolds: View, Equatable {
  let frame: VoiceMotion.Frame

  var body: some View {
    Canvas { context, size in
      context.translateBy(x: size.width / 2, y: size.height / 2)
      let average = frame.levels.reduce(0, +) / Double(frame.levels.count)
      for side in [-1.0, 1.0] {
        var wing = context
        wing.scaleBy(x: side, y: -1)
        draw(wing, side: side, average: average)
      }
    }
    .frame(width: 176, height: 88)
    .shadow(color: .black.opacity(0.24), radius: 0.6, y: 0.7)
    .shadow(color: .black.opacity(0.18), radius: 4, y: 3)
    .opacity(frame.reducedMotion ? frame.presence : min(1, 2 * frame.presence))
    .accessibilityHidden(true)
  }

  private func draw(_ context: GraphicsContext, side: Double, average: Double) {
    let fold = frame.fold
    let curl = max(0, 1.5 * fold - 0.5)
    let bend = 4 * curl * (1 - curl)
    let spread = frame.reducedMotion ? 0.34 : average
    let presence = frame.reducedMotion ? 1.0 : frame.presence
    // The second quote follows the first by a beat, then they rest together.
    let phase = max(0, frame.processingTime - (side > 0 ? 0.15 : 0))
      .truncatingRemainder(dividingBy: 1.1)
    let lift = phase < 0.52 ? pow(sin(.pi * phase / 0.52), 2) : 0

    var theta = 0.54 - 0.18 * spread
    for i in Self.inks.indices {
      let u = Double(i) / Double(Self.inks.count - 1)
      let level = frame.levels[i + (side > 0 ? VoiceMotion.Frame.rightDelay : 0)]
      let energy = frame.reducedMotion ? spread : 0.22 * spread + 0.78 * level
      if i > 0 { theta += 0.077 + 0.053 * energy }
      // Open from the spine outwards, with a little spring at the tips.
      let t = min(1, max(0, (presence - 0.24 * u) / 0.76))
      let open = 1 + (t - 1) * (t - 1) * (2.5 * t - 1)
      let angle = theta * (1 - fold) * (0.3 + 0.7 * open) + 0.17 * frame.dip
      let length = 21 + 15 * u + 3.5 * sin(.pi * 1.95 * u) + energy * (17 + 5 * u)
      let r = (length * (1 - fold) + 26 * fold) * (0.18 + 0.82 * open)
      let dx = r * cos(angle), dy = r * sin(angle)
      let base = -9.5 - 5 * spread - 6 * frame.dip - 7 * (1 - presence)
      func page(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: 10 * fold + x * dx + y * dy, y: base * (1 - fold) - 13 * fold - x * dy + y * dx)
      }
      func quote(_ x: Double, _ y: Double) -> CGPoint {
        let scale = 0.25 + 0.75 * presence
        let layer = (1 - u) * (0.66 + 0.028 * y)
        return CGPoint(x: (11 + side * (x - layer * 2)) * scale,
                       y: (y + layer * 2.8) * scale + lift * 3 - (1 - presence) * 9)
      }

      // Both outlines have the same six cubic segments. Reverse the left one
      // as it closes so the two commas end up facing the same direction.
      func point(_ index: Int) -> CGPoint {
        let (x, y) = Self.leaf[index]
        // Widen the base mid-turn to keep the tail from pinching shut.
        let p = page(x * (1 + 1.3 * (1 - y) * bend), y)
        guard curl > 0 else { return p }
        let (qx, qy) = Self.comma[side > 0 ? index : Self.comma.count - 1 - index]
        let q = quote(qx, qy)
        return CGPoint(x: p.x + curl * (q.x - p.x), y: p.y + curl * (q.y - p.y))
      }
      var path = Path()
      path.move(to: point(0))
      for j in stride(from: 3, to: Self.leaf.count, by: 3) {
        path.addCurve(to: point(j), control1: point(j - 2), control2: point(j - 1))
      }
      path.closeSubpath()

      if curl < 1 {
        context.fill(path, with: .linearGradient(Self.inks[i], startPoint: page(0, 0),
                                                 endPoint: page(-0.22, 1.10 - 0.14 * level)))
        var sheen = context
        sheen.opacity = (1 - curl) * (0.75 + 0.25 * level)
        let glint = frame.reducedMotion ? 0 : 0.06 * (level - 0.5)
        sheen.fill(path, with: .linearGradient(Self.sheen, startPoint: page(-0.26 + glint, 0.82),
                                               endPoint: page(0.07 + glint, 0.91)))
      }
      if curl > 0 {
        var ink = context
        ink.opacity = curl
        ink.fill(path, with: .linearGradient(Self.quoteInk, startPoint: quote(2, -12), endPoint: quote(-2, 13 - lift * 5)))
      }
      if frame.reducedMotion && fold == 0 {
        context.fill(path, with: .color(.white.opacity(level * 0.34)))
      }
      context.stroke(path, with: .linearGradient(Self.edge, startPoint: page(0, 0), endPoint: page(0, 1)),
                     lineWidth: 0.5 - 0.43 * curl)
    }
  }

  // Coordinates run from the hinge to the tip and back. Each line after the
  // initial point is one cubic (outgoing control, incoming control, endpoint).
  private static let leaf: [(Double, Double)] = [
    (0, 0),
    (0.04, 0.24), (-0.09, 0.44), (-0.18, 0.62),
    (-0.24, 0.74), (-0.26, 0.84), (-0.25, 0.925),
    (-0.24, 0.975), (-0.232, 0.99), (-0.21, 0.995),
    (-0.15, 1), (-0.09, 0.97), (-0.045, 0.90),
    (0, 0.83), (0.03, 0.73), (0.035, 0.64),
    (0.05, 0.37), (0.15, 0.12), (0, 0),
  ]
  private static let comma: [(Double, Double)] = [
    (-7, -12.5),
    (-4.2, -9.2), (-2.6, -5.8), (-2.8, -2.4),
    (-6.4, -1.4), (-8, 1.2), (-8, 5.3),
    (-8, 9.3), (-5, 12.8), (-0.5, 12.8),
    (4.6, 12.8), (8, 9), (8, 3.6),
    (8, -1), (5.7, -5.3), (2.5, -8),
    (-0.7, -10.7), (-4.4, -12.2), (-7, -12.5),
  ]

  private static func color(_ rgb: UInt32) -> Color {
    Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
  }

  private static let inks: [Gradient] = [
    (0xFC9328, 0xFFDE86), (0xFF5A2A, 0xFFC971), (0xFC3B2C, 0xFFA861),
    (0xF51034, 0xFF874F), (0xE3014C, 0xFF6854), (0xCE0045, 0xFF5066),
    (0xA3004A, 0xFF4483), (0x95004F, 0xF24C96), (0x660658, 0xDD569E),
    (0x550858, 0xC663CD),
  ].map { (root: UInt32, tip: UInt32) in
    Gradient(stops: [
      .init(color: color(0x250D44), location: 0),
      .init(color: color(root), location: 0.45),
      .init(color: color(tip), location: 1),
    ])
  }
  private static let quoteInk = Gradient(colors: [0x451049, 0xB60545, 0xFF3851, 0xFFAC5C].map { color($0) })
  private static let edge = Gradient(colors: [.white.opacity(0.25), .white.opacity(0.68)])
  private static let sheen = Gradient(stops: [
    .init(color: .white.opacity(0.6), location: 0),
    .init(color: .white.opacity(0), location: 0.22),
    .init(color: .black.opacity(0.36), location: 0.47),
    .init(color: .black.opacity(0), location: 0.75),
    .init(color: .white.opacity(0.5), location: 1),
  ])
}
