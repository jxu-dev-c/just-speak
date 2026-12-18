import Foundation
import Testing
@testable import JustSpeakCore

/// Opt in with JUST_SPEAK_LATENCY=gemini or openai. Uploads synthetic speech or explicit WAVs.
/// Uses the app's pipeline without the mic, text insertion, user prompts, hotwords or history.
@Suite struct DictationLatencyTests {
  private struct Clip {
    let name: String
    let samples: [Float]
    let rate: Int
    var required: [String] = []
    var forbidden: [String] = []
  }

  /// Date and recipient corrections, negations, numbers, questions, English, Mandarin and mixed speech.
  private func synthesize() throws -> [Clip] {
    let cases: [(String, String, [String], [String])] = [
      ("Samantha", "Can you send me the report by Friday?", ["Friday", "?"], []),
      ("Tingting", "麻烦你明天下午给我打个电话。", ["明天", "下午", "电话"], []),
      ("Samantha", "Um please schedule the meeting for Monday, sorry, Tuesday at three.", ["Tuesday"], ["Monday"]),
      ("Tingting", "嗯提醒我周五，不对，周四下午给李明打电话，问他能不能参加上海的评审。", ["周四", "李明", "上海"], ["周五"]),
      ("Samantha", "Um the meeting is on Thursday and we need the figures for April by noon. Can you send them to Maya?",
       ["Thursday", "April", "noon", "Maya", "?"], []),
      ("Tingting", "帮我把这个文件发给小王，谢谢。", ["文件", "小王"], []),
      ("Samantha", "Please call Alex tomorrow morning.", ["Alex", "tomorrow", "morning"], []),
      ("Tingting", "这个月的退款率从百分之三点二降到了百分之二点七，呃，注意是退款率，不是退货率。你能帮我确认一下深圳和广州的数据是不是都包含在里面了吗？",
       ["退款率", "3.2%", "2.7%", "深圳", "广州"], []),
      ("Samantha", "Um send it to Lisa. Actually, send it to Alex.", ["Alex"], ["Lisa"]),
      ("Tingting", "请把会议改到下周三上午十点，不要取消。", ["周三", "上午", "不要取消"], []),
      ("Tingting", "就是这个 PR 先不要合并，等 CI 通过再让 Alex review 一下。", ["PR", "不要合并", "CI", "Alex"], []),
      ("Samantha", "Do not merge pull request number three hundred and eighty two until the tests pass. Can you ask Alex to review it first?",
       ["not", "382", "tests", "Alex", "?"], []),
      ("Tingting", "请发给陈琳，呃不对，是陈宁，金额是一千二百八十元。", ["陈宁", "1280"], ["陈琳"]),
      ("Samantha", "Um, send the invoice, sorry, send the receipt for one thousand two hundred eighty dollars to Alex on Friday.",
       ["receipt", "1280", "Alex", "Friday"], ["invoice"]),
      ("Samantha", "Tell Ben the event starts in Boston on May fourteenth, then in Denver on May twenty first. Actually, Boston is on May fifteenth.",
       ["Ben", "Boston", "15", "Denver", "21"], ["14"]),
      ("Tingting", "我需要你帮我把这一段话总结成三点，保留所有的日期和人名。", ["三点", "日期", "人名"], []),
    ]
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: file) }
    return try cases.enumerated().map { index, item in
      let (voice, text, required, forbidden) = item
      let say = Process()
      say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
      say.arguments = ["-v", voice, "-o", file.path, "--file-format", "WAVE", "--data-format", "LEI16@24000", text]
      try say.run()
      say.waitUntilExit()
      try #require(say.terminationStatus == 0)
      let wav = try #require(Wave.read(file.path))
      // Simulate immediate release. Don't give the server a head start by appending silence.
      let end = try #require(wav.samples.lastIndex { abs($0) > 0.003 })
      return Clip(name: "sample-\(index + 1)", samples: Array(wav.samples[...end]), rate: wav.sampleRate,
                  required: required, forbidden: forbidden)
    }
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["JUST_SPEAK_LATENCY"] != nil))
  func measureRelease() async throws {
    let env = ProcessInfo.processInfo.environment
    var cfg = Config()
    let mode = try #require(Config.ASR.Provider(rawValue: env["JUST_SPEAK_LATENCY"] ?? ""))
    try #require(mode == .gemini || mode == .openai)
    cfg.asr.provider = mode
    let engine = DictationEngine(config: cfg)
    let clips: [Clip]
    if let paths = env["JUST_SPEAK_LATENCY_WAVS"] {
      clips = try paths.split(separator: ",").map {
        let wav = try #require(Wave.read(String($0)))
        return Clip(name: URL(fileURLWithPath: String($0)).lastPathComponent, samples: wav.samples, rate: wav.sampleRate)
      }
    } else {
      clips = try synthesize()
    }
    var times: [Int] = []
    var eligible = 0
    var hits = 0
    for clip in clips {
      let pipeline = DictationPipeline(config: cfg, engine: engine)
      let session = try pipeline.makeSession()
      let samples = Resample.linear(clip.samples, from: clip.rate, to: session.sampleRate)
      let block = session.sampleRate / 10
      let start = ContinuousClock.now
      for i in stride(from: 0, to: samples.count, by: block) {
        let end = min(i + block, samples.count)
        let offset = Duration.nanoseconds(Int64(end) * 1_000_000_000 / Int64(session.sampleRate))
        try await Task.sleep(until: start + offset, clock: .continuous)
        session.feed(Array(samples[i..<end]))
        if i == 2 * block { pipeline.warmUp() }
      }
      let release = Stopwatch()
      let outcome = try await pipeline.finish(session, since: release)
      let total = release.ms
      let result = try #require(outcome)
      #expect(result.readyMs <= total)
      let complete = result.transcript.geminiOutput == .smart || result.rewritten != nil
      if cfg.asr.provider == .gemini {
        #expect(result.rewritten == nil && result.rewriteMs == nil)
      }
      #expect(result.rewriteError == nil)
      let text = result.text.replacingOccurrences(of: ",", with: "")
        .replacingOccurrences(of: "一千二百八十", with: "1280")
      let correct = clip.required.allSatisfy(text.localizedCaseInsensitiveContains)
        && !clip.forbidden.contains(where: text.localizedCaseInsensitiveContains)
      #expect(correct, "Check facts in \(clip.name)")
      times.append(total)
      if complete && correct {
        eligible += 1
        if total < 500 { hits += 1 }
      }
      print("\(clip.name) asr=\(result.asrMs) rewrite=\(result.rewriteMs ?? 0) total=\(total) "
        + "overlap=\(result.overlap) \(result.transcript.logDetail)")
      if env["BENCH_TEXT"] == "1" { print("  \(result.text)") }
    }
    try #require(!times.isEmpty)
    times.sort()
    let median = (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
    print("median=\(median)ms p90=\(times[(times.count * 9 - 1) / 10])ms "
      + "complete=\(eligible)/\(times.count) complete<500ms=\(hits)/\(times.count)")
  }
}
