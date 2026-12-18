import Accelerate
import Foundation

enum GeminiError: Error, CustomStringConvertible {
  case missingAPIKey
  case connection(String)
  case timeout
  case incomplete

  var description: String {
    switch self {
    case .missingAPIKey: "no Gemini API key (set asr.gemini.apiKey or GEMINI_API_KEY)"
    case .connection(let reason): "Gemini Live: \(reason)"
    case .timeout: "Gemini transcription timed out"
    case .incomplete: "Gemini returned an incomplete transcript"
    }
  }
}

enum GeminiProtocol {
  static let sampleRate = 16_000
  static let url = URL(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!

  static func setup(smart: Bool, languages: [String], hotwords: [String]) -> [String: Any] {
    let vocabulary = RealtimeProtocol.sanitizeKeywords(hotwords)
    return ["setup": [
      "model": "models/gemini-transcribe-live-1",
      "generationConfig": ["responseModalities": ["TEXT"]],
      "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]],
      "inputAudioTranscription": [
        "mode": smart ? "SMART" : "VERBATIM",
        "languageCodes": languages,
        "customVocabulary": Array(vocabulary.prefix(1_000)),
      ] as [String: Any],
    ] as [String: Any]]
  }

  /// A message can contain both the final transcript and the end-of-activity signal.
  struct Message: Decodable, Sendable {
    struct Content: Decodable {
      struct Transcript: Decodable { let text: String? }
      let interimInputTranscription: Transcript?
      let inputTranscription: Transcript?
    }
    struct Activity: Decodable { let type: String? }
    struct Marker: Decodable {}
    let setupComplete: Marker?
    let serverContent: Content?
    let voiceActivity: Activity?
    let error: Marker?
  }
}

/// The only credential and endpoint used by Gemini dictation, including any verbatim recovery.
public final class GeminiTranscriber: Sendable {
  private let config: Config.ASR.Gemini
  private let hotwords: [String]
  private let apiKey: String?
  private let connect: @Sendable (URLRequest) -> any RealtimeTransport

  public convenience init(config: Config.ASR.Gemini, hotwords: [String], apiKey: String?) {
    self.init(config: config, hotwords: hotwords, apiKey: apiKey, connect: RealtimeSocket.connectionPool())
  }

  init(config: Config.ASR.Gemini, hotwords: [String], apiKey: String?,
       connect: @escaping @Sendable (URLRequest) -> any RealtimeTransport) {
    self.config = config
    self.hotwords = hotwords
    self.apiKey = apiKey
    self.connect = connect
  }

  public func makeSession(smart: Bool, onPartial: (@Sendable (String) -> Void)? = nil) throws -> any Dictation {
    try recording(smart: smart, onPartial: onPartial)
  }

  fileprivate func recording(smart: Bool, onPartial: (@Sendable (String) -> Void)? = nil) throws -> GeminiDictation {
    guard let apiKey, !apiKey.isEmpty else { throw GeminiError.missingAPIKey }
    var request = URLRequest(url: GeminiProtocol.url)
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    let setup = GeminiProtocol.setup(smart: smart, languages: config.languages, hotwords: hotwords)
    return GeminiDictation(transcriber: self, socket: connect(request), setup: setup, smart: smart,
                           timeoutMs: config.timeoutMs, onPartial: onPartial)
  }
}

/// Push-to-talk is one manual turn. Smart results replace the buffer. Literal segments append.
/// All mutable state, including setup, audio and the release continuation, lives on `queue`.
private final class GeminiDictation: Dictation, @unchecked Sendable {
  private let queue = DispatchQueue(label: "just-speak.gemini", qos: .userInitiated)
  private let transcriber: GeminiTranscriber
  private let smart: Bool
  private let timeoutMs: Int
  private let onPartial: (@Sendable (String) -> Void)?
  let sampleRate = GeminiProtocol.sampleRate

  private struct Response: Sendable {
    let text: String
    let interim: String
    let pcm: Data
    let speechMs: Int
  }
  private var socket: (any RealtimeTransport)?
  private var ready = false
  private var pcm = Data()
  private var sent = 0
  private var voiced = 0
  private var gain: Float = 1
  private var interim = ""
  private var final = ""
  private var failure: Error?
  private var waiter: CheckedContinuation<Response, Error>?

  init(transcriber: GeminiTranscriber, socket: any RealtimeTransport, setup: [String: Any], smart: Bool,
       timeoutMs: Int, onPartial: (@Sendable (String) -> Void)?) {
    self.transcriber = transcriber
    self.socket = socket
    self.smart = smart
    self.timeoutMs = timeoutMs
    self.onPartial = onPartial
    socket.start { [weak self] result in
      guard let self else { return }
      self.queue.async { self.receive(result) }
    }
    socket.send(setup)
  }

