import Foundation

public struct Config: Codable, Equatable, Sendable {
  public struct Hotkey: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case hold, toggle }
    /// rightOption | leftOption | rightCommand | rightControl | rightShift | fn
    public var key = "rightOption"
    public var mode = Mode.hold
    /// Hold mode: presses shorter than this are ignored (so a quick tap of the key does nothing).
    public var minHoldMs = 250
  }

  public struct ASR: Codable, Equatable, Sendable {
    public enum Provider: String, Codable, Sendable, CaseIterable { case openai, google, local }

    /// OpenAI realtime transcription (see RealtimeTranscription.swift).
    public struct OpenAI: Codable, Equatable, Sendable {
      public var model = "gpt-live-transcribe"
      /// minimal | low | medium | high | xhigh: how much audio context the model waits for before emitting text.
      /// Release latency measured the same (~0.5–0.7 s) at every level, so take the accuracy.
      public var delay = "medium"
      /// Expected input languages as ISO codes ("en", "zh-cn", "cmn"); empty = auto.
      public var languages: [String] = []
      /// Optional description of the recording or its setting.
      public var prompt = ""
      /// Empty = OPENAI_API_KEY from the environment or ~/.config/just-speak/.env.
      public var apiKey = ""
      /// From releasing the hotkey to the final transcript.
      public var timeoutMs = 6000
      /// On failure the whole clip is sent once more to this model; empty disables the retry.
      public var retryModel = "gpt-transcribe"
    }

    /// Google Cloud Speech-to-Text V2 streaming transcription (see GoogleSpeechTranscription.swift).
    public struct Google: Codable, Equatable, Sendable {
      /// Speech-to-Text V2 model: "latest_long" streams word-by-word (~100–300 ms partials);
      /// "chirp_3" (requires location "us"/"eu") offers higher multilingual accuracy but batches ~5 s interims.
      public var model = "latest_long"
      /// Multi-region or regional location (e.g. "global", "us", "eu").
      /// chirp_3 requires a regional or multi-regional location such as "us" or "eu".
      public var location = "global"
      /// Recognizer ID; "_" uses the implicit default recognizer.
      public var recognizer = "_"
      /// Expected input languages as BCP-47 tags (e.g. ["en-US", "cmn-Hans-CN"]);
      /// empty defaults to ["en-US"] for latest_long or ["auto"] for chirp models.
      public var languages: [String] = []
      /// Optional custom instructions/context (applied on chirp_3 via custom_prompt_config).
      public var prompt = ""
      /// Path to a Google Cloud service account JSON key (supports ~).
      /// Empty = $GOOGLE_APPLICATION_CREDENTIALS, then GOOGLE_APPLICATION_CREDENTIALS in .env,
      /// then ~/.config/just-speak/google-credentials.json if present.
      public var credentialsFile = ""
      /// Optional GCP project ID override; empty uses project_id from the service account JSON.
      public var projectId = ""
      /// Enable automatic punctuation in recognition features.
      public var automaticPunctuation = true
      /// From releasing the hotkey to the final transcript.
      public var timeoutMs = 6000
      /// On failure the whole clip is sent once more to this model; empty disables the retry.
      public var retryModel = "latest_long"
    }

    /// openai = OpenAI realtime; google = Google Cloud STT V2; local = Fun-ASR-Nano on this Mac.
    public var provider = Provider.openai
    public var openai = OpenAI()
    public var google = Google()
    // The keys below apply to the local provider only.
    public var modelDir = "~/Library/Application Support/just-speak/models/funasr-nano-int8-mmap"
    /// Silero VAD, used to split long dictation at pauses (see SpeechChunker).
    public var vadModel = "~/Library/Application Support/just-speak/models/silero_vad.onnx"
    public var numThreads = 4
    /// Empty = auto-detect. Otherwise a Fun-ASR language name, e.g. "中文", "英文", "日文".
    public var language = ""
    /// Inverse text normalization (spoken numbers → digits, etc.).
    public var itn = true
    /// Free the model after this many idle minutes; 0 keeps it resident.
    public var unloadAfterIdleMinutes = 10
  }

  public struct Rewrite: Codable, Equatable, Sendable {
    public struct AppOverride: Codable, Equatable, Sendable {
      public var enabled: Bool? = nil
      public var systemPrompt: String? = nil
      public var newlines: Output.Newlines? = nil

      public init(enabled: Bool? = nil, systemPrompt: String? = nil, newlines: Output.Newlines? = nil) {
        self.enabled = enabled
        self.systemPrompt = systemPrompt
        self.newlines = newlines
      }
    }

    public var enabled = true
    public var endpoint = "https://api.inceptionlabs.ai/v1/chat/completions"
    public var model = "mercury-3"
    public var reasoningEffort = "instant"
    public var timeoutMs = 2500
    /// Transcripts shorter than this many characters are inserted as-is.
    public var minChars = 6
    /// Empty = INCEPTION_API_KEY from the environment or ~/.config/just-speak/.env.
    public var apiKey = ""
    /// nil = built-in prompt (see Rewriter.defaultSystemPrompt).
    public var systemPrompt: String? = nil
    /// Per-app rules keyed by bundle identifier, glob pattern ("com.jetbrains.*"), or app name ("Slack").
    public var appOverrides: [String: AppOverride] = [:]
  }

  public struct Output: Codable, Equatable, Sendable {
    public enum Method: String, Codable, Sendable { case type, ax, paste }
    public enum Newlines: String, Codable, Sendable { case shiftReturn, keep, space }
    public var method = Method.type
    /// When a CJK input method is active, briefly switch to an ASCII layout while typing.
    public var switchToAsciiInputSource = true
    /// shiftReturn avoids sending a chat message halfway through; keep types a bare return.
    public var newlines = Newlines.shiftReturn
    /// Type the transcript into the field while you speak (method type): word by word with openai, a phrase at
    /// a time at your pauses with local. At release the rewritten text replaces it.
    public var stream = true
  }

  public struct Feedback: Codable, Equatable, Sendable {
    /// Floating orb at the bottom of the screen that reacts to the voice while recording.
    public var pill = true
    /// System sound names (/System/Library/Sounds); "" disables.
    public var startSound = "Tink"
    public var stopSound = "Pop"
    public var volume: Float = 0.35
  }

  public struct History: Codable, Equatable, Sendable {
    public var enabled = true
    /// Delete month files older than this many days; 0 keeps everything.
    public var retentionDays = 0
  }

  public struct Audio: Codable, Equatable, Sendable {
    /// Preferred input device UID or name; "" = macOS system default input device.
    public var inputDevice = ""
    public init(inputDevice: String = "") {
      self.inputDevice = inputDevice
    }
  }

  public var hotkey = Hotkey()
  public var hotwords: [String] = []
  /// Spoken-to-written replacements applied deterministically without using local ASR context.
  public var replacements: [String: String] = [:]
  public var asr = ASR()
  public var rewrite = Rewrite()
  public var output = Output()
  public var feedback = Feedback()
  public var history = History()
  public var audio = Audio()

  public init() {}

  public var modelDirURL: URL { URL(fileURLWithPath: Paths.expand(asr.modelDir)) }
  public var vadModelURL: URL { URL(fileURLWithPath: Paths.expand(asr.vadModel)) }
}

