import SwiftUI

/// Each half of the waveform closes into one quotation mark.
struct VoiceWaveform: View, Equatable {
  let frame: VoiceMotion.Frame
  let colorScheme: ColorScheme

  private var dark: Bool { colorScheme == .dark }
  private var ink: Color { dark ? .white : .black }

  var body: some View {
    let energy = frame.levels.reduce(0, +) / Double(frame.levels.count)
    // Let the phosphor glow settle to a steady intensity as the quotes form.
    let bloom = 0.18 + 0.14 * (energy * (1 - frame.fold) + 0.5 * frame.fold)
    let contrast: Color = dark ? .black : .white
    Canvas { context, size in
      let scale = frame.reducedMotion ? 1 : 0.8 + 0.2 * frame.presence
      context.translateBy(x: size.width / 2, y: size.height / 2)
      context.drawLayer { layer in
        var glyphs = layer
        glyphs.translateBy(x: 0, y: 5 * frame.dip)
        glyphs.scaleBy(x: scale, y: -scale)
        drawMark(0, in: glyphs)
        drawMark(1, in: glyphs)

        // The raster stays fixed to the display as the glyphs move through it.
        layer.blendMode = .sourceAtop
        layer.fill(Self.scanlines, with: .color(contrast.opacity(0.40)))
        layer.fill(Self.grille, with: .color(contrast.opacity(0.07)))
      }
    }
    .frame(width: 88, height: 88)
    // Briefly soften the joins as the bars meet, then bring the tails into focus.
    .blur(radius: 0.1 + (frame.fold < 0.5 ? 0.15 * pow(sin(2 * .pi * frame.fold), 2) : 0))
    // Keep the silhouette legible over windows of the opposite appearance.
    .shadow(color: contrast.opacity(0.8), radius: 0.5)
    .shadow(color: contrast.opacity(0.4), radius: 1.4)
    .shadow(color: ink.opacity(dark ? bloom : 0.12), radius: 3, y: dark ? 0 : 1.5)
    .opacity(frame.presence)
    .accessibilityHidden(true)
  }

  private static let scanlines = Path { path in
    for y in stride(from: -44, to: 44, by: 2) {
      path.addRect(CGRect(x: -44, y: Double(y), width: 88, height: 0.5))
    }
  }

  private static let grille = Path { path in
    for x in -44..<44 {
      path.addRect(CGRect(x: Double(x), y: -44, width: 0.25, height: 88))
    }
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
    var layer = context
    layer.translateBy(x: 0, y: 3 * lift)

    let first = mark * 3
    let indices = first..<(first + 3)
    if frame.reducedMotion && fold == 0 {
      for i in indices {
        layer.fill(bar(i), with: .color(ink.opacity(0.5 + 0.5 * frame.levels[i])))
      }
    } else {
      var shape = Path()
      for i in indices { shape.addPath(bar(i)) }
      layer.fill(shape, with: .color(ink))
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
}
