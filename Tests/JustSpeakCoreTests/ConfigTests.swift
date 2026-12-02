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
    #expect(c.rewrite.model == "mercury-3")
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
    try "# comment\nINCEPTION_API_KEY=\"from-file\"\n".write(to: envFile, atomically: true, encoding: .utf8)

    var c = Config()
    #expect(c.resolvedAPIKey(env: [:], envFile: envFile) == "from-file")
    #expect(c.resolvedAPIKey(env: ["INCEPTION_API_KEY": "from-env"], envFile: envFile) == "from-env")
    c.rewrite.apiKey = "from-config"
    #expect(c.resolvedAPIKey(env: ["INCEPTION_API_KEY": "from-env"], envFile: envFile) == "from-config")
    #expect(Config().resolvedAPIKey(env: [:], envFile: dir.appendingPathComponent("missing")) == nil)
  }

  @Test func openAIKeyResolutionOrder() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let envFile = dir.appendingPathComponent(".env")
    try "INCEPTION_API_KEY=inception\nOPENAI_API_KEY='from-file'\n".write(to: envFile, atomically: true, encoding: .utf8)

    var c = Config()
    #expect(c.resolvedOpenAIKey(env: [:], envFile: envFile) == "from-file")
    #expect(c.resolvedOpenAIKey(env: ["OPENAI_API_KEY": "from-env"], envFile: envFile) == "from-env")
    c.asr.openai.apiKey = "from-config"
    #expect(c.resolvedOpenAIKey(env: ["OPENAI_API_KEY": "from-env"], envFile: envFile) == "from-config")
    #expect(c.resolvedAPIKey(env: [:], envFile: envFile) == "inception")
  }

  @Test func googleProviderConfigAndCredentialsResolutionOrder() throws {
    let c = try Config.decode(Data(#"{"asr": {"provider": "google", "google": {"location": "eu", "languages": ["en-US"]}}}"#.utf8))
    #expect(c.asr.provider == .google)
    #expect(c.asr.google.location == "eu")
    #expect(c.asr.google.languages == ["en-US"])
    #expect(c.asr.google.model == "latest_long")  // sibling default preserved
    #expect(c.asr.google.retryModel == "latest_long")
    #expect(c.asr.google.automaticPunctuation == true)

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let envFile = dir.appendingPathComponent(".env")
    let defaultCreds = dir.appendingPathComponent("google-credentials.json")

    // Missing everywhere -> nil
    #expect(Config().resolvedGoogleCredentialsPath(env: [:], envFile: envFile, defaultFile: defaultCreds) == nil)

    // Default file exists -> used as fallback
    try "{}".write(to: defaultCreds, atomically: true, encoding: .utf8)
    #expect(Config().resolvedGoogleCredentialsPath(env: [:], envFile: envFile, defaultFile: defaultCreds) == defaultCreds.path)

    // .env beats default file
    try "GOOGLE_APPLICATION_CREDENTIALS=/from/envfile.json\n".write(to: envFile, atomically: true, encoding: .utf8)
    #expect(Config().resolvedGoogleCredentialsPath(env: [:], envFile: envFile, defaultFile: defaultCreds) == "/from/envfile.json")

    // process env beats .env
    #expect(Config().resolvedGoogleCredentialsPath(env: ["GOOGLE_APPLICATION_CREDENTIALS": "/from/env.json"],
                                                   envFile: envFile, defaultFile: defaultCreds) == "/from/env.json")

    // config override beats process env (and expands ~)
    var configured = Config()
    configured.asr.google.credentialsFile = "~/custom-google.json"
    #expect(configured.resolvedGoogleCredentialsPath(env: ["GOOGLE_APPLICATION_CREDENTIALS": "/from/env.json"],
                                                     envFile: envFile, defaultFile: defaultCreds)
            == Paths.expand("~/custom-google.json"))
  }
}