// MARK: - Loading

public enum ConfigError: Error, CustomStringConvertible {
  case invalid(String)
  public var description: String {
    switch self {
    case .invalid(let msg): return "config.json: \(msg)"
    }
  }
}

extension Config {
  /// Parse user JSON (JSON5 allowed: comments, trailing commas) deep-merged over the defaults,
  /// so a config file only needs the keys it changes.
  public static func decode(_ data: Data) throws -> Config {
    let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as! [String: Any]
    let user: Any
    do {
      user = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
    } catch {
      throw ConfigError.invalid("not valid JSON (\(error.localizedDescription))")
    }
    guard let userDict = user as? [String: Any] else { throw ConfigError.invalid("top level must be an object") }
    try validateJSONValue(userDict, path: [])
    let merged = deepMerge(defaults, userDict)
    do {
      return try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: merged))
    } catch let DecodingError.typeMismatch(_, ctx),
            let DecodingError.valueNotFound(_, ctx),
            let DecodingError.keyNotFound(_, ctx),
            let DecodingError.dataCorrupted(ctx) {
      let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
      throw ConfigError.invalid("bad value at \(path): \(ctx.debugDescription)")
    }
  }

  private static func validateJSONValue(_ value: Any, path: [String]) throws {
    if let num = value as? NSNumber, !num.doubleValue.isFinite {
      let loc = path.joined(separator: ".")
      throw ConfigError.invalid("bad value at \(loc): number is not finite")
    } else if let dict = value as? [String: Any] {
      for (k, v) in dict {
        try validateJSONValue(v, path: path + [k])
      }
    } else if let arr = value as? [Any] {
      for (i, v) in arr.enumerated() {
        try validateJSONValue(v, path: path + ["Index \(i)"])
      }
    }
  }

  static func deepMerge(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
    var out = base
    for (k, v) in over {
      if let b = base[k] as? [String: Any], let o = v as? [String: Any] {
        out[k] = deepMerge(b, o)
      } else if !(v is NSNull) || base[k] == nil {
        out[k] = v
      }
    }
    return out
  }

  /// Load the config file, writing the defaults on first run.
  public static func loadOrCreate(at url: URL = Paths.configFile) throws -> Config {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Config().prettyJSON().write(to: url, options: .atomic)
      return Config()
    }
    return try decode(Data(contentsOf: url))
  }

  public func prettyJSON() throws -> Data {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try enc.encode(self)
  }

  /// rewrite.apiKey, then $INCEPTION_API_KEY, then INCEPTION_API_KEY in ~/.config/just-speak/.env.
  public func resolvedAPIKey(env: [String: String] = ProcessInfo.processInfo.environment,
                             envFile: URL = Paths.envFile) -> String? {
    Self.resolveKey("INCEPTION_API_KEY", override: rewrite.apiKey, env: env, envFile: envFile)
  }

  /// asr.openai.apiKey, then $OPENAI_API_KEY, then OPENAI_API_KEY in ~/.config/just-speak/.env.
  public func resolvedOpenAIKey(env: [String: String] = ProcessInfo.processInfo.environment,
                                envFile: URL = Paths.envFile) -> String? {
    Self.resolveKey("OPENAI_API_KEY", override: asr.openai.apiKey, env: env, envFile: envFile)
  }

  /// asr.google.credentialsFile, then $GOOGLE_APPLICATION_CREDENTIALS, then GOOGLE_APPLICATION_CREDENTIALS in
  /// ~/.config/just-speak/.env, then ~/.config/just-speak/google-credentials.json if present.
  public func resolvedGoogleCredentialsPath(env: [String: String] = ProcessInfo.processInfo.environment,
                                            envFile: URL = Paths.envFile,
                                            defaultFile: URL = Paths.googleCredentialsFile) -> String? {
    if let raw = Self.resolveKey("GOOGLE_APPLICATION_CREDENTIALS", override: asr.google.credentialsFile,
                                 env: env, envFile: envFile) {
      return Paths.expand(raw)
    }
    if FileManager.default.fileExists(atPath: defaultFile.path) {
      return defaultFile.path
    }
    return nil
  }

  private static func resolveKey(_ name: String, override: String, env: [String: String], envFile: URL) -> String? {
    if !override.isEmpty { return override }
    if let k = env[name], !k.isEmpty { return k }
    guard let text = try? String(contentsOf: envFile, encoding: .utf8) else { return nil }
    for line in text.split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      if parts.count == 2, parts[0] == name {
        let v = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if !v.isEmpty { return v }
      }
    }
    return nil
  }
}
