import Foundation

public enum RealtimeError: Error, CustomStringConvertible, Sendable {
  case missingAPIKey
  case server(String)
  case connection(String)
  case timeout

  public var description: String {
    switch self {
    case .missingAPIKey: return "no OpenAI API key (set asr.openai.apiKey or OPENAI_API_KEY)"
    case .server(let msg): return "OpenAI transcription: \(msg)"
    case .connection(let msg): return "OpenAI connection: \(msg)"
    case .timeout: return "OpenAI transcription timed out"
    }
  }
}

/// The wire format of an OpenAI realtime transcription session, kept free of I/O so it can be tested.
public enum RealtimeProtocol {
  public static let url = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
  public static let sampleRate = 24_000

  public enum Event: Equatable, Sendable {
    case committed(itemID: String)
    case delta(itemID: String, text: String)
    case completed(itemID: String, transcript: String)
    case failed(String)
    case other
  }

  /// Keywords must be single-line and free of `<` and `>`, or the whole session update is rejected.
  public static func sanitizeKeywords(_ words: [String]) -> [String] {
    var seen = Set<String>()
    return words
      .map { $0.components(separatedBy: CharacterSet(charactersIn: "<>\r\n")).joined(separator: " ") }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// `delay` only applies to streaming models; the retry model transcribes after commit.
  public static func sessionUpdate(model: String, config: Config.ASR.OpenAI, keywords: [String],
                                   streaming: Bool) -> [String: Any] {
    var transcription: [String: Any] = ["model": model]
    if streaming && !config.delay.isEmpty { transcription["delay"] = config.delay }
    let words = sanitizeKeywords(keywords)
    if !words.isEmpty { transcription["keywords"] = words }
    if !config.languages.isEmpty { transcription["languages"] = config.languages }
    if !config.prompt.isEmpty { transcription["prompt"] = config.prompt }
    return [
      "type": "session.update",
      "session": [
        "type": "transcription",
        "audio": [
          "input": [
            "format": ["type": "audio/pcm", "rate": sampleRate],
            "transcription": transcription,
            // our own hotkey release ends the turn
            "turn_detection": NSNull(),
          ] as [String: Any],
        ],
      ] as [String: Any],
    ]
  }

  /// Float samples in [-1, 1] → little-endian 16-bit PCM.
  public static func pcm16(_ samples: [Float]) -> Data {
    let ints = samples.map { Int16(max(-1, min(1, $0)) * Float(Int16.max)).littleEndian }
    return ints.withUnsafeBufferPointer { Data(buffer: $0) }
  }

  public static func parse(_ text: String) -> Event {
    guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let type = json["type"] as? String
    else { return .other }
    let item = json["item_id"] as? String ?? ""
    let message = (json["error"] as? [String: Any])?["message"] as? String
    switch type {
    case "input_audio_buffer.committed": return .committed(itemID: item)
    case "conversation.item.input_audio_transcription.delta":
      return .delta(itemID: item, text: json["delta"] as? String ?? "")
    case "conversation.item.input_audio_transcription.completed":
      return .completed(itemID: item, transcript: json["transcript"] as? String ?? "")
    case "conversation.item.input_audio_transcription.failed": return .failed(message ?? "transcription failed")
    case "error": return .failed(message ?? "error")
    default: return .other
    }
  }
}

/// Settings and connection pool for OpenAI realtime transcription. One per config, like `Rewriter`.
public final class OpenAITranscriber: Sendable {
  let config: Config.ASR.OpenAI
  let keywords: [String]
  private let apiKey: String?
  private let connect: @Sendable (URLRequest) -> any RealtimeTransport

  public convenience init(config: Config.ASR.OpenAI, hotwords: [String], apiKey: String?) {
    self.init(config: config, hotwords: hotwords, apiKey: apiKey, connect: RealtimeSocket.connectionPool())
  }

