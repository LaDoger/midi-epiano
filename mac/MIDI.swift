import AVFoundation
import CoreMIDI

struct Message: Equatable {
    let status: UInt8
    let a: UInt8
    let b: UInt8

    init(_ status: UInt8, _ a: UInt8, _ b: UInt8 = 0) {
        self.status = status
        self.a = a
        self.b = b
    }

    var kind: UInt8 { status >> 4 }
    var isPress: Bool { kind == 9 && b > 0 }

    func send(to schedule: AUScheduleMIDIEventBlock) {
        let bytes = [status, a, b]
        bytes.withUnsafeBufferPointer {
            schedule(AUEventSampleTimeImmediate, 0, kind == 13 ? 2 : 3, $0.baseAddress!)
        }
    }
}

final class Router {
    private(set) var voice = 0
    private var lastC: UInt8?
    private var lastTime = 0.0
    private var presses = 0
    private var mseUntil: DispatchTime?
    private var muteReason: String?
    var daw: String? { didSet { updateMute() } }
    private let now: () -> DispatchTime
    private let report: (String) -> Void
    private let send: (Int, Message) -> Void

    init(now: @escaping () -> DispatchTime = { .now() }, report: @escaping (String) -> Void = log,
         send: @escaping (Int, Message) -> Void) {
        self.now = now
        self.report = report
        self.send = send
    }

    private func resetGesture() {
        lastC = nil
        presses = 0
    }

    func silence() {
        for i in Voice.all.indices {
            for channel: UInt8 in 0..<16 {
                send(i, Message(0xb0 | channel, 64, 0))
                send(i, Message(0xb0 | channel, 123, 0))
            }
        }
        resetGesture()
    }

    func mse(_ m: Message, receivedAt time: DispatchTime) -> DispatchTime? {
        guard m.status == 0xbf, m.a == 119, m.b == 127 || m.b == 0 else { return nil }
        mseUntil = m.b == 127 ? time + .seconds(3) : nil
        updateMute()
        return mseUntil
    }

    func updateMute() {
        if let until = mseUntil, now() >= until { mseUntil = nil }
        let reason = mseUntil == nil ? daw : "MSE"
        guard reason != muteReason else { return }
        if muteReason == nil { silence() }
        muteReason = reason
        report(reason.map { "muted (\($0))" } ?? "playing")
    }

    // Note-offs and controllers go to every voice so held notes and pedals
    // still release after a switch. Each audible note-on goes to one voice.
    func route(_ m: Message, at time: Double) {
        guard (8...14).contains(m.kind), m.kind != 12 else { return }
        guard m.isPress else {
            for i in Voice.all.indices { send(i, m) }
            return
        }
        updateMute()
        guard muteReason == nil else { return }
        send(voice, m)
        guard m.a.isMultiple(of: 12) else { resetGesture(); return }
        let gap = time - lastTime
        presses = (lastC == m.a && (0...2).contains(gap)) ? presses + 1 : 1
        lastC = m.a
        lastTime = time
        if presses == 5 {
            voice = (voice + 1) % Voice.all.count
            resetGesture()
        }
    }
}

final class MIDIInput {
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var destination = MIDIEndpointRef()
    private var sources = [MIDIEndpointRef: String]()
    private let receive: (Message, Double) -> Void
    private let control: (Message, DispatchTime) -> Void
    private let removed: () -> Void

    init(receive: @escaping (Message, Double) -> Void, control: @escaping (Message, DispatchTime) -> Void,
         removed: @escaping () -> Void) {
        self.receive = receive
        self.control = control
        self.removed = removed
    }

    func start() throws {
        try check(MIDIClientCreateWithBlock("FM Piano" as CFString, &client) { [weak self] notice in
            switch notice.pointee.messageID {
            case .msgObjectAdded, .msgObjectRemoved, .msgSetupChanged, .msgPropertyChanged:
                DispatchQueue.main.async { self?.refresh() }
            default: break
            }
        }, "create MIDI client")
        try check(MIDIInputPortCreateWithProtocol(client, "Keyboard" as CFString, ._1_0, &port) {
            [weak self] list, context in
            let source = MIDIEndpointRef(UInt(bitPattern: context))
            Self.messages(list) { m, time in
                DispatchQueue.main.async {
                    guard let self, self.sources[source] != nil else { return }
                    self.receive(m, time)
                }
            }
        }, "create MIDI input")
        try check(MIDIDestinationCreateWithProtocol(client, "midi-epiano" as CFString, ._1_0, &destination) {
            [weak self] list, _ in
            let arrival = DispatchTime.now()
            Self.messages(list) { m, _ in
                DispatchQueue.main.async { self?.control(m, arrival) }
            }
        }, "create MIDI destination")
        refresh()
    }

    private static func messages(_ list: UnsafePointer<MIDIEventList>, _ receive: (Message, Double) -> Void) {
        // The MIDI 1.0 endpoints deliver UMPs. Skip whole non-channel messages, including multiword SysEx.
        let lengths = [1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4]
        for packet in list.unsafeSequence() {
            let words = MIDIEventPacket.WordCollection(packet)
            let stamp = packet.pointee.timeStamp
            let time = AVAudioTime.seconds(forHostTime: stamp == 0 ? mach_absolute_time() : stamp)
            var index = 0
            while index < words.count {
                let word = words[index]
                let type = Int(word >> 28)
                if type == 2 {
                    receive(Message(UInt8(truncatingIfNeeded: word >> 16), UInt8(truncatingIfNeeded: word >> 8),
                                    UInt8(truncatingIfNeeded: word)), time)
                }
                index += lengths[type]
            }
        }
    }

