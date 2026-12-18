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
    public enum Provider: String, Codable, Sendable, CaseIterable { case openai, gemini, local }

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

    /// Gemini Transcribe Live handles transcription and cleanup in one audio session.
    public struct Gemini: Codable, Equatable, Sendable {
      public var apiKey = ""
      /// BCP-47 language hints. An empty list enables automatic detection and code-switching.
      public var languages: [String] = []
      /// Release through completion, including a possible same-model retry.
      public var timeoutMs = 10_000
    }

    public var provider = Provider.openai
    public var openai = OpenAI()
    public var gemini = Gemini()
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

    public static let geminiEndpoint = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
    static let mercuryEndpoint = "https://api.inceptionlabs.ai/v1/chat/completions"

    public var enabled = true
    public var endpoint = geminiEndpoint
    public var model = "gemini-3.5-flash-lite"
    public var reasoningEffort = "minimal"
    /// Start a possible rewrite on release while waiting for the final cloud transcript.
    public var overlap = true
    public var timeoutMs = 2500
    /// Transcripts shorter than this many characters are inserted as-is.
    public var minChars = 6
    /// Empty = GEMINI_API_KEY from the environment or ~/.config/just-speak/.env.
    public var apiKey = ""
    /// nil = built-in prompt (see Rewriter.defaultSystemPrompt).
    public var systemPrompt: String? = nil
    /// Per-app rules keyed by bundle identifier, glob pattern ("com.jetbrains.*"), or app name ("Slack").
    public var appOverrides: [String: AppOverride] = [:]

    var keyVariable: String? {
      switch endpoint {
      case Self.geminiEndpoint: "GEMINI_API_KEY"
      case Self.mercuryEndpoint: "INCEPTION_API_KEY"
      default: nil
      }
    }
  }

  public struct Output: Codable, Equatable, Sendable {
    public enum Method: String, Codable, Sendable { case type, ax, paste }
    public enum Newlines: String, Codable, Sendable { case shiftReturn, keep, space }
    public var method = Method.type
    /// When a CJK input method is active, briefly switch to an ASCII layout while typing.
    public var switchToAsciiInputSource = true
    /// shiftReturn avoids sending a chat message halfway through; keep types a bare return.
    public var newlines = Newlines.shiftReturn
    /// Type the recognizer's current hypothesis while speaking. The final text replaces it at release.
    public var stream = true
  }

  public struct Feedback: Codable, Equatable, Sendable {
    /// Show the voice indicator at the bottom of the screen during dictation.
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
    let user: Any
    do {
      user = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
    } catch {
      throw ConfigError.invalid("not valid JSON (\(error.localizedDescription))")
    }
    guard let userDict = user as? [String: Any] else { throw ConfigError.invalid("top level must be an object") }
    try validateJSONValue(userDict, path: [])
    // Preserve partial Mercury configurations without mixing the two providers' defaults.
    var base = Config()
    if let r = userDict["rewrite"] as? [String: Any],
       r["endpoint"] as? String == Rewrite.mercuryEndpoint ||
       (r["endpoint"] == nil && (r["model"] as? String == "mercury-3" || r["reasoningEffort"] as? String == "instant")) {
      base.rewrite.endpoint = Rewrite.mercuryEndpoint
      base.rewrite.model = "mercury-3"
      base.rewrite.reasoningEffort = "instant"
    }
    let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as! [String: Any]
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
    var config = try decode(Data(contentsOf: url))
    // Older first-run files pinned all three defaults. Opt in by adding a Gemini key.
    // Leave the file (including JSON5 comments), custom models and inline credentials alone.
    let r = config.rewrite
    let envFile = url.deletingLastPathComponent().appendingPathComponent(".env")
    if r.endpoint == Rewrite.mercuryEndpoint, r.model == "mercury-3", r.reasoningEffort == "instant",
       r.apiKey.isEmpty, Config().resolvedAPIKey(envFile: envFile) != nil {
      let defaults = Rewrite()
      config.rewrite.endpoint = defaults.endpoint
      config.rewrite.model = defaults.model
      config.rewrite.reasoningEffort = defaults.reasoningEffort
    }
    return config
  }

  public func prettyJSON() throws -> Data {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try enc.encode(self)
  }

  /// Only use a provider's environment key for its own endpoint. Custom servers need an explicit key.
  public func resolvedAPIKey(env: [String: String] = ProcessInfo.processInfo.environment,
                             envFile: URL = Paths.envFile) -> String? {
    Self.resolveKey(rewrite.keyVariable, override: rewrite.apiKey, env: env, envFile: envFile)
  }

  /// asr.openai.apiKey, then $OPENAI_API_KEY, then OPENAI_API_KEY in ~/.config/just-speak/.env.
  public func resolvedOpenAIKey(env: [String: String] = ProcessInfo.processInfo.environment,
                                envFile: URL = Paths.envFile) -> String? {
    Self.resolveKey("OPENAI_API_KEY", override: asr.openai.apiKey, env: env, envFile: envFile)
  }

  /// Never send another rewrite provider's inline credential to Google.
  public func resolvedGeminiKey(env: [String: String] = ProcessInfo.processInfo.environment,
                                envFile: URL = Paths.envFile) -> String? {
    let googleKey = rewrite.endpoint == Rewrite.geminiEndpoint ? rewrite.apiKey : ""
    let key = asr.gemini.apiKey.isEmpty ? googleKey : asr.gemini.apiKey
    return Self.resolveKey("GEMINI_API_KEY", override: key, env: env, envFile: envFile)
  }

  private static func resolveKey(_ name: String?, override: String, env: [String: String], envFile: URL) -> String? {
    if !override.isEmpty { return override }
    guard let name else { return nil }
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

extension Config {
  /// Only edit the provider in the on-disk file. A menu click must not pin defaults,
  /// overwrite newer edits, or discard JSON5 comments and settings from newer versions.
  public static func selectProvider(_ provider: ASR.Provider, at url: URL = Paths.configFile) throws {
    let data = try Data(contentsOf: url)
    let current = try decode(data)
    guard current.asr.provider != provider else { return }
    let source = String(decoding: data, as: UTF8.self)
    guard var root = try JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any]
    else { throw ConfigError.invalid("top level must be an object") }
    var asr = root["asr"] as? [String: Any] ?? [:]
    let value = "\"\(provider.rawValue)\""
    let pattern: String
    let replacement: String
    if asr["provider"] != nil {
      pattern = #"["'](?:gemini|openai|local)["']|\bnull\b"#
      replacement = value
    } else if root["asr"] is [String: Any] {
      pattern = #"\{"#
      replacement = "{\"provider\": \(value)" + (asr.isEmpty ? "" : ",")
    } else {
      pattern = root["asr"] == nil ? #"\{"# : #"\bnull\b"#
      let object = "{\"provider\": \(value)}"
      replacement = root["asr"] == nil ? "{\"asr\": \(object)" + (root.isEmpty ? "" : ",") : object
    }
    asr["provider"] = provider.rawValue
    root["asr"] = asr
    // Validate the whole document, so a match in a comment, string or unrelated object is harmless.
    let regex = try NSRegularExpression(pattern: pattern)
    for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
      guard let range = Range(match.range, in: source) else { continue }
      let edited = Data(source.replacingCharacters(in: range, with: replacement).utf8)
      guard let parsed = try? JSONSerialization.jsonObject(with: edited, options: .json5Allowed) as? NSDictionary,
            parsed.isEqual(to: root) else { continue }
      try edited.write(to: url, options: .atomic)
      return
    }
    throw ConfigError.invalid("could not update asr.provider without changing other settings")
  }
}
