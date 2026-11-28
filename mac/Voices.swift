import AVFoundation

struct PianoError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Voice {
    let name: String
    let file: String
    let program: Int
    let level: Float
    let easeVelocity: Bool

    init(_ name: String, _ file: String, _ program: Int, _ level: Float, easeVelocity: Bool = false) {
        self.name = name
        self.file = "SynprezFM_\(file).syx"
        self.program = program
        self.level = level
        self.easeVelocity = easeVelocity
    }

    static let all = [
        Voice("FM piano", "02", 23, 0.60, easeVelocity: true),
        Voice("Synth bass", "20", 3, 1.00),
        Voice("Bells", "24", 19, 0.55),
        Voice("Synth brass", "04", 7, 0.25),
        Voice("Synth pad", "02", 4, 0.75),
        Voice("Synth lead", "08", 22, 0.65),
        Voice("Rhodes", "08", 0, 0.60),
    ]

    static var cartridges: URL {
        if let path = ProcessInfo.processInfo.environment["MIDI_EPIANO_CARTRIDGES"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let binary = Bundle.main.executableURL!.resolvingSymlinksInPath()
        return binary.deletingLastPathComponent().appendingPathComponent("../../cartridges").standardizedFileURL
    }

    // The AU hashes parameter IDs, so use the names of the corresponding Linux controls.
    func parameters() throws -> [Setting] {
        let url = Self.cartridges.appendingPathComponent(file)
        let bank = try Data(contentsOf: url)
        guard bank.count == 4104, bank.starts(with: [0xf0, 0x43]), bank.last == 0xf7 else {
            throw PianoError("Invalid DX7 bank at \(url.path)")
        }
        let start = 6 + 128 * program
        let bytes = bank[start..<start + 128].map(Int.init)
        var settings = [Setting]()
        func add(_ name: String, _ raw: Int, _ maximum: Int = 99) {
            settings.append(Setting(name: name, raw: raw, maximum: maximum))
        }
        func envelope(_ prefix: String, at offset: Int) {
            for i in 0..<4 {
                add("\(prefix) Eg Rate\(i + 1)", bytes[offset + i])
                add("\(prefix) Eg Level\(i + 1)", bytes[offset + 4 + i])
            }
        }
        envelope("Pitch", at: 102)
        add("Algorithm", bytes[110] & 31, 31)
        add("Feedback", bytes[111] & 7, 7)
        add("Osc Key Sync", (bytes[111] >> 3) & 1, 1)
        add("Lfo Rate", bytes[112])
        add("Lfo Delay", bytes[113])
        add("Lfo Pm Depth", bytes[114])
        add("Lfo Amp Depth", bytes[115])
        add("Lfo Key Sync", bytes[116] & 1, 1)
        add("Lfo Waveform", (bytes[116] >> 1) & 7, 5)
        add("Pitch Mod Sens", (bytes[116] >> 4) & 7, 7)
        add("Transpose", bytes[117], 48)

        for op in 1...6 {
            let i = (6 - op) * 17  // The cartridge stores OP6 first.
            let prefix = "OP\(op)"
            envelope(prefix, at: i)
            add("\(prefix) Breakpoint", bytes[i + 8])
            add("\(prefix) L Scale Depth", bytes[i + 9])
            add("\(prefix) R Scale Depth", bytes[i + 10])
            add("\(prefix) L Key Scale", bytes[i + 11] & 3, 3)
            add("\(prefix) R Key Scale", (bytes[i + 11] >> 2) & 3, 3)
            add("\(prefix) Rate Scaling", bytes[i + 12] & 7, 7)
            add("\(prefix) Detune", (bytes[i + 12] >> 3) & 15, 14)
            add("\(prefix) Amp Mode Sens", bytes[i + 13] & 3, 3)
            var velocity = (bytes[i + 13] >> 2) & 7
            if easeVelocity && op != 5 { velocity = op.isMultiple(of: 2) ? 3 : 1 }
            add("\(prefix) Key Velocity", velocity, 7)
            add("\(prefix) Output Level", bytes[i + 14])
            add("\(prefix) Mode", bytes[i + 15] & 1, 1)
            add("\(prefix) Frequency Coarse", (bytes[i + 15] >> 1) & 31, 31)
            add("\(prefix) Frequency Fine", bytes[i + 16])
            add("Op\(op) switch", 1, 1)
        }
        return settings
    }
}

struct Setting {
    let name: String
    let raw: Int
    let maximum: Int

    func value(auMaximum: Float) -> Float {
        if auMaximum == Float(maximum) { return Float(raw) }
        if raw == 0 { return 0 }
        if raw >= maximum { return auMaximum }
        return (Float(raw) + 0.45) / Float(maximum) * auMaximum
    }
}

@MainActor
func apply(_ voice: Voice, to unit: AUAudioUnit) async throws {
    guard let tree = unit.parameterTree else { throw PianoError("Dexed has no parameter tree") }
    let parameters = tree.allParameters
    let targets = try voice.parameters().map { setting in
        guard let p = parameters.first(where: { $0.displayName == setting.name }) else {
            throw PianoError("Dexed has no parameter named \(setting.name)")
        }
        return (p, setting)
    }
    for (p, setting) in targets { p.value = setting.value(auMaximum: p.maxValue) }

    let deadline = ProcessInfo.processInfo.systemUptime + 2
    repeat {
        var mismatch: String?
        for (p, setting) in targets {
            var actual = p.value
            let step = (actual / p.maxValue * Float(setting.maximum)).rounded()
            let display = p.string(fromValue: &actual).trimmingCharacters(in: .whitespacesAndNewlines)
            let wrongDisplay = (setting.name == "Algorithm" && display != String(setting.raw + 1))
                || (setting.name == "Feedback" && display != String(setting.raw))
            if step != Float(setting.raw) || wrongDisplay {
                mismatch = "\(setting.name) wanted step \(setting.raw), read \(actual) (\(display))"
                break
            }
        }
        guard let mismatch else { return }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            throw PianoError("\(voice.name) parameter readback failed: \(mismatch)")
        }
        try await Task.sleep(for: .milliseconds(20))
    } while true
}
