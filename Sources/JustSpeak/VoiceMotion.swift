import Foundation

/// Each leaf samples the same short history at a different delay. The wave travels
/// at the same speed on a 60 Hz display, on ProMotion and in an offline render.
struct VoiceMotion {
  enum Mode { case listening, processing, empty, message }

  struct Frame: Equatable {
    static let leafCount = 10
    static let rightDelay = 2
    static let step = 0.018
    static let history = Double(leafCount + rightDelay - 1) * step
    var levels = Array(repeating: 0.0, count: leafCount + rightDelay)
    var presence = 1.0
    var fold = 0.0
    var processingTime = 0.0
    var dip = 0.0
    var reducedMotion = false
  }

  private var signal = Signal()
  private var processingStart = 0.0
  private var dipStart: Double?
  private var presence = Transition()
  private var fold = Transition()
  static let exitDuration = 0.24
  static let dipDuration = 0.44

  mutating func resetSignal() { signal = Signal() }

  mutating func push(_ rms: Float, at time: Double) {
    signal.push(rms, at: time)
  }

  mutating func show(_ mode: Mode, at time: Double) {
    if mode == .processing { processingStart = time }
    if mode == .empty { dipStart = time }
    if presence.value(at: time) == 0 { fold = Transition() }
    presence.move(to: 1, at: time, duration: 0.32)
    fold.move(to: mode == .processing ? 1 : 0, at: time, duration: 0.30)
  }

  /// A fast local transcription can finish before the pages close. Let them finish
  /// curling during the dismissal, without holding up text insertion.
  func remainingHold(at time: Double) -> Double {
    fold.to == 1 ? max(0, processingStart + 0.21 - time) : 0
  }

  mutating func hide(at time: Double) {
    presence.move(to: 0, at: time, duration: Self.exitDuration)
  }

  func frame(at time: Double, reducedMotion: Bool = false) -> Frame {
    var f = Frame()
    f.reducedMotion = reducedMotion
    f.presence = presence.value(at: time)
    f.fold = reducedMotion ? fold.to : fold.value(at: time)
    if f.fold > 0 && !reducedMotion {
      f.processingTime = max(0, time - processingStart - 0.19)
    }
    if let dipStart, !reducedMotion, time - dipStart < Self.dipDuration {
      f.dip = pow(sin(.pi * (time - dipStart) / Self.dipDuration), 2)
    }
    for i in f.levels.indices {
      let sampleTime = time - Frame.step * Double(i)
      f.levels[i] = signal.level(at: sampleTime)
    }
    return f
  }

  /// Reversing direction during a quick re-press starts at the current pose.
  private struct Transition {
    var from = 0.0, to = 0.0, start = 0.0, duration = 1.0

    mutating func move(to target: Double, at time: Double, duration: Double) {
      guard target != to else { return }
      self = Transition(from: value(at: time), to: target, start: time, duration: duration)
    }

    func value(at time: Double) -> Double {
      let t = min(1, max(0, (time - start) / duration))
      return from + (to - from) * t * t * (3 - 2 * t)
    }
  }

  private struct Signal {
    struct Sample {
      let time, start, target: Double
    }

    private var samples: [Sample] = []
    private var floor: Double?
    private var peak = -75.0

    mutating func push(_ rms: Float, at time: Double) {
      guard rms.isFinite else { return }
      let dt = min(0.5, max(0, time - (samples.last?.time ?? time)))
      let db = 20 * log10(max(Double(rms), 1e-6))
      // Track the room quickly on the way down, slowly on the way up. Leave headroom
      // for loud mics so speech well above the noise floor still has dynamics.
      var room = floor ?? db
      room = db < room ? room + (db - room) * (1 - exp(-dt * 4)) : min(db, room + 2 * dt)
      room = min(-38, max(-64, room))
      floor = room
      peak = max(db, peak - 3 * dt)
      let level = max(0, db - room - 6) / max(21, peak - room - 5)
      let sample = Sample(time: time, start: self.level(at: time), target: pow(level, 0.8))
      samples.append(sample)
      // Retain one sample preceding the oldest leaf, never a recording's worth of history.
      while samples.count > 1 && samples[1].time < time - Frame.history { samples.removeFirst() }
    }

    func level(at time: Double) -> Double {
      guard let s = samples.last(where: { $0.time <= time }) else { return 0 }
      let age = time - s.time
      let response = s.target > s.start ? 22.0 : 10.0
      let level = s.target + (s.start - s.target) * exp(-age * response)
      // Settle even when the recorder stops delivering buffers.
      let value = level * exp(-max(0, age - 0.15) * 12)
      return value < 0.001 ? 0 : value
    }
  }
}
