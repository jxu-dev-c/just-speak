import Accelerate
import AppKit
import JustSpeakCore
import ServiceManagement

enum App {
  @MainActor static func run() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = AppController()
    app.delegate = controller
    app.run()
  }
}

/// Hotkey → record → selected dictation mode → type into focused app → local history.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
  private enum State {
    case idle
    case recording(startedAt: Date, app: String?, pipeline: DictationPipeline)
    case processing
  }

  private var config = Config()
  private var state = State.idle
  private var session: (any Dictation)?
  /// Types the transcript while the user speaks (`output.stream`); nil otherwise.
  private var live: LiveTyper?
  private let recorder = AudioRecorder()
  private var engine: DictationEngine?
  private var history: HistoryStore?
  private var hotkey: HotkeyMonitor!
  private var status: StatusItem!
  private var watcher: ConfigWatcher?
  private var preloadWork: DispatchWorkItem?
  private var permissionTimer: Timer?
  private var lastText: String?
  private let indicator = VoiceIndicator()
  /// Whether the current recording has been confirmed as a dictation (sound played, indicator shown).
  private var announced = false
  private var stoppingToggle = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    status = StatusItem(actions: .init(
      openConfig: { NSWorkspace.shared.open(Paths.configFile) },
      revealHistory: { [weak self] in self?.revealHistory() },
      copyLast: { [weak self] in self?.copyLast() },
      unloadModel: { [weak self] in if case .local(let model, _) = self?.engine { model.unload() } },
      toggleLaunchAtLogin: { Self.toggleLaunchAtLogin() },
      launchAtLogin: { SMAppService.mainApp.status == .enabled },
      requestPermissions: { [weak self] in self?.requestPermissions(openSettings: true) },
      missingPermissions: { [weak self] in self?.missingPermissions().map(\.rawValue) ?? [] },
      settings: { [weak self] in self?.config ?? Config() },
      selectMode: { [weak self] in self?.selectMode($0) },
      inputDevices: { AudioRecorder.inputDevices() },
      selectedInputDevice: { [weak self] in self?.config.audio.inputDevice ?? "" },
      selectInputDevice: { [weak self] uid in self?.selectInputDevice(uid) }
    ))

    do {
      config = try Config.loadOrCreate()
      engine = DictationEngine(config: config)
    } catch {
      // A broken settings file must never route a Gemini or local recording to OpenAI.
      status.set(.warning, message: "\(error) — dictation paused")
    }
    hotkey = HotkeyMonitor(key: config.hotkey.key)
    hotkey.onEvent = { [weak self] in self?.handle($0) }
    setUpHistory()

    watcher = ConfigWatcher(url: Paths.configFile) { [weak self] in self?.reloadConfig() }
    watcher?.start()

    startHotkeyWhenPermitted()
    requestPermissions()
    Log.info("permissions: mic=\(AudioRecorder.permission.rawValue) accessibility=\(Inserter.hasAccessibility) "
      + "hotkeyActive=\(hotkey.isActive)")
    Log.info("started; footprint \(Int(ProcessStats.footprintMB))MB")
  }

  // MARK: - Pipeline

  private func handle(_ event: HotkeyMonitor.Event) {
    switch (config.hotkey.mode, event, state) {
    case (_, .cancelled, .recording):
      if config.hotkey.mode == .toggle && stoppingToggle {
        stoppingToggle = false
      } else {
        cancelRecording()
      }
    case (_, .released, .idle), (_, .cancelled, .idle):
      preloadWork?.cancel()  // a pending "can't record" message for a press that turned out to be a tap
    case (.hold, .pressed, .idle), (.toggle, .pressed, .idle):
      stoppingToggle = false
      beginRecording()
    case (.hold, .released, .recording(let startedAt, _, _)):
      if Date().timeIntervalSince(startedAt) * 1000 < Double(config.hotkey.minHoldMs) {
        cancelRecording()
      } else {
        finishRecording()
      }
    case (.toggle, .pressed, .recording):
      stoppingToggle = true
    case (.toggle, .released, .recording):
      if stoppingToggle {
        stoppingToggle = false
        finishRecording()
      } else if !announced {
        preloadWork?.perform()
        preloadWork?.cancel()
        preloadWork = nil
      }
    default:
      break
    }
  }

  /// Live typing shows snapshots from the active recognizer.
  /// It needs synthetic keystrokes (`paste`/`ax` are for apps where typing misbehaves).
  private var streams: Bool {
    config.output.stream && config.output.method == .type && Inserter.hasAccessibility
  }

  private func beginRecording() {
    guard let engine else {
      status.set(.warning, message: "Fix config.json to resume dictation")
      return
    }
    let target = NSWorkspace.shared.frontmostApplication
    let app = target?.bundleIdentifier
    let config = self.config.forApp(bundleID: app, appName: target?.localizedName)
    let pipeline = DictationPipeline(config: config, engine: engine)
    let feedback = config.feedback
    let session: any Dictation
    let delay = config.hotkey.minHoldMs
    let live = streams ? LiveTyper(config: config.output) : nil
    // DispatchQueue.main keeps partials in order (unordered Tasks could make the field flicker back and forth)
    var onPartial: (@Sendable (String) -> Void)?
    if let live {
      let replacements = config.replacements
      onPartial = { text in
        let replaced = TextReplacements.apply(text, replacements: replacements)
        DispatchQueue.main.async { live.show(replaced) }
      }
    }
    do {
      session = try pipeline.makeSession(onPartial: onPartial)
    } catch {
      status.set(.warning, message: "\(error)")
      // Only for a held press: a tap of the modifier (⌥←) shouldn't flash an error.
      let work = DispatchWorkItem { [weak self] in self?.indicator.showMessage("\(error)") }
      preloadWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
      return
    }
    do {
      if feedback.pill { indicator.resetSignal() }
      try recorder.start(sampleRate: session.sampleRate, preferredDevice: config.audio.inputDevice) { [weak self] samples in
        session.feed(samples)
        guard feedback.pill else { return }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        Task { @MainActor in self?.indicator.setLevel(rms) }
      }
    } catch {
      session.cancel()
      status.set(.warning, message: "microphone: \(error.localizedDescription)")
      indicator.showMessage("Microphone unavailable: \(error.localizedDescription)")
      return
    }
    announced = false
    self.session = session
    self.live = live
    Log.info("recording started")
    state = .recording(startedAt: Date(), app: app, pipeline: pipeline)
    status.set(.recording)
    // Once the press has clearly become a dictation (not a stray tap of the modifier): give feedback,
    // and load the local model and open the rewrite connection while the user is still talking.
    // Cloud sockets start connecting immediately.
    let work = DispatchWorkItem { [weak self] in
      guard let self, case .recording = self.state, !self.announced else { return }
      self.announced = true
      self.live?.arm()
      self.playSound(self.config.feedback.startSound)
      if self.config.feedback.pill { self.indicator.showListening() }
      pipeline.warmUp()
    }
    preloadWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
  }

  private func playSound(_ name: String) {
    guard !name.isEmpty, let sound = NSSound(named: NSSound.Name(name)) else { return }
    sound.stop()
    sound.volume = config.feedback.volume
    sound.play()
  }

  private func cancelRecording() {
    preloadWork?.cancel()
    preloadWork = nil
    recorder.stop()
    session?.cancel()
    session = nil
    if let live { Task { await live.stop() } }  // whatever streamed in stays
    live = nil
    state = .idle
    status.set(.idle)
    if announced { indicator.hide() }
    announced = false
  }

  private func finishRecording() {
    guard case .recording(_, let app, let pipeline) = state, let session else { return }
    let release = Stopwatch()
    preloadWork?.cancel()
    preloadWork = nil
    let work = recorder.stop {
      Task.detached(priority: .userInitiated) { try await pipeline.finish(session, since: release) }
    }
    self.session = nil
    let live = self.live
    self.live = nil
    state = .processing
    status.set(.processing)
    if announced {
      playSound(config.feedback.stopSound)
      if config.feedback.pill { indicator.showProcessing() }
    }
    Task { await process(work, app: app, config: pipeline.config, live: live, release: release) }
  }

  private func process(_ work: Task<DictationPipeline.Result?, Error>, app: String?, config cfg: Config,
                       live: LiveTyper?, release total: Stopwatch) async {
    defer { state = .idle }
    let result: DictationPipeline.Result?
    do {
      result = try await work.value
    } catch {
      await live?.stop()  // keep any streamed text: better than losing the dictation
      Log.info("asr failed: \(error)")
      status.set(.warning, message: "\(error)")
      if cfg.feedback.pill { indicator.showMessage("Transcription failed: \(error)") }
      return
    }
    guard let result else {
      await live?.stop()
      status.set(.idle)
      if cfg.feedback.pill { indicator.showNoSpeech() }
      return
    }

    let durationMs = result.transcript.durationMs
    let asrMs = result.asrMs
    let rewriteMs = result.rewriteMs
    if let error = result.rewriteError {
      Log.info("rewrite failed after \(rewriteMs ?? 0)ms: \(error)")
      status.set(.warning, message: "rewrite failed, inserted raw transcript")
    }
    let text = result.text
    lastText = text

    var replaceMs: Int?
    if let live {
      if cfg.feedback.pill { indicator.hide() }
      let sw = Stopwatch()
      if !(await live.finish(text)) {
        status.set(.warning, message: "Focus moved during dictation; final text not inserted (use Copy Last Dictation)")
      }
      replaceMs = sw.ms
    } else if Inserter.hasAccessibility {
      if cfg.feedback.pill { indicator.hide() }
      await Inserter.insert(text, config: cfg.output)
    } else {
      status.set(.warning, message: "Accessibility permission needed to insert text (use Copy Last Dictation)")
      if cfg.feedback.pill { indicator.showMessage("Accessibility permission needed — use Copy Last Dictation") }
    }
    if status.phase != .warning { status.set(.idle) }
    let stage = switch result.transcript.geminiOutput {
    case .smart: "Gemini Smart"
    case .verbatim: "Gemini Verbatim"
    case .recovered: "Gemini Verbatim (recovered)"
    case nil: "asr"
    }
    status.lastSummary = "Last: \(String(format: "%.1f", Double(durationMs) / 1000))s audio → "
      + "\(stage) \(asrMs)ms" + (rewriteMs.map { " + rewrite \($0)ms" } ?? "") + " (total \(total.ms)ms)"
    Log.info("dictation audio=\(durationMs)ms asr=\(asrMs)ms rewrite=\(rewriteMs.map(String.init) ?? "-")ms "
      + "ready=\(result.readyMs)ms total=\(total.ms)ms asr.provider=\(cfg.asr.provider.rawValue) "
      + "\(result.transcript.logDetail) chars=\(text.count) "
      + "rewrite.overlap=\(result.overlap) "
      + (live.map { "stream=on partials=\($0.partials) del=\($0.deleted) replace=\(replaceMs ?? 0)ms " } ?? "")
      + "footprint=\(Int(ProcessStats.footprintMB))MB")

    history?.append(HistoryRecord(durationMs: durationMs, raw: result.raw, rewritten: result.rewritten, app: app,
                                  asrMs: asrMs, rewriteMs: rewriteMs, geminiOutput: result.transcript.geminiOutput))
  }

  // MARK: - Config

  private func reloadConfig() {
    let new: Config
    do {
      new = try Config.loadOrCreate()
    } catch {
      status.set(.warning, message: "\(error) — keeping previous config")
      return
    }
    if status.phase == .warning {
      status.set(.idle)
      status.message = nil
    }
    guard new != config || engine == nil else { return }
    let old = config
    config = new
    if new.hotkey.key != old.hotkey.key { hotkey.setKey(new.hotkey.key) }
    if engine == nil || new.asr != old.asr || new.hotwords != old.hotwords || new.rewrite != old.rewrite {
      let sameModel = old.modelDirURL == new.modelDirURL && old.asr.numThreads == new.asr.numThreads
      engine = DictationEngine(config: new, reusing: sameModel ? engine : nil)
    }
    if new.history != old.history { setUpHistory() }
    if new.audio != old.audio { recorder.preferredDevice = new.audio.inputDevice }
    Log.info("config reloaded")
  }

  private func setUpHistory() {
    guard config.history.enabled else {
      history = nil
      return
    }
    if history == nil { history = HistoryStore() }
    history?.prune(retentionDays: config.history.retentionDays)
  }

  // MARK: - Permissions

  private enum Permission: String, CaseIterable {
    case microphone = "Microphone"
    case accessibility = "Accessibility"

    var settingsURL: URL {
      let pane = switch self {
      case .microphone: "Privacy_Microphone"
      case .accessibility: "Privacy_Accessibility"
      }
      return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
  }

  private func missingPermissions() -> [Permission] {
    var missing: [Permission] = []
    if AudioRecorder.permission != .authorized { missing.append(.microphone) }
    // Accessibility covers both the hotkey monitor and typing into other apps.
    if !Inserter.hasAccessibility { missing.append(.accessibility) }
    return missing
  }

  /// At launch: trigger macOS's own prompts. They appear only once per app, so later requests
  /// (`openSettings: true`, from the menu) open the matching System Settings pane instead.
  private func requestPermissions(openSettings: Bool = false) {
    let missing = missingPermissions()
    if missing.contains(.microphone), AudioRecorder.permission == .notDetermined {
      Task { _ = await AudioRecorder.requestPermission() }
    }
    if missing.contains(.accessibility) { Inserter.requestAccessibility() }
    if openSettings, let first = missing.first {
      NSWorkspace.shared.open(first.settingsURL)
    }
  }

  /// The global key monitor only receives events once Accessibility is granted (out-of-process,
  /// in System Settings), so wait for that before installing it.
  private func startHotkeyWhenPermitted() {
    if Inserter.hasAccessibility {
      hotkey.start()
      return
    }
    status.set(.warning, message: "Accessibility permission needed for the hotkey and typing")
    permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, Inserter.hasAccessibility else { return }
        self.permissionTimer?.invalidate()
        self.permissionTimer = nil
        self.hotkey.start()
        self.status.set(.idle)
        Log.info("accessibility granted; hotkey active")
      }
    }
  }

  // MARK: - Menu actions

  private func revealHistory() {
    try? FileManager.default.createDirectory(at: Paths.historyDir, withIntermediateDirectories: true)
    NSWorkspace.shared.activateFileViewerSelecting([Paths.historyDir])
  }

  /// Explicit user action, so the clipboard is fair game here.
  private func copyLast() {
    guard let lastText else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(lastText, forType: .string)
  }

  private func selectInputDevice(_ uid: String) {
    guard engine != nil else { return }
    config.audio.inputDevice = uid
    recorder.preferredDevice = uid
    try? config.prettyJSON().write(to: Paths.configFile, options: .atomic)
  }

  private func selectMode(_ mode: Config.ASR.Provider) {
    guard mode != config.asr.provider else { return }
    do {
      try Config.selectProvider(mode)
      reloadConfig()
    } catch {
      status.set(.warning, message: "Could not save dictation mode: \(error)")
    }
  }

  private static func toggleLaunchAtLogin() {
    do {
      if SMAppService.mainApp.status == .enabled {
        try SMAppService.mainApp.unregister()
      } else {
        try SMAppService.mainApp.register()
      }
    } catch {
      Log.info("launch at login: \(error)")
    }
  }
}
