import Accelerate
import Foundation

public enum GoogleSpeechError: Error, CustomStringConvertible, Equatable, Sendable {
  case missingCredentials
  case invalidCredentials(String)
  case auth(String)
  case server(String)
  case connection(String)
  case timeout

  public var description: String {
    switch self {
    case .missingCredentials:
      return GoogleAuthError.missingCredentials.description
    case .invalidCredentials(let msg):
      return "Google credentials: \(msg)"
    case .auth(let msg):
      return "Google auth: \(msg)"
    case .server(let msg):
      return "Google transcription: \(msg)"
    case .connection(let msg):
      return "Google connection: \(msg)"
    case .timeout:
      return "Google transcription timed out"
    }
  }
}

public struct GoogleStreamingResult: Equatable, Sendable {
  public var transcript: String
  public var isFinal: Bool
  public var stability: Float
  public var languageCode: String

  public init(transcript: String, isFinal: Bool, stability: Float = 0, languageCode: String = "") {
    self.transcript = transcript
    self.isFinal = isFinal
    self.stability = stability
    self.languageCode = languageCode
  }
}

public struct GoogleStreamingResponse: Equatable, Sendable {
  public var results: [GoogleStreamingResult]
  public var speechEventType: Int32

  public init(results: [GoogleStreamingResult] = [], speechEventType: Int32 = 0) {
    self.results = results
    self.speechEventType = speechEventType
  }
}

/// Wire format of Google Cloud Speech-to-Text V2 (gRPC StreamingRecognize + REST Recognize).
/// Pure and free of I/O so it can be thoroughly unit-tested.
public enum GoogleSpeechProtocol {
  public static let sampleRate = 16_000
  /// Google STT V2 enforces a 15 KB per-request audio limit; 8 KB = 256 ms at 16 kHz PCM16.
  public static let maxAudioChunkBytes = 8_192
  /// Synchronous REST `:recognize` supports up to 60 s of audio; keep a safety margin.
  public static let maxSyncRecognizeSeconds = 55
  public static let grpcPath = "/google.cloud.speech.v2.Speech/StreamingRecognize"

  public static func host(for location: String) -> String {
    let loc = location.trimmingCharacters(in: .whitespacesAndNewlines)
    if loc.isEmpty || loc == "global" {
      return "speech.googleapis.com"
    }
    return "\(loc)-speech.googleapis.com"
  }

  public static func recognizerPath(projectID: String, location: String, recognizer: String) -> String {
    let loc = location.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveLoc = loc.isEmpty ? "global" : loc
    let rec = recognizer.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveRec = rec.isEmpty ? "_" : rec
    return "projects/\(projectID)/locations/\(effectiveLoc)/recognizers/\(effectiveRec)"
  }

  public static func effectiveLanguages(config: Config.ASR.Google, model: String) -> [String] {
    let cleaned = config.languages
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    if !cleaned.isEmpty { return cleaned }
    if model.lowercased().hasPrefix("chirp") {
      return ["auto"]
    }
    return ["en-US"]
  }

