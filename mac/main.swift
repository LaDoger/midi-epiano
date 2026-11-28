import AVFoundation
import AppKit

// A trailing dot matches every bundle ID under that prefix.
let dawBundleIDs = [
    "com.apple.garageband10", "com.apple.logic10", "com.apple.mainstage3", "com.ableton.",
    "com.cockos.reaper", "com.bitwig.BitwigStudio", "com.image-line.flstudio", "com.steinberg.",
    "com.presonus.", "com.avid.ProTools", "org.musescore."
]

func isDAW(_ id: String) -> Bool {
    let id = id.lowercased()
    return dawBundleIDs.contains {
        $0.hasSuffix(".") ? id.hasPrefix($0.lowercased()) : id == $0.lowercased()
    }
}

func log(_ message: String) {
    print("midi-epiano: \(message)")
    fflush(stdout)
}

let dexed = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
    componentSubType: 0x44657864, componentManufacturer: 0x44475342, // Dexd, DGSB
    componentFlags: 0, componentFlagsMask: 0)

@MainActor
func loadDexed() async throws -> AVAudioUnit {
    do {
        return try await AVAudioUnit.instantiate(with: dexed, options: .loadInProcess)
    } catch {
        let first = error.localizedDescription
        do {
            return try await AVAudioUnit.instantiate(with: dexed, options: .loadOutOfProcess)
        } catch {
            throw PianoError("Could not load Dexed in-process (\(first)) or out-of-process (\(error.localizedDescription))")
        }
    }
}

@MainActor
func attach(_ unit: AVAudioUnit, voice: Voice, engine: AVAudioEngine,
            format: AVAudioFormat?) throws -> AUScheduleMIDIEventBlock {
    guard let schedule = unit.auAudioUnit.scheduleMIDIEventBlock, let mixing = unit as? AVAudioMixing else {
        throw PianoError("Dexed has no MIDI input or mixer controls")
    }
    engine.attach(unit)
    engine.connect(unit, to: engine.mainMixerNode, format: format)
    mixing.volume = voice.level
    return schedule
}

/// Soft touches keep their gentle tone but play louder: the whole piano is raised after Dexed, and Apple's peak limiter
/// holds loud chords under full scale, so velocity still shapes only the timbre it always did.
let outputBoostDB: Float = 12

@MainActor
func addLimiter(_ engine: AVAudioEngine, format: AVAudioFormat? = nil) {
    let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    engine.attach(limiter)
    let f = format ?? engine.outputNode.inputFormat(forBus: 0)
    engine.disconnectNodeOutput(engine.mainMixerNode)
    let trim = AVAudioMixerNode()   // 1 dB under the limiter's 0 dBFS ceiling, which it can overshoot by a hair
    engine.attach(trim)
    trim.outputVolume = 0.89
    engine.connect(engine.mainMixerNode, to: limiter, format: f)
    engine.connect(limiter, to: trim, format: f)
    engine.connect(trim, to: engine.outputNode, format: f)
    AudioUnitSetParameter(limiter.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, outputBoostDB, 0)
}

