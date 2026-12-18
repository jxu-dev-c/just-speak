import Foundation
import os
import Testing
@testable import JustSpeakCore

/// A socket controlled by the test. Record full outbound messages so mode isolation and the
/// ordering of setup, audio and manual turn boundaries can be checked without any API keys.
final class ScriptedSocket: RealtimeTransport, @unchecked Sendable {
  typealias Event = Result<String, SocketFailure>
  private let receiver = OSAllocatedUnfairLock<(@Sendable (Event) -> Void)?>(initialState: nil)
  private let messages = OSAllocatedUnfairLock(initialState: [Data]())
  private let closed = OSAllocatedUnfairLock(initialState: false)
  private let script: @Sendable (ScriptedSocket, [String: Any]) -> Void

  init(_ script: @escaping @Sendable (ScriptedSocket, [String: Any]) -> Void = { _, _ in }) {
    self.script = script
  }

  func start(_ receive: @escaping @Sendable (Event) -> Void) { receiver.withLock { $0 = receive } }
  func close() { closed.withLock { $0 = true } }
  func send(_ message: [String: Any]) {
    let encoded = try! JSONSerialization.data(withJSONObject: message)
    messages.withLock { $0.append(encoded) }
    script(self, message)
  }

  var isClosed: Bool { closed.withLock { $0 } }
  var sent: [[String: Any]] {
    messages.withLock { $0 }.map { try! JSONSerialization.jsonObject(with: $0) as! [String: Any] }
  }
  var inputs: [[String: Any]] { sent.compactMap { $0["realtimeInput"] as? [String: Any] } }