  public static func sanitizePhrases(_ words: [String]) -> [String] {
    var seen = Set<String>()
    return words
      .map { $0.components(separatedBy: CharacterSet(charactersIn: "\r\n\t")).joined(separator: " ") }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  public static func requestHeaders(host: String, recognizer: String, accessToken: String) -> [(String, String)] {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    let encodedRec = recognizer.addingPercentEncoding(withAllowedCharacters: allowed) ?? recognizer
    return [
      (":method", "POST"),
      (":scheme", "https"),
      (":path", grpcPath),
      (":authority", host),
      ("content-type", "application/grpc"),
      ("te", "trailers"),
      ("authorization", "Bearer \(accessToken)"),
      ("x-goog-request-params", "recognizer=\(encodedRec)"),
      ("user-agent", "just-speak/1.0"),
    ]
  }

  /// Google STT V2 rejects `adaptation` (`inline_phrase_set`) when `language_codes` contains `"auto"`.
  /// In auto-language mode on `chirp_3`, fold `hotwords` into `custom_prompt_config` instead so hotword
  /// biasing still works without triggering `NOT_FOUND`.
  public static func resolvedBiasing(config: Config.ASR.Google,
                                     model: String,
                                     languages: [String],
                                     hotwords: [String]) -> (adaptationPhrases: [String], customPrompt: String) {
    let phrases = sanitizePhrases(hotwords)
    let basePrompt = config.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let usesAuto = languages.contains { $0.lowercased() == "auto" }
    if !usesAuto {
      return (phrases, basePrompt)
    }
    guard !phrases.isEmpty, model.lowercased().hasPrefix("chirp_3") else {
      return ([], basePrompt)
    }
    let hint = "Preferred terms and spellings: \(phrases.joined(separator: ", "))."
    let combined = basePrompt.isEmpty ? hint : "\(basePrompt)\n\(hint)"
    return ([], combined)
  }

  /// First `StreamingRecognizeRequest` carrying `recognizer` (3) and `streaming_config` (6).
  public static func encodeStreamingConfigRequest(recognizer: String,
                                                  model: String,
                                                  config: Config.ASR.Google,
                                                  hotwords: [String],
                                                  streaming: Bool) -> Data {
    let languages = effectiveLanguages(config: config, model: model)
    let (phrases, prompt) = resolvedBiasing(config: config, model: model, languages: languages, hotwords: hotwords)

    var req = ProtoWriter()
    req.writeString(field: 3, value: recognizer)
    req.writeMessage(field: 6) { streamingCfg in
      streamingCfg.writeMessage(field: 1) { recCfg in
        recCfg.writeMessage(field: 8) { dec in
          dec.writeInt32(field: 1, value: 1)  // LINEAR16
          dec.writeInt32(field: 2, value: Int32(sampleRate))
          dec.writeInt32(field: 3, value: 1)  // mono
        }
        recCfg.writeString(field: 9, value: model)
        for lang in languages {
          recCfg.writeString(field: 10, value: lang)
        }
        if config.automaticPunctuation || !prompt.isEmpty {
          recCfg.writeMessage(field: 2) { features in
            features.writeBool(field: 4, value: config.automaticPunctuation)
            if !prompt.isEmpty {
              features.writeMessage(field: 18) { customPrompt in
                customPrompt.writeString(field: 1, value: prompt)
              }
            }
          }
        }
        if !phrases.isEmpty {
          recCfg.writeMessage(field: 6) { adaptation in
            adaptation.writeMessage(field: 1) { aps in
              aps.writeMessage(field: 2) { phraseSet in
                for word in phrases {
                  phraseSet.writeMessage(field: 3) { phrase in
                    phrase.writeString(field: 1, value: word)
                  }
                }
              }
            }
          }
        }
      }
      if streaming {
        streamingCfg.writeMessage(field: 2) { sf in
          sf.writeBool(field: 2, value: true)  // interim_results = true
        }
      }
    }
    return req.data
  }

  /// Subsequent `StreamingRecognizeRequest` carrying only `audio` (field 5).
  public static func encodeAudioRequest(_ pcmChunk: Data) -> Data {
    var req = ProtoWriter()
    req.writeBytes(field: 5, value: pcmChunk, omitIfEmpty: false)
    return req.data
  }

  /// Decode `StreamingRecognizeResponse`.
  public static func decodeStreamingResponse(_ data: Data) throws -> GoogleStreamingResponse {
    var reader = ProtoReader(data)
    var results: [GoogleStreamingResult] = []
    var speechEvent: Int32 = 0

    while let (field, wireType) = try reader.readTag() {
      switch (field, wireType) {
      case (6, 2):
        let sub = try reader.readBytes()
        results.append(try decodeStreamingResult(sub))
      case (3, 0):
        speechEvent = try reader.readInt32()
      default:
        try reader.skip(wireType: wireType)
      }
    }
    return GoogleStreamingResponse(results: results, speechEventType: speechEvent)
  }

  private static func decodeStreamingResult(_ data: Data) throws -> GoogleStreamingResult {
    var reader = ProtoReader(data)
    var topTranscript: String?
    var isFinal = false
    var stability: Float = 0
    var languageCode = ""

    while let (field, wireType) = try reader.readTag() {
      switch (field, wireType) {
      case (1, 2):
        let sub = try reader.readBytes()
        if topTranscript == nil {
          topTranscript = try decodeAlternativeTranscript(sub)
        }
      case (2, 0):
        isFinal = try reader.readBool()
      case (3, 5):
        stability = try reader.readFloat()
      case (6, 2):
        languageCode = try reader.readString()
      default:
        try reader.skip(wireType: wireType)
      }
    }
    return GoogleStreamingResult(transcript: topTranscript ?? "", isFinal: isFinal,
                                 stability: stability, languageCode: languageCode)
  }

  private static func decodeAlternativeTranscript(_ data: Data) throws -> String {
    var reader = ProtoReader(data)
    var transcript = ""
    while let (field, wireType) = try reader.readTag() {
      switch (field, wireType) {
      case (1, 2):
        transcript = try reader.readString()
      default:
        try reader.skip(wireType: wireType)
      }
    }
    return transcript
  }

  // MARK: - Synchronous REST `:recognize` (used for short-clip retry)

  public static func recognizeRESTURL(host: String, recognizer: String) -> URL {
    URL(string: "https://\(host)/v2/\(recognizer):recognize")!
  }

  public static func encodeRecognizeRESTBody(pcm: Data,
                                             model: String,
                                             config: Config.ASR.Google,
                                             hotwords: [String]) -> [String: Any] {
    let languages = effectiveLanguages(config: config, model: model)
    let (phrases, prompt) = resolvedBiasing(config: config, model: model, languages: languages, hotwords: hotwords)
    var recConfig: [String: Any] = [
      "explicitDecodingConfig": [
        "encoding": "LINEAR16",
        "sampleRateHertz": sampleRate,
        "audioChannelCount": 1,
      ] as [String: Any],
      "model": model,
      "languageCodes": languages,
    ]
    var features: [String: Any] = [:]
    if config.automaticPunctuation {
      features["enableAutomaticPunctuation"] = true
    }
    if !prompt.isEmpty {
      features["customPromptConfig"] = ["customPrompt": prompt]
    }
    if !features.isEmpty {
      recConfig["features"] = features
    }
    if !phrases.isEmpty {
      recConfig["adaptation"] = [
        "phraseSets": [
          [
            "inlinePhraseSet": [
              "phrases": phrases.map { ["value": $0] },
            ],
          ],
        ],
      ]
    }
    return [
      "config": recConfig,
      "content": pcm.base64EncodedString(),
    ]
  }

  public static func decodeRecognizeRESTResponse(_ data: Data) throws -> String {
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw GoogleSpeechError.server("malformed JSON response")
    }
    if let err = json["error"] as? [String: Any] {
      let msg = err["message"] as? String ?? "unknown error"
      throw GoogleSpeechError.server(msg)
    }
    guard let results = json["results"] as? [[String: Any]] else { return "" }
    let parts = results.compactMap { result -> String? in
      guard let alts = result["alternatives"] as? [[String: Any]],
            let transcript = alts.first?["transcript"] as? String
      else { return nil }
      return transcript
    }
    return TranscriptJoiner.join(parts)
  }
}