    private func refresh() {
        guard port != 0 else { return }
        let live = Set((0..<MIDIGetNumberOfSources()).map(MIDIGetSource).filter { source in
            guard source != 0 else { return false }
            var offline: Int32 = 0
            MIDIObjectGetIntegerProperty(source, kMIDIPropertyOffline, &offline)
            return offline == 0
        })
        for source in Set(sources.keys).subtracting(live) {
            MIDIPortDisconnectSource(port, source)
            let name = sources.removeValue(forKey: source)!
            removed()
            log("removed \(name)")
        }
        for source in live.subtracting(sources.keys) {
            var text: Unmanaged<CFString>?
            MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &text)
            let name = text?.takeRetainedValue() as String? ?? "source \(source)"
            let status = MIDIPortConnectSource(port, source, UnsafeMutableRawPointer(bitPattern: UInt(source)))
            if status == noErr {
                sources[source] = name
                log("listening to \(name)")
            } else {
                log("could not connect \(name) (\(status))")
            }
        }
    }

    func stop() {
        if client != 0 { MIDIClientDispose(client) }
        port = 0
        destination = 0
        client = 0
        sources.removeAll()
    }
}

func check(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw PianoError("Could not \(operation) (\(status))") }
}

func testSwitch() throws {
    func test(_ label: String, _ notes: [UInt8], _ expected: [Int], gapAt: Int? = nil) throws {
        var heard = [Int]()
        let router = Router { voice, m in
            if m.isPress { heard.append(voice) }
            if m.kind == 12 { heard.append(-1) }
        }
        var time = 0.0
        for (i, note) in notes.enumerated() {
            time += gapAt == i ? 2.01 : 0.25
            router.route(Message(0x90, note, 100), at: time)
            router.route(Message(0x90, note, 0), at: time)
            router.route(Message(0xc0, 25), at: time)
        }
        guard heard == expected else { throw PianoError("FAIL \(label): \(heard)") }
        log("PASS \(label)")
    }
    try test("five Cs on FM piano, next note on synth bass", [60,60,60,60,60,64], [0,0,0,0,0,1])
    try test("C D C C C C stays on FM piano", [60,62,60,60,60,60,64], Array(repeating: 0, count: 7))
    try test("different C restarts count", [60,72,60,60,60,60,64], Array(repeating: 0, count: 7))
    try test("gap over two seconds restarts count", [60,60,60,60,60,64], Array(repeating: 0, count: 6), gapAt: 3)
    let cycle = Voice.all.indices.flatMap { Array(repeating: $0, count: 5) }
    try test("seven switches return to FM piano", Array(repeating: 48, count: cycle.count) + [64], cycle + [0])
}

func testMute() throws {
    func expect(_ ok: Bool, _ label: String) throws {
        guard ok else { throw PianoError("FAIL \(label)") }
        log("PASS \(label)")
    }
    var time = DispatchTime(uptimeNanoseconds: 1_000_000_000)
    var lines = [String]()
    var sent = [(Int, Message)]()
    let router = Router(now: { time }, report: { lines.append($0) }) { sent.append(($0, $1)) }
    let c = Message(0x90, 60, 100)
    let ping = Message(0xbf, 119, 127)
    let close = Message(0xbf, 119, 0)
    func control(_ m: Message) { _ = router.mse(m, receivedAt: time) }
    func recipients(_ m: Message) -> [Int] { sent.filter { $0.1 == m }.map { $0.0 } }

    for m in [c, Message(0xbe, 119, 127), Message(0xbf, 118, 127), Message(0xbf, 119, 1)] { control(m) }
    try expect(sent.isEmpty && lines.isEmpty, "destination ignores notes and unrelated controls")
    control(ping)
    let voices = Array(Voice.all.indices)
    let silenced = (0..<16).allSatisfy { ch in
        [64, 123].allSatisfy { cc in recipients(Message(0xb0 | UInt8(ch), cc, 0)) == voices }
    }
    try expect(silenced && sent.count == voices.count * 32 && lines == ["muted (MSE)"],
               "ping mutes and releases sustain and notes on every voice and channel")
    sent.removeAll()
    for _ in 0..<5 { router.route(c, at: 0) }
    try expect(sent.isEmpty && router.voice == 0, "five muted Cs are dropped and do not switch")
    for off in [Message(0x80, 60), Message(0x90, 60, 0)] {
        router.route(off, at: 0)
        try expect(recipients(off) == voices, "muted note-off (0x\(String(off.status, radix: 16))) reaches every voice")
    }
    sent.removeAll()
    time = time + .seconds(1)
    control(ping)
    time = time + .milliseconds(2999)
    router.updateMute()
    router.route(c, at: 3.999)
    try expect(lines == ["muted (MSE)"] && sent.isEmpty, "renewed ping holds mute through 2.999 seconds")
    time = time + .milliseconds(1)
    router.updateMute()
    router.route(c, at: 4)
    try expect(lines == ["muted (MSE)", "playing"] && recipients(c) == [0], "three seconds of silence restores playing")
    control(ping)
    control(close)
    router.route(c, at: 4)
    try expect(lines.suffix(2) == ["muted (MSE)", "playing"] && recipients(c) == [0, 0], "zero restores playing immediately")

    router.daw = "Logic Pro"
    control(ping)
    control(close)
    router.route(c, at: 4)
    router.daw = nil
    router.route(c, at: 4)
    try expect(lines.suffix(4) == ["muted (Logic Pro)", "muted (MSE)", "muted (Logic Pro)", "playing"]
               && recipients(c) == [0, 0, 0], "DAW keeps mute after MSE closes until the DAW quits")
    try expect(isDAW("com.apple.Logic10") && isDAW("com.ableton.live12") && isDAW("org.musescore.MuseScore")
               && !isDAW("com.apple.logic10.extra") && !isDAW("com.abletonish.live"), "exact and prefix DAW bundle matching")
}