  init(config: Config.ASR.OpenAI, hotwords: [String], apiKey: String?,
       connect: @escaping @Sendable (URLRequest) -> any RealtimeTransport) {
    self.config = config
    self.keywords = hotwords
    self.apiKey = apiKey
    self.connect = connect
  }

  /// Opens the connection right away, so the handshake overlaps the start of speech.
  /// `onPartial` gets the transcript so far (trimmed) after each delta, on a background queue.
  public func makeSession(onFinalizing: (@Sendable (String) -> Void)? = nil,
                          onPartial: (@Sendable (String) -> Void)? = nil) throws -> CloudDictation {
    guard let apiKey, !apiKey.isEmpty else { throw RealtimeError.missingAPIKey }
    return CloudDictation(transcriber: self, socket: socket(apiKey: apiKey), model: config.model, streaming: true,
                          onFinalizing: onFinalizing, onPartial: onPartial)
  }

  /// Transcribe a whole recording in a fresh session (the retry after a failed stream).
  func transcribe(pcm: Data, model: String) async throws -> String {
    guard let apiKey, !apiKey.isEmpty else { throw RealtimeError.missingAPIKey }
    let d = CloudDictation(transcriber: self, socket: socket(apiKey: apiKey), model: model, streaming: false)
    d.append(pcm: pcm)
    return try await d.finalTranscript(requireSpeech: false)
  }

  private func socket(apiKey: String) -> any RealtimeTransport {
    var req = URLRequest(url: RealtimeProtocol.url)
    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    return connect(req)
  }
}

/// One dictation streamed to OpenAI: audio is sent as it is recorded and transcribed as it arrives,
/// so at release only committing the turn and the last words are left. The PCM is kept in memory
/// (~2.9 MB per minute) for one retry of the whole clip if the stream fails.
public final class CloudDictation: Dictation, @unchecked Sendable {
  private let queue = DispatchQueue(label: "just-speak.cloud", qos: .userInitiated)
  private let transcriber: OpenAITranscriber
  private let onFinalizing: (@Sendable (String) -> Void)?
  private let onPartial: (@Sendable (String) -> Void)?
  // Only touched on `queue`.
  private var socket: (any RealtimeTransport)?
  private var pcm = Data()
  private var speechSamples = 0
  private var itemID: String?
  private var finals: [String: String] = [:]  // completions for items not (yet) known as ours
  private var deltas = 0
  private var partial = ""  // all deltas so far
  private var failure: RealtimeError?
  private var waiter: CheckedContinuation<String, Error>?

  public var sampleRate: Int { RealtimeProtocol.sampleRate }

  init(transcriber: OpenAITranscriber, socket: any RealtimeTransport, model: String, streaming: Bool,
       onFinalizing: (@Sendable (String) -> Void)? = nil, onPartial: (@Sendable (String) -> Void)? = nil) {
    self.transcriber = transcriber
    self.onPartial = onPartial
    self.onFinalizing = onFinalizing
    self.socket = socket
    socket.start { [weak self] event in
      guard let self else { return }
      let parsed = event.map(RealtimeProtocol.parse).mapError { RealtimeError.connection($0.message) }
      self.queue.async { self.handle(parsed) }
    }
    socket.send(RealtimeProtocol.sessionUpdate(model: model, config: transcriber.config,
                                               keywords: transcriber.keywords, streaming: streaming))
  }

  public func feed(_ chunk: [Float]) {
    queue.async {
      self.speechSamples += SpeechActivity.voicedSamples(chunk, sampleRate: self.sampleRate)
      self.sendLocked(RealtimeProtocol.pcm16(chunk))
    }
  }

  /// Append already-encoded PCM in ~200 ms messages (the retry path; the whole clip counts as speech).
  func append(pcm data: Data) {
    queue.async {
      let step = self.sampleRate / 5 * 2
      for start in stride(from: 0, to: data.count, by: step) {
        self.sendLocked(data.subdata(in: start..<min(start + step, data.count)))
      }
      self.speechSamples = data.count / 2
    }
  }