/// Accumulates Google STT V2 streaming responses (`is_final` segments + live interim tail).
public struct GoogleTranscriptAccumulator: Sendable {
  private var finalized: [String] = []
  private var interim = ""
  private var lastEmitted = ""
  public private(set) var partialCount = 0

  public init() {}

  /// Apply one `StreamingRecognizeResponse`. Returns the updated full display transcript if it changed.
  public mutating func apply(_ response: GoogleStreamingResponse) -> String? {
    guard !response.results.isEmpty else { return nil }
    var hasFinal = false
    var newInterimParts: [String] = []
    for result in response.results {
      let text = result.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
      if result.isFinal {
        hasFinal = true
        if !text.isEmpty { finalized.append(text) }
      } else if !text.isEmpty {
        newInterimParts.append(text)
      }
    }
    interim = TranscriptJoiner.join(newInterimParts)
    let display = currentText
    guard !display.isEmpty, display != lastEmitted else { return nil }
    // Chirp 3 can briefly emit an interim for the start of the next segment before finalizing the
    // previous segment. Suppress drastic unrelated shrinkage so LiveTyper doesn't erase & retype.
    if !hasFinal && lastEmitted.count > 16 && display.count < lastEmitted.count / 2 {
      let sharedPrefix = zip(display, lastEmitted).prefix(while: ==).count
      if sharedPrefix < min(display.count, 8) {
        return nil
      }
    }
    lastEmitted = display
    partialCount += 1
    return display
  }

  /// Current display text (finalized segments + active interim hypothesis).
  public var currentText: String {
    var parts = finalized
    if !interim.isEmpty { parts.append(interim) }
    return TranscriptJoiner.join(parts)
  }

  /// Final transcript when the stream finishes (prefers finalized segments; keeps unfinalized tail if any).
  public var finalText: String {
    currentText
  }
}

// MARK: - Transcriber & Session

/// Settings, OAuth2 token cache, and connection factory for Google Cloud Speech-to-Text V2.
public final class GoogleTranscriber: Sendable {
  public typealias StreamFactory = @Sendable (_ host: String) -> any GRPCStream
  public typealias RetryHandler = @Sendable (_ pcm: Data, _ model: String) async throws -> String

