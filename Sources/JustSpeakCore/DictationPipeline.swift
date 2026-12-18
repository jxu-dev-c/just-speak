import Foundation
import os

/// A mode owns only its own clients. In particular Gemini Live never constructs or warms up
/// a second model, even when the rewrite configuration points at another provider.
public enum DictationEngine: Sendable {
  case openAI(OpenAITranscriber, Rewriter)
  case gemini(GeminiTranscriber)
  case local(Transcriber, Rewriter)

  public init(config: Config, reusing previous: Self? = nil) {
    func rewriter() -> Rewriter { Rewriter(config: config.rewrite, apiKey: config.resolvedAPIKey()) }
    switch config.asr.provider {
    case .openai:
      self = .openAI(OpenAITranscriber(config: config.asr.openai, hotwords: config.hotwords,
                                       apiKey: config.resolvedOpenAIKey()), rewriter())
    case .gemini:
      self = .gemini(GeminiTranscriber(config: config.asr.gemini, hotwords: config.hotwords,
                                      apiKey: config.resolvedGeminiKey()))
    case .local:
      let spec = Transcriber.ModelSpec(dir: config.modelDirURL, numThreads: config.asr.numThreads)
      let model: Transcriber
      if case .local(let loaded, _) = previous {
        // Keep a warm recognizer when editing hotwords, prompts or other non-model settings.
        model = loaded
        model.update(spec: spec, unloadAfterIdleMinutes: config.asr.unloadAfterIdleMinutes)
      } else {
        model = Transcriber(spec: spec, unloadAfterIdleMinutes: config.asr.unloadAfterIdleMinutes)
      }
      self = .local(model, rewriter())
    }
  }
}

/// One recording. Keep the chosen mode and the target app's settings through key-up, even when
/// the user changes the menu selection or reloads config mid-dictation.
public final class DictationPipeline: Sendable {
  public struct Result: Sendable {
    public let transcript: DictationResult
    public let raw: String
    public let rewritten: String?
    public let rewriteError: String?
    public let asrMs: Int
    public let rewriteMs: Int?
    /// Elapsed time since key-up, including postprocessing, before typing or paste.
    public let readyMs: Int
    public let overlap: String
    public var text: String { rewritten ?? raw }
  }

  public let config: Config
  private let engine: DictationEngine
  private let client: Rewriter?
  private let pending = OSAllocatedUnfairLock<Rewriter.Pending?>(initialState: nil)

  public init(config: Config, engine: DictationEngine) {
    self.config = config
    self.engine = engine
    switch engine {
    case .gemini: client = nil
    case .openAI(_, let base), .local(_, let base):
      client = config.rewrite.enabled ? base.forConfig(config.rewrite) : nil
    }
  }

  public func warmUp() {
    if case .local(let model, _) = engine { model.preload() }
    client?.warmUp()
  }

  public func makeSession(onPartial: (@Sendable (String) -> Void)? = nil) throws -> any Dictation {
    switch engine {
    case .gemini(let google):
      return try google.makeSession(smart: config.rewrite.enabled, onPartial: onPartial)
    case .openAI(let ai, _):
      var preview: (@Sendable (String) -> Void)?
      if let client, config.rewrite.overlap {
        preview = { [config, pending] text in
          let input = TextReplacements.apply(text, replacements: config.replacements)
          // At most one speculative request, even if several utterances arrive at commit.
          pending.withLock {
            if $0 == nil {
              $0 = client.startAtRelease(input, hotwords: config.hotwords, replacements: config.replacements)
            }
          }
        }
      }
      return try ai.makeSession(onFinalizing: preview, onPartial: onPartial)
    case .local(let model, _):
      let options = DecodeOptions(hotwords: config.hotwords, language: config.asr.language, itn: config.asr.itn)
      return DictationSession(transcriber: model, vadModel: config.vadModelURL, options: options, onPartial: onPartial)
    }
  }

  public func finish(_ session: any Dictation, since release: Stopwatch = Stopwatch()) async throws -> Result? {
    defer { pending.withLock { $0 }?.cancel() }
    let transcript = try await session.finish()
    let asrMs = release.ms
    let raw = TextReplacements.apply(transcript.text, replacements: config.replacements)
    guard transcript.durationMs >= 300, !raw.isEmpty else { return nil }

    var rewritten: String?
    var rewriteError: String?
    var rewriteMs: Int?
    var overlap = "off"
    if let client, raw.count >= config.rewrite.minChars {
      let early = pending.withLock { $0 }
      do {
        if let result = try await early?.result(for: raw) {
          rewritten = result
          overlap = "hit"
        } else {
          if early != nil { overlap = "miss" }
          rewritten = try await client.rewrite(raw, hotwords: config.hotwords, replacements: config.replacements)
        }
      } catch {
        rewriteError = String(describing: error)
      }
      rewriteMs = release.ms - asrMs
    }
    return Result(transcript: transcript, raw: raw, rewritten: rewritten, rewriteError: rewriteError,
                  asrMs: asrMs, rewriteMs: rewriteMs, readyMs: release.ms, overlap: overlap)
  }
}
