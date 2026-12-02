import Foundation
import Testing
@testable import JustSpeakCore

/// Mock bidirectional gRPC stream for testing `GoogleDictation` without network I/O.
private final class MockGRPCStream: GRPCStream, @unchecked Sendable {
  private let lock = NSLock()
  private var _onEvent: (@Sendable (GRPCStreamEvent) -> Void)?
  private(set) var startedHeaders: [(String, String)]?
  private(set) var sentPayloads: [Data] = []
  private(set) var finishedSending = false
  private(set) var cancelled = false

  var onFinishSending: (@Sendable (MockGRPCStream) -> Void)?

  var onEvent: (@Sendable (GRPCStreamEvent) -> Void)? {
    get { lock.withLock { _onEvent } }
    set { lock.withLock { _onEvent = newValue } }
  }

  func start(headers: [(String, String)]) {
    lock.withLock { startedHeaders = headers }
  }

  func send(_ payload: Data) {
    lock.withLock { sentPayloads.append(payload) }
  }

  func finishSending() {
    let hook: (@Sendable (MockGRPCStream) -> Void)? = lock.withLock {
      finishedSending = true
      return onFinishSending
    }
    hook?(self)
  }

  func cancel() {
    lock.withLock {
      cancelled = true
      _onEvent = nil
    }
  }

  func emit(_ event: GRPCStreamEvent) {
    let cb = lock.withLock { _onEvent }
    cb?(event)
  }
}

@Suite struct GoogleSpeechTranscriptionTests {
  /// Helper to encode a synthetic `StreamingRecognizeResponse` protobuf message.
  private func encodeResponse(_ results: [(transcript: String, isFinal: Bool, stability: Float)]) -> Data {
    var w = ProtoWriter()
    for r in results {
      w.writeMessage(field: 6) { res in
        res.writeMessage(field: 1) { alt in
          alt.writeString(field: 1, value: r.transcript)
        }
        res.writeBool(field: 2, value: r.isFinal)
        res.writeFloat(field: 3, value: r.stability)
      }
    }
    return w.data
  }