  let config: Config.ASR.Google
  let hotwords: [String]
  private let credentialsPath: String?
  private let loadResult: Result<GoogleServiceAccount, GoogleAuthError>
  private let tokenProvider: GoogleTokenProvider?
  private let session: URLSession
  private let streamFactory: StreamFactory
  private let retryHandler: RetryHandler?

  public init(config: Config.ASR.Google, hotwords: [String], credentialsPath: String?) {
    self.config = config
    self.hotwords = hotwords
    self.credentialsPath = credentialsPath
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 60
    c.waitsForConnectivity = false
    let session = URLSession(configuration: c)
    self.session = session
    if let path = credentialsPath, !path.isEmpty {
      do {
        let account = try GoogleServiceAccount.load(fromPath: path)
        self.loadResult = .success(account)
        self.tokenProvider = GoogleTokenProvider(account: account, session: session)
      } catch let err as GoogleAuthError {
        self.loadResult = .failure(err)
        self.tokenProvider = nil
      } catch {
        self.loadResult = .failure(.invalidCredentials(error.localizedDescription))
        self.tokenProvider = nil
      }
    } else {
      self.loadResult = .failure(.missingCredentials)
      self.tokenProvider = nil
    }
    self.streamFactory = { host in
      let s = HTTP2GRPCStream(host: host)
      s.connect()
      return s
    }
    self.retryHandler = nil
  }

  /// Testing initializer with injectable account, token provider, stream factory, and retry handler.
  init(config: Config.ASR.Google,
       hotwords: [String],
       account: GoogleServiceAccount,
       tokenProvider: GoogleTokenProvider,
       streamFactory: @escaping StreamFactory,
       retryHandler: RetryHandler? = nil) {
    self.config = config
    self.hotwords = hotwords
    self.credentialsPath = "<test>"
    self.loadResult = .success(account)
    self.tokenProvider = tokenProvider
    self.session = URLSession(configuration: .ephemeral)
    self.streamFactory = streamFactory
    self.retryHandler = retryHandler
  }

  /// Pre-fetch the OAuth2 access token in the background so the first dictation has zero auth overhead.
  public func warmUp() {
    guard let tokenProvider else { return }
    Task { _ = try? await tokenProvider.accessToken() }
  }

  /// Validate credentials synchronously and open a streaming dictation right away so TLS & auth overlap speech.
  public func makeSession(onPartial: (@Sendable (String) -> Void)? = nil) throws -> GoogleDictation {
    let (account, tokenProvider) = try resolvedCredentials()
    return makeDictation(account: account, tokenProvider: tokenProvider,
                         model: config.model, streaming: true, onPartial: onPartial)
  }

  /// Retry the whole buffered clip once on streaming failure.
  func transcribeRetry(pcm: Data, model: String) async throws -> String {
    if let retryHandler {
      return try await retryHandler(pcm, model)
    }
    let (account, tokenProvider) = try resolvedCredentials()
    let durationSec = pcm.count / 2 / GoogleSpeechProtocol.sampleRate
    if durationSec <= GoogleSpeechProtocol.maxSyncRecognizeSeconds && pcm.count <= 9_000_000 {
      return try await recognizeREST(pcm: pcm, model: model, account: account, tokenProvider: tokenProvider)
    }
    let d = makeDictation(account: account, tokenProvider: tokenProvider,
                          model: model, streaming: false, onPartial: nil)
    d.append(pcm: pcm)
    return try await d.finalTranscript(requireSpeech: false)
  }

  private func resolvedCredentials() throws -> (GoogleServiceAccount, GoogleTokenProvider) {
    switch loadResult {
    case .success(let account):
      guard let tokenProvider else { throw GoogleSpeechError.missingCredentials }
      return (account, tokenProvider)
    case .failure(.missingCredentials):
      throw GoogleSpeechError.missingCredentials
    case .failure(.invalidCredentials(let msg)):
      throw GoogleSpeechError.invalidCredentials(msg)
    case .failure(let err):
      throw GoogleSpeechError.auth(err.description)
    }
  }

  private func effectiveProjectID(for account: GoogleServiceAccount) -> String {
    let override = config.projectId.trimmingCharacters(in: .whitespacesAndNewlines)
    return override.isEmpty ? account.projectID : override
  }

