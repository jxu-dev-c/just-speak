import Foundation
import Testing
@testable import JustSpeakCore

@Suite struct ConfigTests {
  @Test func emptyObjectGivesDefaults() throws {
    #expect(try Config.decode(Data("{}".utf8)) == Config())
  }

  @Test func partialConfigMergesOverDefaults() throws {
    let c = try Config.decode(Data(#"{"hotwords": ["Mercury"], "asr": {"numThreads": 6}}"#.utf8))
    #expect(c.hotwords == ["Mercury"])
    #expect(c.asr.numThreads == 6)
    #expect(c.asr.itn == true)                      // sibling key keeps its default
    #expect(c.rewrite.model == "gemini-3.5-flash-lite")
  }

  @Test func asrDefaultsToOpenAIAndMergesNestedKeys() throws {
    #expect(Config().asr.provider == .openai)
    let c = try Config.decode(Data(#"{"asr": {"provider": "local", "openai": {"languages": ["en"]}}}"#.utf8))
    #expect(c.asr.provider == .local)
    #expect(c.asr.openai.languages == ["en"])
    #expect(c.asr.openai.model == "gpt-live-transcribe")  // sibling key keeps its default
    #expect(c.asr.modelDir == Config().asr.modelDir)
  }

  @Test func outputStreamDefaultsOnAndCanBeTurnedOff() throws {
    #expect(Config().output.stream == true)
    let c = try Config.decode(Data(#"{"output": {"stream": false}}"#.utf8))
    #expect(c.output.stream == false)
    #expect(c.output.method == .type)  // sibling key keeps its default
  }

  @Test func json5CommentsAndTrailingCommas() throws {
    let c = try Config.decode(Data("""
      {
        // push-to-talk on the right command key
        "hotkey": { "key": "rightCommand", "mode": "toggle", },
      }
      """.utf8))
    #expect(c.hotkey.key == "rightCommand")
    #expect(c.hotkey.mode == .toggle)
  }

  @Test func systemPromptCanBeSetAndNulled() throws {
    #expect(try Config.decode(Data(#"{"rewrite": {"systemPrompt": "x"}}"#.utf8)).rewrite.systemPrompt == "x")
    #expect(try Config.decode(Data(#"{"rewrite": {"systemPrompt": null}}"#.utf8)).rewrite.systemPrompt == nil)
  }

  @Test func badValueNamesThePath() {
    #expect {
      try Config.decode(Data(#"{"output": {"method": "teleport"}}"#.utf8))
    } throws: { "\($0)".contains("output.method") }
  }

  @Test func rejectsNonFiniteJSON5NumbersAndNullArrayElements() {
    for raw in [
      #"{"feedback": {"volume": Infinity}}"#,
      #"{"feedback": {"volume": -Infinity}}"#,
      #"{"feedback": {"volume": NaN}}"#,
    ] {
      #expect {
        try Config.decode(Data(raw.utf8))
      } throws: { error in
        guard case ConfigError.invalid(let msg) = error else { return false }
        return msg.contains("feedback.volume")
      }
    }

    #expect {
      try Config.decode(Data(#"{"hotwords": [null]}"#.utf8))
    } throws: { error in
      guard case ConfigError.invalid(let msg) = error else { return false }
      return msg.contains("hotwords")
    }
  }

  @Test func roundTripsThroughPrettyJSON() throws {
    var c = Config()
    c.hotwords = ["sherpa-onnx", "大希律王"]
    c.output.method = .ax
    #expect(try Config.decode(c.prettyJSON()) == c)
  }

  @Test func apiKeyResolutionOrder() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let envFile = dir.appendingPathComponent(".env")
    try "# comment\nGEMINI_API_KEY=\"from-file\"\n".write(to: envFile, atomically: true, encoding: .utf8)

    var c = Config()
    #expect(c.resolvedAPIKey(env: [:], envFile: envFile) == "from-file")
    #expect(c.resolvedAPIKey(env: ["GEMINI_API_KEY": "from-env"], envFile: envFile) == "from-env")
    c.rewrite.apiKey = "from-config"
    #expect(c.resolvedAPIKey(env: ["GEMINI_API_KEY": "from-env"], envFile: envFile) == "from-config")
    #expect(Config().resolvedAPIKey(env: [:], envFile: dir.appendingPathComponent("missing")) == nil)
  }

  @Test func openAIKeyResolutionOrder() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let envFile = dir.appendingPathComponent(".env")
    try "GEMINI_API_KEY=gemini\nOPENAI_API_KEY='from-file'\n".write(to: envFile, atomically: true, encoding: .utf8)

    var c = Config()
    #expect(c.resolvedOpenAIKey(env: [:], envFile: envFile) == "from-file")
    #expect(c.resolvedOpenAIKey(env: ["OPENAI_API_KEY": "from-env"], envFile: envFile) == "from-env")
    c.asr.openai.apiKey = "from-config"
    #expect(c.resolvedOpenAIKey(env: ["OPENAI_API_KEY": "from-env"], envFile: envFile) == "from-config")
    #expect(c.resolvedAPIKey(env: [:], envFile: envFile) == "gemini")
  }

  @Test func providerKeysStayOnTheirOwnEndpoint() throws {
    let env = ["GEMINI_API_KEY": "google", "INCEPTION_API_KEY": "legacy"]
    var c = try Config.decode(Data(#"{"rewrite":{"model":"mercury-3"}}"#.utf8))
    #expect(c.rewrite.reasoningEffort == "instant")
    #expect(c.resolvedAPIKey(env: env) == "legacy")
    c.rewrite.endpoint = "https://generativelanguage.googleapis.com.example.org/chat/completions"
    #expect(c.resolvedAPIKey(env: env) == nil)
    c.rewrite.apiKey = "custom"
    #expect(c.resolvedAPIKey(env: env) == "custom")
    #expect(Config().resolvedAPIKey(env: ["INCEPTION_API_KEY": "legacy"], envFile: URL(filePath: "/dev/null")) == nil)
  }

  @Test func oldFirstRunConfigUsesGeminiKeyWithoutChangingOtherSettings() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("config.json")
    try "GEMINI_API_KEY=test".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
    var old = Config()
    old.rewrite.endpoint = "https://api.inceptionlabs.ai/v1/chat/completions"
    old.rewrite.model = "mercury-3"
    old.rewrite.reasoningEffort = "instant"
    old.rewrite.systemPrompt = "Keep my tone."
    old.rewrite.enabled = false
    old.rewrite.timeoutMs = 1234
    try old.prettyJSON().write(to: file)
    var expected = old
    expected.rewrite.endpoint = Config().rewrite.endpoint
    expected.rewrite.model = Config().rewrite.model
    expected.rewrite.reasoningEffort = Config().rewrite.reasoningEffort
    #expect(try Config.loadOrCreate(at: file) == expected)
    #expect(try Data(contentsOf: file) == old.prettyJSON())

    old.rewrite.apiKey = "private"
    try old.prettyJSON().write(to: file)
    #expect(try Config.loadOrCreate(at: file) == old)
    old.rewrite.apiKey = ""
    old.rewrite.model = "custom"
    try old.prettyJSON().write(to: file)
    #expect(try Config.loadOrCreate(at: file) == old)
  }
}

@Suite struct DictationModeConfigTests {
  @Test func geminiModeUsesOnlyTheGoogleCredential() throws {
    var cfg = try Config.decode(Data(#"{"asr":{"provider":"gemini","gemini":{"languages":["en-US","zh-CN"]}}}"#.utf8))
    #expect(cfg.asr.provider == .gemini)
    #expect(cfg.asr.gemini.timeoutMs == 10_000)
    #expect(cfg.asr.gemini.languages == ["en-US", "zh-CN"])
    let env = ["GEMINI_API_KEY": "google", "OPENAI_API_KEY": "other"]
    #expect(cfg.resolvedGeminiKey(env: env) == "google")
    cfg.rewrite.apiKey = "google-inline"
    #expect(cfg.resolvedGeminiKey(env: env) == "google-inline")
    cfg.rewrite.endpoint = "https://generativelanguage.googleapis.com.invalid/chat"
    #expect(cfg.resolvedGeminiKey(env: env) == "google")
    #expect(cfg.resolvedGeminiKey(env: ["OPENAI_API_KEY": "other"], envFile: URL(fileURLWithPath: "/dev/null")) == nil)
    cfg.asr.gemini.apiKey = "live"
    #expect(cfg.resolvedGeminiKey(env: env) == "live")
    #expect(try Config.decode(cfg.prettyJSON()) == cfg)
  }

  @Test func changingModesPreservesJSON5AndBothSetsOfOptions() throws {
    let original = """
      // Example: { "provider": "openai" }
      {
        "extra": { "provider": "openai", "unknown": true },
        "asr": {
          "provider": "openai",
          "openai": { "delay": "high", "apiKey": "test-ai" },
          "gemini": { "languages": ["en-US"] },
        },
        "rewrite": { "systemPrompt": "Keep my tone." },
      }
      """
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(original.utf8).write(to: file)
    for provider in [Config.ASR.Provider.gemini, .local, .openai] {
      try Config.selectProvider(provider, at: file)
      let loaded = try Config.loadOrCreate(at: file)
      #expect(loaded.asr.provider == provider)
      #expect(loaded.asr.openai.delay == "high")
      #expect(loaded.asr.gemini.languages == ["en-US"])
      #expect(loaded.rewrite.systemPrompt == "Keep my tone.")
    }
    #expect(try String(contentsOf: file, encoding: .utf8) == original)
  }

  @Test func minimalAndNullSettingsCanBeUpdated() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    for json in ["{}", #"{"asr":{}}"#, #"{"asr":null}"#, #"{"asr":{"provider":null}}"#,
                 #"{"custom": "openai", "asr": {"language": "中文"}}"#] {
      try Data(json.utf8).write(to: file)
      try Config.selectProvider(.gemini, at: file)
      let saved = try Data(contentsOf: file)
      _ = try JSONSerialization.jsonObject(with: saved)
      var expected = try Config.decode(Data(json.utf8))
      expected.asr.provider = .gemini
      #expect(try Config.decode(saved) == expected)
    }
  }

  @Test func selectingModeNeverOverwritesABrokenFile() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let bytes = Data("{unfinished".utf8)
    try bytes.write(to: file)
    #expect(throws: ConfigError.self) { try Config.selectProvider(.gemini, at: file) }
    #expect(try Data(contentsOf: file) == bytes)
  }
}
