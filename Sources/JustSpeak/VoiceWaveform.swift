import SwiftUI

/// Each half of the waveform closes into one quotation mark.
struct VoiceWaveform: View, Equatable {
  let frame: VoiceMotion.Frame

  var body: some View {
    Canvas { context, size in
      let scale = frame.reducedMotion ? 1 : 0.8 + 0.2 * frame.presence
      context.translateBy(x: size.width / 2, y: size.height / 2 + 5 * frame.dip)
      context.scaleBy(x: scale, y: -scale)
      drawMark(0, in: context)
      drawMark(1, in: context)
    }
    .frame(width: 88, height: 88)
    .shadow(color: .black.opacity(0.24), radius: 0.6, y: 0.7)
    .shadow(color: .black.opacity(0.18), radius: 4, y: 3)
    .opacity(frame.presence)
    .accessibilityHidden(true)
  }

  private static let pitch = 9.0

  // A Gaussian, normalized at the middle two bars, tapers both ends equally.
  private static let envelope = (0..<VoiceMotion.Frame.barCount).map { i in
    let x = Double(i) - Double(VoiceMotion.Frame.barCount - 1) / 2
    return exp(-(x * x - 0.25) / 6)
  }

  private func center(_ mark: Int) -> Double {
    let distance = 1.5 * Self.pitch * (1 - frame.fold) + 12 * frame.fold
    return mark == 0 ? -distance : distance
  }

  private func drawMark(_ mark: Int, in context: GraphicsContext) {
    let fold = frame.fold
    // The second quote follows the first by a beat, then they rest together.
    let phase = max(0, frame.processingTime - Double(mark) * 0.15)
      .truncatingRemainder(dividingBy: 1.1)
    let lift = phase < 0.52 ? pow(sin(.pi * phase / 0.52), 2) * fold : 0
    var ink = context
    ink.translateBy(x: 0, y: 3 * lift)

    let x = center(mark)
    let bottom = CGPoint(x: x + 2 * fold, y: -14 + 2 * fold)
    let top = CGPoint(x: x - 2 * fold, y: 14 - fold - 5 * lift)
    let gradient = GraphicsContext.Shading.linearGradient(Self.ink, startPoint: bottom, endPoint: top)
    let first = mark * 3
    var shape = Path()
    for i in first..<(first + 3) { shape.addPath(bar(i)) }

    // Stroke behind the shared fill so no seams show as the bars join.
    ink.stroke(shape, with: .linearGradient(Self.edge, startPoint: bottom, endPoint: top),
               lineWidth: 0.6 - 0.4 * fold)
    ink.fill(shape, with: gradient)
    if frame.reducedMotion && fold == 0 {
      for i in first..<(first + 3) {
        ink.fill(bar(i), with: .color(.white.opacity(frame.levels[i] * 0.34)))
      }
    }
  }

  /// Each trio contracts around its middle bar. Only that bar grows a tail.
  func bar(_ i: Int) -> Path {
    let offset = i % 3 - 1
    if offset != 0 && frame.fold == 1 { return Path() }
    let remaining = 1 - frame.fold
    let x = center(i / 3) + Double(offset) * Self.pitch * remaining * remaining
    let level = frame.reducedMotion ? 0.45 : frame.levels[i]
    let stem = (3 + 9 * level) * Self.envelope[i] * remaining
    let curl = offset == 0 ? frame.fold : 0
    return Self.contour(stem: stem, curl: curl).offsetBy(dx: x, dy: 0)
  }

  /// A capsule at zero and a comma at one. As the stem retracts, the bottom
  /// right quadrant grows to twice the head radius, sweeping out the tail.
  private static func contour(stem: Double, curl: Double) -> Path {
    let r = 2.5 + 6 * curl * (2 - curl)
    let y = r * curl / 2 - stem
    let tail = CGPoint(x: -r * curl, y: y - r * (1 + curl))
    // At full curl the inner curve starts one third of a radius left of center.
    let notch = acos(curl / 3)
    var p = Path()
    p.addArc(center: CGPoint(x: 0, y: y + 2 * stem), radius: r,
             startAngle: .zero, endAngle: .radians(.pi), clockwise: false)
    p.addArc(center: CGPoint(x: 0, y: y), radius: r,
             startAngle: .radians(.pi), endAngle: .radians(.pi + notch), clockwise: false)
    p.addQuadCurve(to: tail, control: CGPoint(x: -r * curl / 3, y: y - r * (1 + curl / 2)))
    p.addArc(center: CGPoint(x: tail.x, y: y), radius: r * (1 + curl),
             startAngle: .radians(-.pi / 2), endAngle: .zero, clockwise: false)
    p.closeSubpath()
    return p
  }

  private static let ink = Gradient(colors: [0x451049, 0xB60545, 0xFF3851, 0xFFAC5C].map { (rgb: UInt32) in
    Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
  })
  private static let edge = Gradient(colors: [.white.opacity(0.25), .white.opacity(0.68)])
}