  private func makeDictation(account: GoogleServiceAccount,
                             tokenProvider: GoogleTokenProvider,
                             model: String,
                             streaming: Bool,
                             onPartial: (@Sendable (String) -> Void)?) -> GoogleDictation {
    let host = GoogleSpeechProtocol.host(for: config.location)
    let recognizer = GoogleSpeechProtocol.recognizerPath(
      projectID: effectiveProjectID(for: account),
      location: config.location,
      recognizer: config.recognizer
    )
    let stream = streamFactory(host)
    return GoogleDictation(transcriber: self, tokenProvider: tokenProvider, stream: stream,
                           host: host, recognizer: recognizer, model: model,
                           streaming: streaming, onPartial: onPartial)
  }

  private func recognizeREST(pcm: Data,
                             model: String,
                             account: GoogleServiceAccount,
                             tokenProvider: GoogleTokenProvider) async throws -> String {
    let token: String
    do {
      token = try await tokenProvider.accessToken()
    } catch {
      throw GoogleSpeechError.auth("\(error)")
    }
    let host = GoogleSpeechProtocol.host(for: config.location)
    let recognizer = GoogleSpeechProtocol.recognizerPath(
      projectID: effectiveProjectID(for: account),
      location: config.location,
      recognizer: config.recognizer
    )
    var req = URLRequest(url: GoogleSpeechProtocol.recognizeRESTURL(host: host, recognizer: recognizer))
    req.httpMethod = "POST"
    req.timeoutInterval = Double(max(config.timeoutMs, 1000)) / 1000.0
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body = GoogleSpeechProtocol.encodeRecognizeRESTBody(pcm: pcm, model: model,
                                                            config: config, hotwords: hotwords)
    req.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await session.data(for: req)
    } catch let error as URLError where error.code == .timedOut {
      throw GoogleSpeechError.timeout
    } catch {
      throw GoogleSpeechError.connection(error.localizedDescription)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    if status == 401 {
      await tokenProvider.invalidate()
    }
    guard (200..<300).contains(status) else {
      if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
         let err = json["error"] as? [String: Any],
         let msg = err["message"] as? String {
        throw GoogleSpeechError.server("HTTP \(status): \(msg)")
      }
      throw GoogleSpeechError.server("HTTP \(status)")
    }
    return try GoogleSpeechProtocol.decodeRecognizeRESTResponse(data)
  }
}

/// One dictation streamed to Google Cloud Speech-to-Text V2 via bidirectional gRPC.
/// Mirrors `CloudDictation` (OpenAI): silence gating, live partials, timeout, and one-shot retry.
public final class GoogleDictation: Dictation, @unchecked Sendable {
  static let speechRMS: Float = 0.003  // ≈ -50 dBFS
  static let minSpeechMs = 250

  private let queue = DispatchQueue(label: "just-speak.google", qos: .userInitiated)
  private let transcriber: GoogleTranscriber
  private let tokenProvider: GoogleTokenProvider
  private let host: String
  private let recognizer: String
  private let onPartial: (@Sendable (String) -> Void)?

  // Only touched on `queue`.
  private var stream: (any GRPCStream)?
  private var pcm = Data()
  private var speechSamples = 0
  private var accumulator = GoogleTranscriptAccumulator()
  private var completed = false
  private var failure: GoogleSpeechError?
  private var waiter: CheckedContinuation<String, Error>?

  public var sampleRate: Int { GoogleSpeechProtocol.sampleRate }

  init(transcriber: GoogleTranscriber,
       tokenProvider: GoogleTokenProvider,
       stream: any GRPCStream,
       host: String,
       recognizer: String,
       model: String,
       streaming: Bool,
       onPartial: (@Sendable (String) -> Void)?) {
    self.transcriber = transcriber
    self.tokenProvider = tokenProvider
    self.host = host
    self.recognizer = recognizer
    self.onPartial = onPartial
    self.stream = stream

    stream.onEvent = { [weak self] event in
      guard let self else { return }
      self.queue.async { self.handle(event) }
    }

    // Queue the initial config message synchronously BEFORE any `feed()` call can arrive.
    let configPayload = GoogleSpeechProtocol.encodeStreamingConfigRequest(
      recognizer: recognizer,
      model: model,
      config: transcriber.config,
      hotwords: transcriber.hotwords,
      streaming: streaming
    )
    stream.send(configPayload)

    // Resolve OAuth2 token concurrently with TLS handshake and start of speech.
    Task { [weak self] in
      do {
        let token = try await tokenProvider.accessToken()
        guard let self else { return }
        self.queue.async {
          guard let stream = self.stream else { return }
          let headers = GoogleSpeechProtocol.requestHeaders(
            host: self.host,
            recognizer: self.recognizer,
            accessToken: token
          )
          stream.start(headers: headers)
        }
      } catch {
        guard let self else { return }
        self.queue.async { self.fail(.auth("\(error)")) }
      }
    }
  }

