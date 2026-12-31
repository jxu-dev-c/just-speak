@preconcurrency import AVFoundation
import CoreAudio
import JustSpeakCore

/// One recording from one input device, through a CoreAudio IOProc.
/// `start`, `finish` and `close` are called from one thread; everything else runs on `queue`.
final class InputCapture: @unchecked Sendable {
  /// How long a device may take to deliver its first buffer (Bluetooth needs a moment to switch modes).
  private static let firstBufferTimeout = 2.0
  private static let maxReopens = 2

  private let queue = DispatchQueue(label: "just-speak.capture", qos: .userInteractive)
  private let target: AVAudioFormat
  private let device: () -> AudioDeviceID?
  private var onSamples: (@Sendable ([Float]) -> Void)?

  private var id = AudioDeviceID(kAudioObjectUnknown)
  private var ioProc: AudioDeviceIOProcID?
  /// Counts opens, so late callbacks from a closed one are ignored.
  private var generation = 0
  private var listener: AudioObjectPropertyListenerBlock?
  private var converter: AVAudioConverter?
  private var pending: [Float] = []
  private var received = false
  private var reopens = 0

  init(sampleRate: Int, device: @escaping () -> AudioDeviceID?, onSamples: @escaping @Sendable ([Float]) -> Void) {
    target = AVAudioFormat(
      commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!
    self.device = device
    self.onSamples = onSamples
  }

  func start() throws {
    try queue.sync { try open() }
  }

  /// Deliver what is buffered; nothing is delivered after this returns.
  func finish() {
    queue.sync {
      flush()
      if onSamples != nil && !received { Log.info("audio: recording ended without any audio from the device") }
      onSamples = nil
    }
  }

  func close() {
    queue.sync { closeDevice() }
  }

  // MARK: - Device

  private func open() throws {
    guard let id = device() else { throw Self.error("no usable input device") }
    self.id = id
    guard updateFormat() else {
      throw Self.error("no usable input format")
    }
    generation += 1
    let generation = self.generation
    received = false
    let sw = Stopwatch()
    var proc: AudioDeviceIOProcID?
    var status = AudioDeviceCreateIOProcIDWithBlock(&proc, id, queue) { [weak self] _, input, _, _, _ in
      guard let self, self.generation == generation, self.ioProc != nil else { return }
      if !self.received {
        self.received = true
        Log.info("audio: first buffer after \(sw.ms)ms from '\(Self.name(id))'")
      }
      self.receive(input)
    }
    ioProc = proc
    guard status == noErr else { throw Self.error("cannot open input device (\(status))") }
    // Before starting: opening a Bluetooth mic changes its format while it starts.
    addListener()
    status = AudioDeviceStart(id, proc)
    guard status == noErr else {
      closeDevice()
      throw Self.error("cannot start input device (\(status))")
    }
    queue.asyncAfter(deadline: .now() + Self.firstBufferTimeout) { [weak self] in
      guard let self, self.generation == generation, self.ioProc != nil, !self.received else { return }
      self.reopen("no audio after \(Int(Self.firstBufferTimeout))s")
    }
  }

  private func closeDevice() {
    removeListener()
    if let ioProc {
      AudioDeviceStop(id, ioProc)
      AudioDeviceDestroyIOProcID(id, ioProc)
    }
    ioProc = nil
  }

  /// Bounded, because reopening a Bluetooth mic can itself cause the next change.
  private func reopen(_ reason: String) {
    guard onSamples != nil else { return }
    guard reopens < Self.maxReopens else {
      Log.info("audio: \(reason); giving up")
      return
    }
    reopens += 1
    Log.info("audio: \(reason); reopening the input")
    closeDevice()
    do {
      try open()
    } catch {
      Log.info("audio: reopen failed: \(error.localizedDescription)")
      queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        guard let self, self.ioProc == nil else { return }
        self.reopen("still no input")
      }
    }
  }

  // MARK: - Changes while recording

  private static let watched = [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration,
                                kAudioDevicePropertyDeviceIsAlive]

  private func addListener() {
    let id = self.id
    let generation = self.generation
    let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      guard let self, self.generation == generation, self.ioProc != nil else { return }
      let alive: UInt32? = Self.property(id, kAudioDevicePropertyDeviceIsAlive, initial: 0)
      if alive != 1 {
        self.reopen("input device disconnected")
      } else {
        _ = self.updateFormat()
      }
    }
    for selector in Self.watched {
      var address = Self.address(selector, kAudioObjectPropertyScopeWildcard)
      AudioObjectAddPropertyListenerBlock(id, &address, queue, block)
    }
    listener = block
  }

  private func removeListener() {
    guard let listener else { return }
    for selector in Self.watched {
      var address = Self.address(selector, kAudioObjectPropertyScopeWildcard)
      AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener)
    }
    self.listener = nil
  }

  /// Follow the device's current rate; the old converter would play the audio at the wrong speed.
  private func updateFormat() -> Bool {
    guard let rate: Float64 = Self.property(id, kAudioDevicePropertyNominalSampleRate, initial: 0), rate > 0 else {
      return false
    }
    if converter?.inputFormat.sampleRate == rate { return true }
    if let old = converter { Log.info("audio: input rate changed \(Int(old.inputFormat.sampleRate)) -> \(Int(rate))") }
    guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
    else { return false }
    converter = AVAudioConverter(from: source, to: target)
    return converter != nil
  }

  // MARK: - Samples

  /// IOProc buffers are interleaved Float32; use the first channel.
  private func receive(_ list: UnsafePointer<AudioBufferList>) {
    guard onSamples != nil, let converter else { return }
    let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    guard let buffer = buffers.first(where: { $0.mNumberChannels > 0 && $0.mData != nil }), let data = buffer.mData
    else { return }
    let channels = Int(buffer.mNumberChannels)
    let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size / channels
    guard frames > 0,
          let source = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(frames)),
          let mono = source.floatChannelData?[0]
    else { return }
    source.frameLength = AVAudioFrameCount(frames)
    let samples = data.assumingMemoryBound(to: Float.self)
    for i in 0..<frames { mono[i] = samples[i * channels] }

    let ratio = target.sampleRate / converter.inputFormat.sampleRate
    guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(frames) * ratio) + 32)
    else { return }
    // the input block is invoked synchronously within convert(), never concurrently
    nonisolated(unsafe) var fed = false
    var error: NSError?
    converter.convert(to: out, error: &error) { _, status in
      if fed {
        status.pointee = .noDataNow
        return nil
      }
      fed = true
      status.pointee = .haveData
      return source
    }
    guard error == nil, let ch = out.floatChannelData?[0] else { return }
    pending.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(out.frameLength)))
    // IOProc buffers are ~10 ms; consumers send one network message per block.
    if pending.count >= Int(target.sampleRate) / 10 { flush() }
  }

  private func flush() {
    guard !pending.isEmpty else { return }
    onSamples?(pending)
    pending.removeAll(keepingCapacity: true)
  }

  // MARK: - CoreAudio

  static func address(_ selector: AudioObjectPropertySelector,
                      _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }

  static func property<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: T) -> T? {
    var address = address(selector)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
  }

  private static func name(_ id: AudioDeviceID) -> String {
    AudioRecorder.stringProperty(id, selector: kAudioObjectPropertyName) ?? "\(id)"
  }

  private static func error(_ message: String) -> NSError {
    NSError(domain: "just-speak", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
}
