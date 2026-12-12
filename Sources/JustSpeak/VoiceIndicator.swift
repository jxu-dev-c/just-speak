import AppKit
import SwiftUI

/// A click-through indicator above the Dock on the screen with the pointer.
@MainActor
final class VoiceIndicator {
  private static let canvas = NSSize(width: 460, height: 144)
  private let model = IndicatorModel()
  private lazy var panel = makePanel()
  private var dismissal: Task<Void, Error>?

  // Start measuring the room during the hold delay, before the panel is visible.
  func resetSignal() { model.motion.resetSignal() }

  func setLevel(_ rms: Float) {
    model.motion.push(rms, at: CACurrentMediaTime())
  }

  func showListening() { present(.listening) }
  func showProcessing() { present(.processing) }

  func showNoSpeech() {
    present(.empty)
    hide(after: VoiceMotion.dipDuration)
  }

  func showMessage(_ text: String, seconds: Double = 2.5) {
    present(.message, caption: text.replacingOccurrences(of: "\n", with: " "))
    hide(after: seconds)
  }

  func hide(after seconds: Double = 0) {
    guard model.running else { return }
    dismissal?.cancel()
    let delay = max(seconds, model.motion.remainingHold(at: CACurrentMediaTime()))
    dismissal = Task { [weak self] in
      try await Task.sleep(for: .seconds(delay))
      // A new dictation can arrive after the timer fires but before the main actor resumes.
      try Task.checkCancellation()
      guard let self else { return }
      model.motion.hide(at: CACurrentMediaTime())
      try await Task.sleep(for: .seconds(VoiceMotion.exitDuration))
      try Task.checkCancellation()
      panel.orderOut(nil)
      model.running = false
      model.caption = nil
    }
  }

  private func present(_ mode: VoiceMotion.Mode, caption: String? = nil) {
    dismissal?.cancel()
    model.caption = caption
    model.motion.show(mode, at: CACurrentMediaTime())
    model.running = true
    if !panel.isVisible {
      let mouse = NSEvent.mouseLocation
      let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
      let visible = screen?.visibleFrame ?? .zero
      panel.setFrameOrigin(NSPoint(x: (visible.midX - Self.canvas.width / 2).rounded(), y: visible.minY + 36))
      panel.orderFrontRegardless()
    }
  }

  private func makePanel() -> NSPanel {
    let panel = NonActivatingPanel(
      contentRect: NSRect(origin: .zero, size: Self.canvas),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .statusBar
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    let host = NSHostingView(rootView: IndicatorScene(model: model))
    host.sizingOptions = []
    host.frame = NSRect(origin: .zero, size: Self.canvas)
    panel.contentView = host
    return panel
  }

  /// Use the live renderer and a repeatable syllable for the README screenshots.
  static func renderSnapshot(backdrop: (NSColor, NSColor), canvas: NSSize) -> NSBitmapImageRep? {
    var motion = VoiceMotion()
    motion.show(.listening, at: 0)
    for (i, rms) in [0.001, 0.004, 0.019, 0.008, 0.029, 0.013].enumerated() {
      motion.push(Float(rms), at: Double(i) / 10)
    }
    let scene = ZStack {
      LinearGradient(colors: [Color(nsColor: backdrop.0), Color(nsColor: backdrop.1)],
                     startPoint: .topLeading, endPoint: .bottomTrailing)
      VoiceWaveform(frame: motion.frame(at: 0.54))
    }
    .frame(width: canvas.width, height: canvas.height)
    let renderer = ImageRenderer(content: scene)
    renderer.scale = 2
    return renderer.cgImage.map(NSBitmapImageRep.init(cgImage:))
  }
}

private final class NonActivatingPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

@MainActor @Observable
private final class IndicatorModel {
  var running = false
  var caption: String?
  @ObservationIgnored var motion = VoiceMotion()
}

private struct IndicatorScene: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let model: IndicatorModel

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !model.running)) { _ in
      let frame = model.motion.frame(at: CACurrentMediaTime(), reducedMotion: reduceMotion)
      VStack(spacing: 0) {
        if let caption = model.caption {
          HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(caption)
              .font(.system(size: 12.5, weight: .medium))
              .foregroundStyle(.white)
              .lineLimit(1)
          }
          .padding(.horizontal, 13)
          .padding(.vertical, 7)
          .background(.black.opacity(0.86), in: Capsule())
          .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
          .shadow(color: .black.opacity(0.22), radius: 5, y: 2)
          .padding(.horizontal, 10)
          .opacity(frame.presence)
          .transition(.opacity)
        }
        VoiceWaveform(frame: frame).equatable()
      }
      .animation(.easeOut(duration: 0.15), value: model.caption)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
  }
}