  public func feed(_ chunk: [Float]) {
    queue.async {
      let frame = self.sampleRate / 50
      chunk.withUnsafeBufferPointer { buf in
        for start in stride(from: 0, to: buf.count, by: frame) {
          let n = min(frame, buf.count - start)
          var rms: Float = 0
          vDSP_rmsqv(buf.baseAddress! + start, 1, &rms, vDSP_Length(n))
          if rms > Self.speechRMS { self.speechSamples += n }
        }
      }
      self.sendPCMLocked(RealtimeProtocol.pcm16(chunk))
    }
  }

  /// Append already-encoded 16-bit PCM (used by the long-clip streaming retry path).
  func append(pcm data: Data) {
    queue.async {
      self.sendPCMLocked(data)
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
      Log.info("google asr stream failed after \(sw.ms)ms (\(error)); retrying with \(retryModel)")
      retried = " retry=\(retryModel)"
      text = try await transcriber.transcribeRetry(pcm: audio, model: retryModel)
    }
    let partials = await withCheckedContinuation { cont in
      queue.async { cont.resume(returning: self.accumulator.partialCount) }
    }
    return DictationResult(
      text: text.trimmingCharacters(in: .whitespacesAndNewlines),
      durationMs: durationMs,
      logDetail: "final=\(sw.ms)ms speech=\(speechMs)ms partials=\(partials)\(retried)"
    )
  }

  public func cancel() {
    queue.async {
      self.closeLocked()
      self.pcm = Data()
    }
  }

  /// Half-close the audio stream and wait for Google to flush final results; returns "" without speech.
  func finalTranscript(requireSpeech: Bool) async throws -> String {
    try await withCheckedThrowingContinuation { cont in
      queue.async {
        if requireSpeech && self.speechSamples * 1000 / self.sampleRate < Self.minSpeechMs {
          self.closeLocked()
          return cont.resume(returning: "")
        }
        if let failure = self.failure {
          self.closeLocked()
          return cont.resume(throwing: failure)
        }
        if self.completed {
          self.closeLocked()
          return cont.resume(returning: self.accumulator.finalText)
        }
        self.waiter = cont
        self.stream?.finishSending()
        self.queue.asyncAfter(deadline: .now() + .milliseconds(self.transcriber.config.timeoutMs)) {
          self.resolveLocked(.failure(.timeout))
        }
      }
    }
  }

  private func sendPCMLocked(_ data: Data) {
    pcm.append(data)
    guard let stream else { return }
    let step = GoogleSpeechProtocol.maxAudioChunkBytes
    for start in stride(from: 0, to: data.count, by: step) {
      let end = min(start + step, data.count)
      let slice = data.subdata(in: start..<end)
      stream.send(GoogleSpeechProtocol.encodeAudioRequest(slice))
    }
  }

  private func handle(_ event: GRPCStreamEvent) {
    switch event {
    case .message(let payload):
      do {
        let response = try GoogleSpeechProtocol.decodeStreamingResponse(payload)
        if let updated = accumulator.apply(response), let onPartial {
          onPartial(updated)
        }
      } catch {
        fail(.server("malformed protobuf response (\(error))"))
      }

    case .closed(let status, let message):
      if status == 0 {
        completed = true
        if waiter != nil {
          resolveLocked(.success(accumulator.finalText))
        } else {
          closeLocked()
        }
      } else {
        if status == 16 {  // gRPC UNAUTHENTICATED
          let provider = tokenProvider
          Task { await provider.invalidate() }
        }
        let detail = message.flatMap { $0.isEmpty ? nil : $0 } ?? "gRPC status \(status)"
        fail(.server("\(detail) (code \(status))"))
      }

    case .failure(let message):
      fail(.connection(message))
    }
  }

  private func fail(_ error: GoogleSpeechError) {
    if waiter != nil {
      resolveLocked(.failure(error))
    } else if failure == nil {
      failure = error
      closeLocked()
    }
  }

  private func resolveLocked(_ result: Result<String, GoogleSpeechError>) {
    guard let waiter else { return }
    self.waiter = nil
    closeLocked()
    waiter.resume(with: result.mapError { $0 as Error })
  }

  private func closeLocked() {
    stream?.cancel()
    stream = nil
  }
}