  @Test func hostAndRecognizerPaths() {
    #expect(GoogleSpeechProtocol.host(for: "us") == "us-speech.googleapis.com")
    #expect(GoogleSpeechProtocol.host(for: "eu") == "eu-speech.googleapis.com")
    #expect(GoogleSpeechProtocol.host(for: "global") == "speech.googleapis.com")
    #expect(GoogleSpeechProtocol.host(for: "") == "speech.googleapis.com")

    #expect(GoogleSpeechProtocol.recognizerPath(projectID: "proj-1", location: "us", recognizer: "_")
      == "projects/proj-1/locations/us/recognizers/_")
    #expect(GoogleSpeechProtocol.recognizerPath(projectID: "proj-1", location: "", recognizer: "")
      == "projects/proj-1/locations/global/recognizers/_")
  }

  @Test func effectiveLanguagesAndPhraseSanitization() {
    var cfg = Config.ASR.Google()
    #expect(GoogleSpeechProtocol.effectiveLanguages(config: cfg, model: "chirp_3") == ["auto"])
    #expect(GoogleSpeechProtocol.effectiveLanguages(config: cfg, model: "latest_long") == ["en-US"])
    cfg.languages = ["en-US", "cmn-Hans-CN", " "]
    #expect(GoogleSpeechProtocol.effectiveLanguages(config: cfg, model: "chirp_3") == ["en-US", "cmn-Hans-CN"])

    #expect(GoogleSpeechProtocol.sanitizePhrases(["Mercury", "line\nbreak", "  ", "Mercury", "a\tb"])
      == ["Mercury", "line break", "a b"])
  }

  @Test func protobufConfigRequestAndResponseRoundTrip() throws {
    var cfg = Config.ASR.Google()
    cfg.prompt = "Software engineering dictation"
    let bytes = GoogleSpeechProtocol.encodeStreamingConfigRequest(
      recognizer: "projects/p/locations/us/recognizers/_",
      model: "chirp_3",
      config: cfg,
      hotwords: ["Mercury", "sherpa-onnx"],
      streaming: true
    )

    // Verify top-level StreamingRecognizeRequest fields (recognizer=3, streaming_config=6)
    var r = ProtoReader(bytes)
    var seenRecognizer: String?
    var seenStreamingConfig = false
    while let (field, wire) = try r.readTag() {
      switch field {
      case 3: seenRecognizer = try r.readString()
      case 6:
        let sc = try r.readBytes()
        seenStreamingConfig = !sc.isEmpty
      default: try r.skip(wireType: wire)
      }
    }
    #expect(seenRecognizer == "projects/p/locations/us/recognizers/_")
    #expect(seenStreamingConfig)

    // Verify StreamingRecognizeResponse decoding
    let respData = encodeResponse([
      ("Hello world.", true, 0),
      ("how are", false, 0.85),
    ])
    let decoded = try GoogleSpeechProtocol.decodeStreamingResponse(respData)
    #expect(decoded.results.count == 2)
    #expect(decoded.results[0].transcript == "Hello world.")
    #expect(decoded.results[0].isFinal == true)
    #expect(decoded.results[1].transcript == "how are")
    #expect(decoded.results[1].isFinal == false)
    #expect(abs(decoded.results[1].stability - 0.85) < 1e-5)
  }

  @Test func transcriptAccumulatorHandlesInterimsFinalsAndCJK() {
    var acc = GoogleTranscriptAccumulator()

    #expect(acc.apply(GoogleStreamingResponse(results: [
      .init(transcript: "hel", isFinal: false),
    ])) == "hel")
    // Duplicate text does not re-emit
    #expect(acc.apply(GoogleStreamingResponse(results: [
      .init(transcript: "hel", isFinal: false),
    ])) == nil)
    // Revised interim replaces previous interim
    #expect(acc.apply(GoogleStreamingResponse(results: [
      .init(transcript: "hello world", isFinal: false),
    ])) == "hello world")
    // Finalized segment locks in + new interim appends with space
    #expect(acc.apply(GoogleStreamingResponse(results: [
      .init(transcript: "Hello world.", isFinal: true),
      .init(transcript: "Next", isFinal: false),
    ])) == "Hello world. Next")
    // Finalizing the second segment clears interim
    #expect(acc.apply(GoogleStreamingResponse(results: [
      .init(transcript: "Next sentence.", isFinal: true),
    ])) == "Hello world. Next sentence.")
    #expect(acc.finalText == "Hello world. Next sentence.")
    #expect(acc.partialCount == 4)

    // CJK joining has no extra spaces
    var cjk = GoogleTranscriptAccumulator()
    _ = cjk.apply(GoogleStreamingResponse(results: [.init(transcript: "你好", isFinal: true)]))
    _ = cjk.apply(GoogleStreamingResponse(results: [.init(transcript: "世界", isFinal: true)]))
    #expect(cjk.finalText == "你好世界")

    // Chirp 3 next-segment interim emitted before previous utterance finalizes must not wipe out live display
    var guarded = GoogleTranscriptAccumulator()
    #expect(guarded.apply(GoogleStreamingResponse(results: [
      .init(transcript: "Best practice for API key security is never expose your key.", isFinal: false),
    ])) == "Best practice for API key security is never expose your key.")
    // Transient short unrelated interim suppressed
    #expect(guarded.apply(GoogleStreamingResponse(results: [
      .init(transcript: "is", isFinal: false),
    ])) == nil)
    // Previous utterance finalizes (matches lastEmitted -> no redundant partial)
    #expect(guarded.apply(GoogleStreamingResponse(results: [
      .init(transcript: "Best practice for API key security is never expose your key.", isFinal: true),
    ])) == nil)
    // Next segment streams cleanly appended
    #expect(guarded.apply(GoogleStreamingResponse(results: [
      .init(transcript: "Use separate keys.", isFinal: false),
    ])) == "Best practice for API key security is never expose your key. Use separate keys.")
  }

  @Test func recognizeRESTEncodeAndDecode() throws {
    // Auto language mode folds hotwords into customPromptConfig (omitting adaptation to avoid STT V2 NOT_FOUND).
    var autoCfg = Config.ASR.Google()
    autoCfg.prompt = "Use camelCase"
    let autoBody = GoogleSpeechProtocol.encodeRecognizeRESTBody(
      pcm: Data([0x00, 0x01, 0x02, 0x03]),
      model: "chirp_3",
      config: autoCfg,
      hotwords: ["JustSpeak"]
    )
    let autoRecCfg = autoBody["config"] as! [String: Any]
    #expect(autoRecCfg["model"] as? String == "chirp_3")
    #expect(autoRecCfg["languageCodes"] as? [String] == ["auto"])
    #expect((autoRecCfg["features"] as? [String: Any])?["enableAutomaticPunctuation"] as? Bool == true)
    let autoPrompt = ((autoRecCfg["features"] as? [String: Any])?["customPromptConfig"] as? [String: Any])?["customPrompt"] as? String
    #expect(autoPrompt?.contains("Use camelCase") == true)
    #expect(autoPrompt?.contains("JustSpeak") == true)
    #expect(autoRecCfg["adaptation"] == nil)
    #expect(autoBody["content"] as? String == Data([0x00, 0x01, 0x02, 0x03]).base64EncodedString())
    _ = try JSONSerialization.data(withJSONObject: autoBody)

    // Explicit language mode sends hotwords via native adaptation.phraseSets.inlinePhraseSet.
    var explicitCfg = Config.ASR.Google()
    explicitCfg.languages = ["en-US"]
    explicitCfg.prompt = "Use camelCase"
    let explicitBody = GoogleSpeechProtocol.encodeRecognizeRESTBody(
      pcm: Data([0x00, 0x01]),
      model: "chirp_3",
      config: explicitCfg,
      hotwords: ["JustSpeak"]
    )
    let explicitRecCfg = explicitBody["config"] as! [String: Any]
    #expect(explicitRecCfg["languageCodes"] as? [String] == ["en-US"])
    #expect(explicitRecCfg["adaptation"] != nil)
    #expect(((explicitRecCfg["features"] as? [String: Any])?["customPromptConfig"] as? [String: Any])?["customPrompt"] as? String == "Use camelCase")

    // latest_long sends native adaptation and omits chirp_3-only customPromptConfig
    let latestBody = GoogleSpeechProtocol.encodeRecognizeRESTBody(
      pcm: Data([0x00, 0x01]),
      model: "latest_long",
      config: explicitCfg,
      hotwords: ["JustSpeak"]
    )
    let latestRecCfg = latestBody["config"] as! [String: Any]
    #expect(latestRecCfg["model"] as? String == "latest_long")
    #expect(latestRecCfg["adaptation"] != nil)
    #expect((latestRecCfg["features"] as? [String: Any])?["customPromptConfig"] == nil)

    let okJSON = Data(#"{"results":[{"alternatives":[{"transcript":"First."}]},{"alternatives":[{"transcript":"Second."}]}]}"#.utf8)
    #expect(try GoogleSpeechProtocol.decodeRecognizeRESTResponse(okJSON) == "First. Second.")

    let errJSON = Data(#"{"error":{"code":400,"message":"bad request"}}"#.utf8)
    #expect(throws: GoogleSpeechError.server("bad request")) {
      try GoogleSpeechProtocol.decodeRecognizeRESTResponse(errJSON)
    }
  }

  @Test func dictationStreamsPartialsAndFinishes() async throws {
    let account = GoogleServiceAccount(projectID: "p", privateKey: "k", clientEmail: "e@p.iam.gserviceaccount.com")
    let tokens = GoogleTokenProvider(account: account) { _, now in
      GoogleAccessToken(token: "test-token", expiresAt: now.addingTimeInterval(3600))
    }
    let mockStream = MockGRPCStream()
    let resp1 = encodeResponse([("hello", false, 0.5)])
    let resp2 = encodeResponse([("Hello world.", true, 0)])
    mockStream.onFinishSending = { stream in
      stream.emit(.message(resp1))
      stream.emit(.message(resp2))
      stream.emit(.closed(status: 0, message: nil))
    }

    let transcriber = GoogleTranscriber(
      config: .init(),
      hotwords: ["Mercury"],
      account: account,
      tokenProvider: tokens,
      streamFactory: { _ in mockStream }
    )

    final class Box: @unchecked Sendable {
      let lock = NSLock()
      var partials: [String] = []
      func append(_ s: String) { lock.withLock { partials.append(s) } }
    }
    let box = Box()

    let session = try transcriber.makeSession(onPartial: { box.append($0) })
    // Feed 400 ms of audible signal (0.1 amplitude -> RMS 0.1 > 0.003)
    session.feed([Float](repeating: 0.1, count: 6_400))
    let result = try await session.finish()

    #expect(result.text == "Hello world.")
    #expect(result.durationMs == 400)
    #expect(box.partials == ["hello", "Hello world."])
    // First sent payload is config, followed by >=1 audio payload
    #expect(mockStream.sentPayloads.count >= 2)
    #expect(mockStream.finishedSending == true)
  }

  @Test func dictationGatesSilenceWithoutCommitting() async throws {
    let account = GoogleServiceAccount(projectID: "p", privateKey: "k", clientEmail: "e@p.iam.gserviceaccount.com")
    let tokens = GoogleTokenProvider(account: account) { _, now in
      GoogleAccessToken(token: "test-token", expiresAt: now.addingTimeInterval(3600))
    }
    let mockStream = MockGRPCStream()
    let transcriber = GoogleTranscriber(
      config: .init(),
      hotwords: [],
      account: account,
      tokenProvider: tokens,
      streamFactory: { _ in mockStream }
    )
    let session = try transcriber.makeSession()
    // Feed 500 ms of near-silence
    session.feed([Float](repeating: 0.0001, count: 8_000))
    let result = try await session.finish()
    #expect(result.text == "")
    #expect(mockStream.finishedSending == false)
    #expect(mockStream.cancelled == true)
  }

  @Test func dictationRetriesWholeClipOnStreamFailure() async throws {
    let account = GoogleServiceAccount(projectID: "p", privateKey: "k", clientEmail: "e@p.iam.gserviceaccount.com")
    let tokens = GoogleTokenProvider(account: account) { _, now in
      GoogleAccessToken(token: "test-token", expiresAt: now.addingTimeInterval(3600))
    }
    let mockStream = MockGRPCStream()
    mockStream.onFinishSending = { stream in
      stream.emit(.closed(status: 14, message: "service unavailable"))
    }

    var cfg = Config.ASR.Google()
    cfg.retryModel = "chirp_2"

    final class RetryCapture: @unchecked Sendable {
      let lock = NSLock()
      var model: String?
      var pcmBytes = 0
    }
    let capture = RetryCapture()

    let transcriber = GoogleTranscriber(
      config: cfg,
      hotwords: [],
      account: account,
      tokenProvider: tokens,
      streamFactory: { _ in mockStream },
      retryHandler: { pcm, model in
        capture.lock.withLock {
          capture.model = model
          capture.pcmBytes = pcm.count
        }
        return "Recovered transcript."
      }
    )

    let session = try transcriber.makeSession()
    session.feed([Float](repeating: 0.1, count: 6_400))  // 400 ms -> 12,800 bytes PCM16
    let result = try await session.finish()

    #expect(result.text == "Recovered transcript.")
    #expect(result.logDetail.contains("retry=chirp_2"))
    #expect(capture.model == "chirp_2")
    #expect(capture.pcmBytes == 12_800)
  }

  @Test func missingCredentialsThrowsSynchronously() {
    let transcriber = GoogleTranscriber(config: .init(), hotwords: [], credentialsPath: nil)
    #expect(throws: GoogleSpeechError.missingCredentials) {
      _ = try transcriber.makeSession()
    }
  }
}