  public func finish() async throws -> DictationResult {
    let sw = Stopwatch()
    let (durationMs, speechMs, audio) = await withCheckedContinuation { cont in
      queue.async {
        cont.resume(returning: (self.pcm.count / 2 * 1000 / self.sampleRate,
                                self.speechSamples * 1000 / self.sampleRate, self.pcm))
      }
    }
    var retried = ""
    let text: String
    do {
      text = try await finalTranscript(requireSpeech: true)
    } catch {
      let retryModel = transcriber.config.retryModel
      guard !retryModel.isEmpty else { throw error }
      Log.info("asr stream failed after \(sw.ms)ms (\(error)); retrying with \(retryModel)")
      retried = " retry=\(retryModel)"
      text = try await transcriber.transcribe(pcm: audio, model: retryModel)
    }
    let deltas = await withCheckedContinuation { cont in queue.async { cont.resume(returning: self.deltas) } }
    return DictationResult(text: text.trimmingCharacters(in: .whitespacesAndNewlines), durationMs: durationMs,
                           logDetail: "final=\(sw.ms)ms speech=\(speechMs)ms deltas=\(deltas)\(retried)")
  }

  public func cancel() {
    queue.async {
      self.closeLocked()
      self.pcm = Data()
    }
  }

  /// Commit the turn and wait for its transcript; "" without speech (nothing is committed then).
  func finalTranscript(requireSpeech: Bool) async throws -> String {
    try await withCheckedThrowingContinuation { cont in
      queue.async {
        if requireSpeech && self.speechSamples * 1000 / self.sampleRate < SpeechActivity.minSpeechMs {
          self.closeLocked()
          return cont.resume(returning: "")
        }
        if let failure = self.failure {
          self.closeLocked()
          return cont.resume(throwing: failure)
        }
        self.waiter = cont
        self.socket?.send(["type": "input_audio_buffer.commit"])
        if !self.partial.isEmpty { self.onFinalizing?(self.partial.trimmingCharacters(in: .whitespacesAndNewlines)) }
        self.queue.asyncAfter(deadline: .now() + .milliseconds(self.transcriber.config.timeoutMs)) { [weak self] in
          self?.resolveLocked(.failure(.timeout))
        }
      }
    }
  }

  private func sendLocked(_ data: Data) {
    pcm.append(data)
    socket?.send(["type": "input_audio_buffer.append", "audio": data.base64EncodedString()])
  }

  private func handle(_ event: Result<RealtimeProtocol.Event, RealtimeError>) {
    guard socket != nil else { return }
    switch event {
    case .failure(let error):
      fail(error)
    case .success(.failed(let message)):
      fail(.server(message))
    case .success(.committed(let id)):
      itemID = id
      if let text = finals[id] { resolveLocked(.success(text)) }
    case .success(.delta(_, let text)):
      deltas += 1
      // one turn per session, so every delta belongs to it
      guard onPartial != nil || onFinalizing != nil, !text.isEmpty else { return }
      partial += text
      let current = partial.trimmingCharacters(in: .whitespacesAndNewlines)
      onPartial?(current)
      // The last word and punctuation often arrive between commit and completion.
      if waiter != nil { onFinalizing?(current) }
    case .success(.completed(let id, let text)):
      if id == itemID { resolveLocked(.success(text)) } else { finals[id] = text }
    case .success(.other):
      break
    }
  }

  private func fail(_ error: RealtimeError) {
    if waiter != nil { resolveLocked(.failure(error)) } else if failure == nil { failure = error }
  }

  private func resolveLocked(_ result: Result<String, RealtimeError>) {
    guard let waiter else { return }
    self.waiter = nil
    closeLocked()
    waiter.resume(with: result.mapError { $0 as Error })
  }

  private func closeLocked() {
    socket?.close()
    socket = nil
  }
}