@MainActor
func runLive() async throws {
    let first = try await loadDexed()
    let engine = AVAudioEngine()
    var units = [AVAudioUnit]()
    var instruments = [AUScheduleMIDIEventBlock]()
    for (i, voice) in Voice.all.enumerated() {
        let unit = i == 0 ? first : try await loadDexed()
        units.append(unit)
        instruments.append(try attach(unit, voice: voice, engine: engine, format: nil))
    }
    addLimiter(engine)
    try engine.start()
    for (voice, unit) in zip(Voice.all, units) { try await apply(voice, to: unit.auAudioUnit) }
    let router = Router { i, m in m.send(to: instruments[i]) }
    func pollDAWs() {
        let app = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier.map(isDAW) == true }
        router.daw = app?.localizedName ?? app?.bundleIdentifier
    }
    pollDAWs()
    let midi = MIDIInput(receive: { m, time in
        let old = router.voice
        router.route(m, at: time)
        if old != router.voice { log("instrument \(Voice.all[router.voice].name)") }
    }, control: { m, time in
        if let deadline = router.mse(m, receivedAt: time) {
            DispatchQueue.main.asyncAfter(deadline: deadline) { router.updateMute() }
        }
    }, removed: router.silence)
    try midi.start()
    let poll = DispatchSource.makeTimerSource(queue: .main)
    poll.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
    poll.setEventHandler { pollDAWs() }
    poll.resume()
    let restart = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: .main) { notice in
        guard let engine = notice.object as? AVAudioEngine else { return }
        do { if !engine.isRunning { try engine.start() } }
        catch { log("could not restart audio: \(error.localizedDescription)"); exit(1) }
    }
    let (termination, stop) = AsyncStream<Void>.makeStream()
    let signals = [SIGTERM, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { stop.finish() }
        source.resume()
        return source
    }
    log("ready, \(Voice.all[0].name)")
    for await _ in termination {}
    midi.stop()
    poll.cancel()
    router.silence()
    NotificationCenter.default.removeObserver(restart)
    engine.stop()
    signals.forEach { $0.cancel() }
    log("stopped")
}

@MainActor
func testRender(_ directory: URL) async throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    var wavSettings = format.settings
    wavSettings[AVLinearPCMIsNonInterleaved] = false
    let blockSize: AVAudioFrameCount = 512
    let chord: [UInt8] = [48, 52, 55, 60, 64, 67]
    var passed = true
    for (i, voice) in Voice.all.enumerated() {
        let unit = try await loadDexed()
        let engine = AVAudioEngine()
        defer { engine.stop() }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: blockSize)
        let schedule = try attach(unit, voice: voice, engine: engine, format: format)
        addLimiter(engine, format: format)
        try engine.start()
        try await apply(voice, to: unit.auAudioUnit)
        let filename = "\(i + 1)-\(voice.name.lowercased().replacingOccurrences(of: " ", with: "-")).wav"
        let wav = try AVAudioFile(forWriting: directory.appendingPathComponent(filename), settings: wavSettings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockSize)!
        for note in chord { Message(0x90, note, 100).send(to: schedule) }
        var remaining: AVAudioFrameCount = 72_000
        var peak: Float = 0
        var squares = 0.0
        var attempts = 0
        while remaining > 0 {
            let status = try engine.renderOffline(min(remaining, blockSize), to: buffer)
            if status == .cannotDoInCurrentContext && attempts < 100 {
                attempts += 1
                try await Task.sleep(for: .milliseconds(1))
                continue
            }
            guard status == .success, buffer.frameLength > 0 else {
                throw PianoError("\(voice.name) offline render stalled (\(status.rawValue))")
            }
            attempts = 0
            for channel in 0..<Int(format.channelCount) {
                let samples = buffer.floatChannelData![channel]
                for j in 0..<Int(buffer.frameLength) {
                    let sample = samples[j]
                    peak = max(peak, abs(sample))
                    squares += Double(sample) * Double(sample)
                }
            }
            try wav.write(from: buffer)
            remaining -= buffer.frameLength
        }
        for note in chord { Message(0x80, note).send(to: schedule) }
        let rms = sqrt(squares / Double(72_000 * format.channelCount))
        let ok = peak < 1 && rms.isFinite && rms > 0
        log(String(format: "%@ peak %.6f RMS %.6f parameters OK %@", voice.name, peak, rms, ok ? "PASS" : "FAIL"))
        passed = passed && ok
    }
    if !passed { throw PianoError("One or more voices were silent or clipped") }
}

Task { @MainActor in
    do {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty { try await runLive() }
        else if args == ["--test-switch"] { try testSwitch() }
        else if args == ["--test-mute"] { try testMute() }
        else if args.count == 2, args[0] == "--test-render" {
            try await testRender(URL(fileURLWithPath: args[1], isDirectory: true))
        } else { throw PianoError("Usage: midi-epiano [--test-switch | --test-mute | --test-render out_dir]") }
        exit(0)
    } catch {
        log(error.localizedDescription)
        exit(1)
    }
}
RunLoop.main.run()