  func feed(_ chunk: [Float]) {
    queue.async {
      guard self.socket != nil, self.waiter == nil, !chunk.isEmpty else { return }
      let speech = SpeechActivity.voicedSamples(chunk, sampleRate: self.sampleRate)
      // Boost only if the first voiced buffer peaks below -30 dBFS. Leave headroom as volume rises.
      if self.voiced == 0 && speech > 0 && vDSP.maximumMagnitude(chunk) < 0.03125 { self.gain = 16 }
      if self.gain > 1 {
        self.gain = min(self.gain, max(1, 0.5 / vDSP.maximumMagnitude(chunk)))
      }
      self.voiced += speech
      let samples = self.gain > 1 ? vDSP.multiply(self.gain, chunk) : chunk
      self.pcm.append(RealtimeProtocol.pcm16(samples))
      self.flushAudio()
    }
  }

  /// Hold the first audio until setupComplete. A short recording can even end before then.
  private func flushAudio() {
    guard ready, let socket else { return }
    while sent < pcm.count {
      let end = min(sent + sampleRate / 5 * 2, pcm.count)
      let audio = ["data": pcm[sent..<end].base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]
      socket.send(["realtimeInput": ["audio": audio]])
      sent = end
    }
    if waiter != nil { socket.send(["realtimeInput": ["activityEnd": [String: Any]()]]) }
  }

  private func receive(_ result: Result<String, SocketFailure>) {
    guard let socket else { return }
    let message: GeminiProtocol.Message
    switch result {
    case .failure(let error): return fail(GeminiError.connection(error.message))
    case .success(let json):
      guard let parsed = try? JSONDecoder().decode(GeminiProtocol.Message.self, from: Data(json.utf8)),
            parsed.error == nil else { return fail(GeminiError.connection("invalid server response")) }
      message = parsed
    }
    if message.setupComplete != nil && !ready {
      ready = true
      socket.send(["realtimeInput": ["activityStart": [String: Any]()]])
      flushAudio()
    }
    if let text = message.serverContent?.interimInputTranscription?.text, !text.isEmpty, text != interim {
      interim = text
      onPartial?(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    if let transcript = message.serverContent?.inputTranscription {
      let text = (transcript.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      final = smart ? text : TranscriptJoiner.join([final, text])
    }
    if message.voiceActivity?.type == "ACTIVITY_END" {
      guard ready && waiter != nil else { return fail(GeminiError.incomplete) }
      resolve(final)
    }
  }

  private var speechMs: Int { voiced * 1000 / sampleRate }

  private func resolve(_ text: String) {
    let response = Response(text: text, interim: interim, pcm: pcm, speechMs: speechMs)
    close()
    waiter?.resume(returning: response)
    waiter = nil
  }

  private func fail(_ error: Error) {
    failure = error
    close()
    waiter?.resume(throwing: error)
    waiter = nil
  }

  private func close() {
    socket?.close()
    socket = nil
    pcm = Data()
  }

  func cancel() {
    queue.async { self.fail(CancellationError()) }
  }

  private func end(deadline: DispatchTime, replay: Data? = nil) async throws -> Response {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        queue.async {
          if let failure = self.failure { return continuation.resume(throwing: failure) }
          guard self.socket != nil, self.waiter == nil else { return continuation.resume(throwing: GeminiError.incomplete) }
          self.waiter = continuation
          if let replay {
            self.pcm = replay
          } else if self.speechMs < SpeechActivity.minSpeechMs {
            return self.resolve("")
          }
          self.flushAudio()
          self.queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, self.waiter != nil else { return }
            self.fail(GeminiError.timeout)
          }
        }
      }
    } onCancel: { self.cancel() }
  }

  func finish() async throws -> DictationResult {
    let timer = Stopwatch()
    let deadline = DispatchTime.now() + .milliseconds(max(1, timeoutMs))
    let result = try await end(deadline: deadline)
    var text = result.text
    var mode: DictationResult.GeminiOutput = smart ? .smart : .verbatim
    // Smart editing can erase dictated instructions or most of a long recording.
    // Retry obvious loss once, in literal mode on the same model and within the original timeout.
    if smart, result.speechMs >= SpeechActivity.minSpeechMs, result.interim.count > 3 * text.count {
      let literal = try transcriber.recording(smart: false)
      text = try await literal.end(deadline: deadline, replay: result.pcm).text
      guard !text.isEmpty else { throw GeminiError.incomplete }
      mode = .recovered
    }
    return DictationResult(text: text, durationMs: result.pcm.count / 2 * 1000 / sampleRate,
                           logDetail: "final=\(timer.ms)ms speech=\(result.speechMs)ms gemini=\(mode.rawValue)",
                           geminiOutput: mode)
  }
}