  func emit(_ json: String) { receiver.withLock { $0 }?(.success(json)) }
  func disconnect() { receiver.withLock { $0 }?(.failure(SocketFailure(message: "disconnected"))) }
  func complete(_ text: String) {
    let msg = ["serverContent": ["inputTranscription": ["text": text]]]
    emit(String(decoding: try! JSONSerialization.data(withJSONObject: msg), as: UTF8.self))
    emit(#"{"serverContent":{"generationComplete":true}}"#)
    emit(#"{"voiceActivity":{"type":"ACTIVITY_END"}}"#)
  }

  var mode: String? {
    let setup = sent.first?["setup"] as? [String: Any]
    return (setup?["inputAudioTranscription"] as? [String: Any])?["mode"] as? String
  }

  static func replying(_ text: String) -> ScriptedSocket {
    ScriptedSocket { socket, message in
      if message["setup"] != nil { socket.emit(#"{"setupComplete":{}}"#) }
      if (message["realtimeInput"] as? [String: Any])?["activityEnd"] != nil { socket.complete(text) }
    }
  }
}

@Suite struct GeminiTranscriptionTests {
  let voice = [Float](repeating: 0.05, count: 8_000)

  private func google(_ socket: ScriptedSocket, timeout: Int = 500) -> GeminiTranscriber {
    var cfg = Config.ASR.Gemini()
    cfg.languages = ["en-US", "cmn-Hans-CN"]
    cfg.timeoutMs = timeout
    return GeminiTranscriber(config: cfg, hotwords: ["  Swift ", "Swift", "中文"], apiKey: "google") { request in
      #expect(request.url == GeminiProtocol.url)
      #expect(request.url?.query == nil)
      #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "google")
      #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
      return socket
    }
  }

  @Test func earlyReleaseQueuesEverySampleUntilSetupThenCommitsOnce() async throws {
    let socket = ScriptedSocket { socket, msg in
      if (msg["realtimeInput"] as? [String: Any])?["activityEnd"] != nil {
        socket.emit(#"{"serverContent":{"inputTranscription":{"text":"Final text."}},"voiceActivity":{"type":"ACTIVITY_END"}}"#)
      }
    }
    let session = try google(socket).makeSession(smart: true)
    #expect(session.sampleRate == 16_000)
    let setup = try #require(socket.sent.first?["setup"] as? [String: Any])
    #expect(setup["model"] as? String == "models/gemini-transcribe-live-1")
    let generation = try #require(setup["generationConfig"] as? [String: Any])
    #expect(generation["responseModalities"] as? [String] == ["TEXT"])
    let rt = try #require(setup["realtimeInputConfig"] as? [String: Any])
    #expect((rt["automaticActivityDetection"] as? [String: Bool])?["disabled"] == true)
    let options = try #require(setup["inputAudioTranscription"] as? [String: Any])
    #expect(options["mode"] as? String == "SMART")
    #expect(options["customVocabulary"] as? [String] == ["Swift", "中文"])
    #expect(options["languageCodes"] as? [String] == ["en-US", "cmn-Hans-CN"])
    session.feed(voice)
    session.feed(voice.map { -$0 })
    let done = Task { try await session.finish() }
    try await Task.sleep(for: .milliseconds(15))
    #expect(socket.sent.count == 1)
    socket.emit(#"{"setupComplete":{"sessionId":"abc"}}"#)
    socket.emit(#"{"setupComplete":{}}"#)
    let result = try await done.value
    #expect(result.text == "Final text.")
    #expect(result.durationMs == 1000)
    #expect(socket.isClosed)
    #expect(socket.inputs.first?["activityStart"] != nil)
    #expect(socket.inputs.last?["activityEnd"] != nil)
    #expect(socket.inputs.filter { $0["activityEnd"] != nil }.count == 1)
    var data = Data()
    for input in socket.inputs.dropFirst().dropLast() {
      let audio = try #require(input["audio"] as? [String: String])
      #expect(audio["mimeType"] == "audio/pcm;rate=16000")
      data.append(try #require(Data(base64Encoded: audio["data"]!)))
    }
    #expect(data == RealtimeProtocol.pcm16(voice + voice.map { -$0 }))
  }

  @Test func interimHypothesesReplaceEachOtherAndCannotBecomeFinal() async throws {
    let socket = ScriptedSocket.replying("On Tuesday.")
    let partials = OSAllocatedUnfairLock(initialState: [String]())
    let session = try google(socket).makeSession(smart: true) { text in partials.withLock { $0.append(text) } }
    session.feed(voice)
    socket.emit(#"{"serverContent":{"interimInputTranscription":{"text":"On Monday"}}}"#)
    socket.emit(#"{"serverContent":{"interimInputTranscription":{"text":"On Tuesday"}}}"#)
    socket.emit(#"{"serverContent":{"interimInputTranscription":{"text":"On Tuesday"}}}"#)
    let result = try await session.finish()
    #expect(partials.withLock { $0 } == ["On Monday", "On Tuesday"])
    #expect(result.text == "On Tuesday.")
  }

  @Test func smartReplacesSnapshotsAndVerbatimAppendsSegments() async throws {
    for smart in [true, false] {
      let socket = ScriptedSocket { socket, msg in
        if msg["setup"] != nil { socket.emit(#"{"setupComplete":{}}"#) }
        if (msg["realtimeInput"] as? [String: Any])?["activityEnd"] != nil {
          socket.emit(#"{"serverContent":{"inputTranscription":{"text":"First."}}}"#)
          socket.complete(smart ? "First. Second." : "Second.")
        }
      }
      let session = try google(socket).makeSession(smart: smart)
      session.feed(voice)
      #expect(try await session.finish().text == "First. Second.")
    }
  }

  @Test func unexpectedOrInvalidServerMessagesFailClosed() async throws {
    for response in ["{", #"{"error":{"code":401}}"#, #"{"voiceActivity":{"type":"ACTIVITY_END"}}"#] {
      let socket = ScriptedSocket()
      let session = try google(socket).makeSession(smart: true)
      session.feed(voice)
      socket.emit(response)
      await #expect(throws: GeminiError.self) { try await session.finish() }
      #expect(socket.isClosed)
    }
  }

  @Test func smartAndVerbatimNeverUseATextModelEvenWithCustomOverrides() async throws {
    for enabled in [true, false] {
      var cfg = Config()
      cfg.asr.provider = .gemini
      cfg.rewrite.endpoint = "https://example.invalid/never-send"
      cfg.rewrite.systemPrompt = "Custom"
      cfg.rewrite.appOverrides = ["com.example": .init(enabled: enabled)]
      cfg.replacements = ["dot env": ".env"]
      let socket = ScriptedSocket.replying("Please open the dot env file.")
      let pipeline = DictationPipeline(config: cfg.forApp(bundleID: "com.example"), engine: .gemini(google(socket)))
      let session = try pipeline.makeSession()
      pipeline.warmUp()
      session.feed(voice)
      let result = try #require(try await pipeline.finish(session))
      #expect(socket.mode == (enabled ? "SMART" : "VERBATIM"))
      #expect(result.text == "Please open the .env file.")
      #expect(result.rewriteMs == nil && result.rewritten == nil)
      #expect(result.rewriteError == nil && result.overlap == "off")
    }
  }

  @Test func noSpeechDoesNotEndATurn() async throws {
    let socket = ScriptedSocket.replying("Noise.")
    let session = try google(socket).makeSession(smart: true)
    session.feed(Array(voice.prefix(3_840)) + [Float](repeating: 0, count: 16_000))
    let result = try await session.finish()
    #expect(result.text.isEmpty && socket.isClosed)
    #expect(!socket.inputs.contains { $0["activityEnd"] != nil })
  }

  @Test func quietInputIsBoostedWithoutClippingLouderSpeech() async throws {
    let socket = ScriptedSocket.replying("Quiet speech.")
    let session = try google(socket).makeSession(smart: true)
    let quiet = [Float](repeating: 0.02, count: 4_800)
    let loud = [Float](repeating: -0.9, count: 4_800)
    session.feed(quiet)
    session.feed(loud)
    _ = try await session.finish()
    let buffers = socket.inputs.compactMap { ($0["audio"] as? [String: String])?["data"] }
    let pcm = buffers.reduce(into: Data()) { $0.append(Data(base64Encoded: $1)!) }
    #expect(pcm == RealtimeProtocol.pcm16(quiet.map { $0 * 16 } + loud))
  }

  @Test func missingKeyFailsBeforeConnecting() {
    let google = GeminiTranscriber(config: .init(), hotwords: [], apiKey: nil) { _ in
      Issue.record("unexpected connection")
      return ScriptedSocket()
    }
    #expect(throws: GeminiError.self) { try google.makeSession(smart: true) }
  }

  @Test func timeoutAndDisconnectDoNotReturnAnInterimOrSwitchProviders() async throws {
    for disconnect in [true, false] {
      let socket = ScriptedSocket()
      let session = try google(socket, timeout: 30).makeSession(smart: true)
      session.feed(voice)
      socket.emit(#"{"setupComplete":{}}"#)
      socket.emit(#"{"serverContent":{"interimInputTranscription":{"text":"stale"}}}"#)
      if disconnect { socket.disconnect() }
      await #expect(throws: GeminiError.self) { try await session.finish() }
      #expect(socket.isClosed)
      socket.complete("late")
    }
  }

  @Test func cancelIgnoresLateEvents() async throws {
    let socket = ScriptedSocket()
    let session = try google(socket).makeSession(smart: true) { _ in Issue.record("late partial") }
    session.feed(voice)
    session.cancel()
    socket.emit(#"{"setupComplete":{}}"#)
    socket.emit(#"{"serverContent":{"interimInputTranscription":{"text":"too late"}}}"#)
    for _ in 0..<100 where !socket.isClosed { try await Task.sleep(for: .milliseconds(2)) }
    #expect(socket.isClosed)
    #expect(socket.inputs.isEmpty)
  }

  @Test func missingVoiceEditOutputRecoversOnlyOnTheSameModel() async throws {
    let primary = ScriptedSocket { socket, msg in
      if msg["setup"] != nil { socket.emit(#"{"setupComplete":{}}"#) }
      if (msg["realtimeInput"] as? [String: Any])?["activityEnd"] != nil {
        socket.emit(#"{"serverContent":{"interimInputTranscription":{"text":"删除所有"}}}"#)
        socket.emit(#"{"voiceActivity":{"type":"ACTIVITY_END"}}"#)
      }
    }
    let retry = ScriptedSocket.replying("删除所有内容。")
    let sockets = OSAllocatedUnfairLock(initialState: [primary, retry])
    let google = GeminiTranscriber(config: .init(), hotwords: [], apiKey: "k") { request in
      #expect(request.url == GeminiProtocol.url)
      return sockets.withLock { $0.removeFirst() }
    }
    let session = try google.makeSession(smart: true)
    session.feed(voice)
    let result = try await session.finish()
    #expect(result.text == "删除所有内容。")
    #expect(primary.mode == "SMART")
    #expect(retry.mode == "VERBATIM")
    #expect(result.geminiOutput == .recovered)
    #expect(result.durationMs == 500)
  }
}
