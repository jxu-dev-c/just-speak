import Testing
@testable import JustSpeak

@Suite struct VoiceMotionTests {
  @Test func aSyllableTravelsAcrossTheWaveformThenSettles() {
    var motion = VoiceMotion()
    motion.push(0.001, at: 0)
    motion.show(.listening, at: 0.1)
    motion.push(0.001, at: 0.2)
    #expect(motion.frame(at: 0.3).levels.allSatisfy { $0 == 0 })

    motion.push(0.03, at: 0.4)
    let onset = motion.frame(at: 0.48)
    #expect(onset.levels[0] > 0.5)
    #expect(onset.levels.last == 0)
    motion.push(0.001, at: 0.5)
    let tail = motion.frame(at: 0.48 + VoiceMotion.Frame.history)
    #expect(tail.levels[0] < onset.levels[0])
    #expect(abs((tail.levels.last ?? 0) - onset.levels[0]) < 0.001)
    #expect(motion.frame(at: 2).levels.allSatisfy { $0 == 0 })
  }

  @Test func louderSpeechStillHasHeadroomAndNewRecordingsStartClean() {
    var motion = VoiceMotion()
    motion.push(0.001, at: 0)
    motion.push(0.15, at: 0.1)
    let loud = motion.frame(at: 0.2).levels[0]
    motion.push(0.05, at: 0.2)
    motion.push(.nan, at: 0.25)
    let softer = motion.frame(at: 0.3).levels[0]
    #expect(0 < softer && softer < loud && loud <= 1)
    motion.resetSignal()
    #expect(motion.frame(at: 0.31).levels.allSatisfy { $0 == 0 })
  }

  @Test func releasingAndRepressingMidCurlKeepsTheWaveContinuous() {
    var motion = VoiceMotion()
    motion.show(.listening, at: 0)
    motion.push(0.001, at: 0)
    motion.push(0.03, at: 0.9)
    let listening = motion.frame(at: 1)
    motion.show(.processing, at: 1)
    #expect(motion.frame(at: 1) == listening)
    let midCurl = motion.frame(at: 1.12)
    #expect(abs(midCurl.fold - 0.5) < 0.001)
    motion.show(.listening, at: 1.12)
    #expect(motion.frame(at: 1.12) == midCurl)
    #expect(motion.frame(at: 1.4).fold == 0)
  }

  @Test func fastFinishAndRepressKeepTheCurrentPose() {
    var motion = VoiceMotion()
    motion.show(.listening, at: 0)
    motion.show(.processing, at: 0.1)
    let exit = 0.11 + motion.remainingHold(at: 0.11)
    #expect(exit > 0.11)
    motion.hide(at: exit)
    let restart = exit + VoiceMotion.exitDuration / 2
    let before = motion.frame(at: restart)
    #expect(before.fold == 1)
    #expect(before.presence > 0 && before.presence < 1)
    motion.show(.listening, at: restart)
    #expect(motion.frame(at: restart) == before)
    let ready = motion.frame(at: restart + 0.5)
    #expect(ready.presence == 1 && ready.fold == 0)
    #expect(motion.remainingHold(at: restart) == 0)
    motion.hide(at: restart + 0.5)
    #expect(motion.frame(at: restart + 1).presence == 0)
  }

  @Test func reducedMotionSkipsTheCurlLiftAndDip() {
    var motion = VoiceMotion()
    motion.show(.listening, at: 0)
    motion.show(.processing, at: 1)
    #expect(motion.frame(at: 1.1, reducedMotion: true).fold == 1)
    #expect(motion.frame(at: 1.5, reducedMotion: true).processingTime == 0)
    motion.show(.empty, at: 2)
    #expect(motion.frame(at: 2.2).dip > 0)
    let reduced = motion.frame(at: 2.2, reducedMotion: true)
    #expect(reduced.dip == 0 && reduced.fold == 0)
  }
}

@MainActor
@Suite struct VoiceWaveformTests {
  @Test func steadySpeechMakesAnEvenlySpacedSymmetricWave() {
    var frame = VoiceMotion.Frame()
    frame.levels = Array(repeating: 0.75, count: frame.levels.count)
    let wave = VoiceWaveform(frame: frame, colorScheme: .light)
    let bars = frame.levels.indices.map { wave.bar($0).boundingRect }
    for (left, right) in zip(bars, bars.reversed()) {
      #expect(abs(left.midX + right.midX) < 0.001)
      #expect(abs(left.height - right.height) < 0.001)
    }
    for (a, b) in zip(bars, bars.dropFirst()) {
      #expect(abs(b.midX - a.midX - 9) < 0.001)
    }
    #expect(bars[0].height < bars[1].height && bars[1].height < bars[2].height)
  }

  @Test func closingLeavesTwoEvenlySizedMarksWithSpaceBetweenThem() throws {
    var frame = VoiceMotion.Frame()
    frame.fold = 1
    let wave = VoiceWaveform(frame: frame, colorScheme: .light)
    let marks = frame.levels.indices.map { wave.bar($0) }.filter { !$0.isEmpty }
    try #require(marks.count == 2)
    let left = marks[0].boundingRect
    let right = marks[1].boundingRect
    #expect(left.maxX < right.minX)
    #expect(abs(left.width - right.width) < 0.001)
    #expect(abs(left.height - right.height) < 0.001)
    #expect(abs(left.midX + right.midX) < 0.001)
  }
}
