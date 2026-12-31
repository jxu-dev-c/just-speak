@preconcurrency import AVFoundation
import CoreAudio
import JustSpeakCore

/// Captures the selected (or system default) input device as mono Float32 at the requested rate and streams it to a callback.
/// The device is open only while recording, so the mic indicator is off and no audio thread is alive between dictations.
///
/// This talks to CoreAudio directly because AVAudioEngine also opens the output device and stops itself when either
/// one is reconfigured. Opening the mic of a Bluetooth headset does exactly that (A2DP -> HFP), so recordings came out
/// empty, and restarting the engine triggers the next change. An IOProc on the input device keeps running instead.
final class AudioRecorder: @unchecked Sendable {
  var preferredDevice = ""
  private var capture: InputCapture?

  static var permission: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

  static func requestPermission() async -> Bool {
    await AVCaptureDevice.requestAccess(for: .audio)
  }

  /// `sampleRate`: 16 kHz for Gemini Live and local, 24 kHz for OpenAI.
  func start(sampleRate: Int, preferredDevice: String? = nil, onSamples: @escaping @Sendable ([Float]) -> Void) throws {
    stop()
    let preferred = preferredDevice ?? self.preferredDevice
    let capture = InputCapture(sampleRate: sampleRate, device: { Self.deviceID(preferred) }, onSamples: onSamples)
    try capture.start()
    self.capture = capture
  }

  func stop() { stop {} }

  /// Start finalizing the last buffer as soon as delivery is cut off. Stopping the audio
  /// hardware can block the main thread, especially when the input is a Bluetooth device.
  func stop<T>(afterLastBuffer: () -> T) -> T {
    capture?.finish()
    let work = afterLastBuffer()
    capture?.close()
    capture = nil
    return work
  }

  private static func deviceID(_ preferred: String) -> AudioDeviceID? {
    if let match = AudioInputDevice.resolve(preferred: preferred, available: inputDevices()) {
      return AudioDeviceID(match.id)
    }
    if !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      Log.info("audio: preferred input device '\(preferred)' unavailable; using system default")
    }
    let id: AudioDeviceID? = InputCapture.property(
      AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, initial: 0)
    return id == kAudioObjectUnknown ? nil : id
  }

  static func inputDevices() -> [AudioInputDevice] {
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
          size > 0
    else { return [] }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
      return []
    }
    return ids.compactMap { id -> AudioInputDevice? in
      guard hasInputChannels(id),
            let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
            let name = stringProperty(id, selector: kAudioObjectPropertyName)
      else { return nil }
      return AudioInputDevice(id: id, uid: uid, name: name)
    }
  }

  private static func hasInputChannels(_ id: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size >= MemoryLayout<AudioBufferList>.size else {
      return false
    }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
  }

  static func stringProperty(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr,
          let cf = value?.takeUnretainedValue()
    else { return nil }
    return cf as String
  }
}
