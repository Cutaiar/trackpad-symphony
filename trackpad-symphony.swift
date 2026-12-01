// trackpad-symphony
//
// A small LAN orchestra for Force Touch trackpads. One Mac conducts; the others join, receive a part,
// synchronize clocks, and play Beethoven's Ode to Joy through their haptic motors at the same moment.
//
// Haptic playback is adapted from nospeaker by Cody Collier (MIT license): it uses the private
// MultitouchSupport framework's MTActuationCreateFromDictionary / MTActuationActuate functions.
// MultitouchSupport is undocumented and may change with any macOS update.

import Darwin
import Foundation
import IOKit
import Network

// MARK: - Clock and interrupts

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)

/// Seconds on this machine's monotonic clock. The absolute value is arbitrary; network sync translates it.
func monotonic() -> Double { Double(mach_absolute_time()) / ticksPerSecond }

func waitUntilClock(_ deadline: Double) {
    while !stopRequested {
        let remaining = deadline - monotonic()
        if remaining <= 0 { return }
        if remaining > 0.0015 {
            usleep(useconds_t(max(0.0001, remaining - 0.0012) * 1_000_000))
        }
    }
}

var stopRequested = false
signal(SIGINT, SIG_IGN)
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global())
interruptSource.setEventHandler { stopRequested = true }
interruptSource.resume()

func fail(_ message: String, headline: String = "trackpad-symphony can't run.", code: Int32 = 1) -> Never {
    leaveDisplay()
    let body = message.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    FileHandle.standardError.write(("\n  " + headline + "\n\n" + body + "\n\n").data(using: .utf8)!)
    exit(code)
}

// MARK: - Haptic motor (private MultitouchSupport API)

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let p = dlsym(mt, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)

var deviceList: CFArray?
var preferExternal = false
var noMotor = false

func macModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("hw.model", &buf, &size, nil, 0)
    return String(cString: buf)
}

let isLaptop = macModel().hasPrefix("MacBook") || IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery")) != 0

func noTrackpad(_ found: Bool) -> Never {
    if !found && !isLaptop {
        fail("""
        This Mac doesn't have a built-in trackpad, and no trackpad is connected.
        Connect a Magic Trackpad (2 or newer, the ones with Force Touch), or test the timing with --no-motor.
        """)
    } else if !found {
        fail("No trackpad was found. Connect or wake the trackpad and run it again, or test timing with --no-motor.")
    } else {
        fail("""
        Found a trackpad, but it doesn't have a Force Touch haptic motor.
        Use a MacBook from 2015 or later, or a Magic Trackpad 2 or newer.
        """)
    }
}

func openMotor() -> CFTypeRef? {
    guard !noMotor else { return nil }
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil else {
        fail("This version of macOS doesn't expose the private trackpad actuation functions this uses.")
    }
    guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else { noTrackpad(false) }
    deviceList = list
    var ids: [(id: UInt64, builtIn: Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
    }
    let ordered = preferExternal ? ids.filter { !$0.builtIn } : ids.sorted { $0.builtIn && !$1.builtIn }
    for d in ordered {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 { return ref }
    }
    if preferExternal {
        fail("--external was given, but no external Magic Trackpad with Force Touch could be opened.")
    }
    noTrackpad(true)
}

var motor: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?
var actuationCount = 0
var lastHz: Double = 0

/// Plays tones together for `ms`. Relative strengths are normalized so the motor is not overdriven.
func playHaptic(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    guard !tones.isEmpty else { return }
    actuationCount += 1
    lastHz = tones.first?.hz ?? 0
    guard !noMotor, let motorPointer else { return }
    let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
        "Tones": tones.map { ["Type": "Sine", "Amplitude": $0.amp / sum, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": $0.hz / 1000] },
    ]
    guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
    _ = actuationPlay!(act, motorPointer, 0, min(1, max(0, level)), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
}

// MARK: - Piece model

enum Part: String, CaseIterable, Codable {
    case strings, brass, woodwinds, percussion

    var title: String { rawValue.capitalized }
}

enum Drum: String, Codable { case kick, tap, hat, crash }

struct ScoreEvent {
    var startBeat: Double
    var durationBeats: Double
    var midis: [Int] = []
    var velocity: Double = 1
    var drum: Drum? = nil
}

struct Piece {
    var id: String
    var title: String
    var bpm: Double
    var beats: Double
    var parts: [Part: [ScoreEvent]]

    var seconds: Double { beats * 60 / bpm }
}

func midi(_ name: String) -> Int {
    let values: [String: Int] = ["C": 0, "C#": 1, "D": 2, "D#": 3, "E": 4, "F": 5, "F#": 6, "G": 7, "G#": 8, "A": 9, "A#": 10, "B": 11]
    var note = name
    guard let octaveChar = note.popLast(), let octave = Int(String(octaveChar)), let pc = values[note] else { return 60 }
    return (octave + 1) * 12 + pc
}

func frequency(_ midiNote: Int) -> Double { 440 * pow(2, Double(midiNote - 69) / 12) }

func noteName(_ midiNote: Int) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    return names[(midiNote % 12 + 12) % 12] + String(midiNote / 12 - 1)
}

/// Beethoven's Ode to Joy in C, transposed upward for the trackpad's cleanest band. The final tonic is
/// extended into a short coda, making the arrangement about 57 seconds at 76 BPM.
func melodyEvents(transpose: Int, velocity: Double = 1, harmony: Bool = false) -> [ScoreEvent] {
    let raw: [(String, Double)] = [
        ("E4", 1), ("E4", 1), ("F4", 1), ("G4", 1),
        ("G4", 1), ("F4", 1), ("E4", 1), ("D4", 1),
        ("C4", 1), ("C4", 1), ("D4", 1), ("E4", 1),
        ("E4", 1.5), ("D4", 0.5), ("D4", 2),

        ("E4", 1), ("E4", 1), ("F4", 1), ("G4", 1),
        ("G4", 1), ("F4", 1), ("E4", 1), ("D4", 1),
        ("C4", 1), ("C4", 1), ("D4", 1), ("E4", 1),
        ("D4", 1.5), ("C4", 0.5), ("C4", 2),

        ("D4", 1), ("D4", 1), ("E4", 1), ("C4", 1),
        ("D4", 1), ("E4", 0.5), ("F4", 0.5), ("E4", 1), ("C4", 1),
        ("D4", 1), ("E4", 0.5), ("F4", 0.5), ("E4", 1), ("D4", 1),
        ("C4", 1), ("D4", 1), ("G3", 2),

        ("E4", 1), ("E4", 1), ("F4", 1), ("G4", 1),
        ("G4", 1), ("F4", 1), ("E4", 1), ("D4", 1),
        ("C4", 1), ("C4", 1), ("D4", 1), ("E4", 1),
        ("D4", 1.5), ("C4", 0.5), ("C4", 10),
    ]
    let thirdUp: [Int: Int] = [0: 4, 2: 3, 4: 3, 5: 4, 7: 4, 9: 3, 11: 3]
    var out: [ScoreEvent] = []
    var beat = 0.0
    for (name, duration) in raw {
        var note = midi(name) + transpose
        if harmony { note += thirdUp[note % 12] ?? 3 }
        // Parallel harmony can become piercing at the top of the motor's range; fold those notes down.
        if harmony && note > midi("G6") { note -= 12 }
        out.append(ScoreEvent(startBeat: beat, durationBeats: duration, midis: [note], velocity: velocity))
        beat += duration
    }
    return out
}

// Generic helpers for the additional piece arrangements.
func diatonicThird(_ note: Int, scale: [Int]) -> Int {
    guard let degree = scale.firstIndex(of: note % 12) else { return note + 3 }
    let target = scale[(degree + 2) % scale.count]
    var delta = (target - note % 12 + 12) % 12
    if delta == 0 { delta = 12 }
    return note + delta
}

func sequenceEvents(_ raw: [(String, Double)], transpose: Int, velocity: Double = 1, harmonyScale: [Int]? = nil) -> [ScoreEvent] {
    var out: [ScoreEvent] = []
    var beat = 0.0
    for (name, duration) in raw {
        var note = midi(name) + transpose
        if let harmonyScale { note = diatonicThird(note, scale: harmonyScale) }
        if harmonyScale != nil && note > midi("G6") { note -= 12 }
        out.append(ScoreEvent(startBeat: beat, durationBeats: duration, midis: [note], velocity: velocity))
        beat += duration
    }
    return out
}

func repeated(_ theme: [(String, Double)], times: Int) -> [(String, Double)] {
    var out: [(String, Double)] = []
    for _ in 0..<times { out += theme }
    return out
}

func scaleVelocity(_ events: [ScoreEvent], by amount: Double, after beat: Double = -1) -> [ScoreEvent] {
    events.map { event in
        var copy = event
        if event.startBeat >= beat { copy.velocity *= amount }
        return copy
    }
}

func scoreBeats(_ parts: [Part: [ScoreEvent]]) -> Double {
    parts.values.flatMap { $0 }.map { $0.startBeat + $0.durationBeats }.max() ?? 0
}

func brassEvents() -> [ScoreEvent] {
    // Two half-note bass impulses per bar: mostly tonic/dominant, intentionally simple and sturdy.
    let bars: [(String, String)] = [
        ("C3", "G3"), ("G3", "D4"), ("C3", "G3"), ("C3", "G3"),
        ("C3", "G3"), ("G3", "D4"), ("C3", "G3"), ("G3", "C4"),
        ("G3", "D4"), ("C3", "G3"), ("G3", "D4"), ("C3", "G3"),
        ("C3", "G3"), ("G3", "D4"), ("C3", "G3"), ("G3", "C4"),
    ]
    var out: [ScoreEvent] = []
    for (bar, pair) in bars.enumerated() {
        let start = Double(bar * 4)
        let root = midi(pair.0)
        let second = midi(pair.1)
        out.append(ScoreEvent(startBeat: start, durationBeats: 2, midis: [root], velocity: 0.9))
        if bar == 15 {
            out.append(ScoreEvent(startBeat: start + 2, durationBeats: 10, midis: [midi("C3"), midi("G3"), midi("C4")], velocity: 1))
        } else {
            out.append(ScoreEvent(startBeat: start + 2, durationBeats: 2, midis: [second], velocity: 0.85))
        }
    }
    return out
}

func percussionEvents() -> [ScoreEvent] {
    var out: [ScoreEvent] = []
    for bar in 0..<16 {
        let start = Double(bar * 4)
        out.append(ScoreEvent(startBeat: start, durationBeats: 0.2, velocity: bar % 4 == 0 ? 1 : 0.8, drum: .kick))
        out.append(ScoreEvent(startBeat: start + 1, durationBeats: 0.08, velocity: 0.55, drum: .hat))
        out.append(ScoreEvent(startBeat: start + 2, durationBeats: 0.16, velocity: 0.7, drum: .tap))
        out.append(ScoreEvent(startBeat: start + 3, durationBeats: 0.08, velocity: 0.55, drum: .hat))
        if bar >= 8 && bar <= 11 {
            out.append(ScoreEvent(startBeat: start + 3.5, durationBeats: 0.08, velocity: 0.55, drum: .hat))
        }
        if [3, 7, 11].contains(bar) {
            out.append(ScoreEvent(startBeat: start + 3.5, durationBeats: 0.22, velocity: 0.8, drum: .crash))
        }
    }
    out.append(ScoreEvent(startBeat: 62, durationBeats: 0.25, velocity: 1, drum: .crash))
    out.append(ScoreEvent(startBeat: 64, durationBeats: 0.2, velocity: 0.7, drum: .kick))
    return out
}

func williamTellTheme() -> [(String, Double)] {
    let gallop: [(String, Double)] = [("G4", 0.25), ("G4", 0.25), ("G4", 0.5), ("G4", 0.25), ("G4", 0.25), ("G4", 0.5)]
    let rise: [(String, Double)] = [("G4", 0.25), ("G4", 0.25), ("C5", 0.5), ("D5", 0.5), ("E5", 0.5)]
    let cadence: [(String, Double)] = [("G4", 0.25), ("C5", 0.25), ("E5", 0.5), ("D5", 0.5), ("B4", 0.5)]
    var out: [(String, Double)] = []
    out += gallop
    out += rise
    out += gallop
    out += cadence
    out += gallop
    out += rise
    out += gallop
    out += cadence
    out.append(("C5", 2))
    return out
}

func williamTellPiece() -> Piece {
    let raw = repeated(williamTellTheme(), times: 5)
    var strings = sequenceEvents(raw, transpose: 12)
    strings[strings.count - 1].durationBeats += 4
    strings = strings.map { event in
        var copy = event
        let repetition = min(4, Int(event.startBeat / 18))
        copy.velocity *= 0.72 + Double(repetition) * 0.07
        return copy
    }

    var woodwindEvents = sequenceEvents(raw, transpose: 12, velocity: 0.68, harmonyScale: [0, 2, 4, 5, 7, 9, 11])
    woodwindEvents[woodwindEvents.count - 1].durationBeats += 4
    let woodwinds = woodwindEvents.filter { $0.startBeat >= 18 }

    var brass: [ScoreEvent] = []
    for bar in 0..<44 {
        let start = Double(bar * 2)
        let inTheme = bar % 9
        let root = (inTheme == 3 || inTheme == 7) ? "G2" : "C3"
        let repetition = min(4, Int(start / 18))
        brass.append(ScoreEvent(startBeat: start, durationBeats: 2, midis: [midi(root)], velocity: 0.65 + Double(repetition) * 0.08))
    }
    brass.append(ScoreEvent(startBeat: 88, durationBeats: 6, midis: [midi("C3"), midi("G3"), midi("C4")], velocity: 1))

    var percussion: [ScoreEvent] = []
    for beat in 0..<94 {
        let start = Double(beat)
        let intensity = start < 18 ? 0.55 : start < 36 ? 0.7 : start < 54 ? 0.85 : 1.0
        percussion.append(ScoreEvent(startBeat: start, durationBeats: 0.14, velocity: intensity, drum: .kick))
        percussion.append(ScoreEvent(startBeat: start + 0.25, durationBeats: 0.06, velocity: 0.42 * intensity, drum: .hat))
        percussion.append(ScoreEvent(startBeat: start + 0.5, durationBeats: 0.1, velocity: 0.58 * intensity, drum: .tap))
        percussion.append(ScoreEvent(startBeat: start + 0.75, durationBeats: 0.06, velocity: 0.42 * intensity, drum: .hat))
    }
    percussion.append(ScoreEvent(startBeat: 88, durationBeats: 0.2, velocity: 1, drum: .crash))

    let parts: [Part: [ScoreEvent]] = [
        .strings: strings.sorted { $0.startBeat < $1.startBeat },
        .brass: brass.sorted { $0.startBeat < $1.startBeat },
        .woodwinds: woodwinds.sorted { $0.startBeat < $1.startBeat },
        .percussion: percussion.sorted { $0.startBeat < $1.startBeat },
    ]
    return Piece(id: "william-tell", title: "William Tell Overture — Rossini", bpm: 132, beats: scoreBeats(parts), parts: parts)
}

func mountainKingTheme() -> [(String, Double)] {
    let first = ["B3", "C#4", "D4", "E4", "F#4", "D4", "F#4", "F4", "C#4", "F4", "E4", "C4", "E4"]
    let second = ["B3", "C#4", "D4", "E4", "F#4", "D4", "F#4", "B4", "A4", "F#4", "D4", "F#4", "A4"]
    let fourth = ["B3", "C#4", "D4", "E4", "F#4", "D4", "F#4", "B4", "A4", "F#4", "D4", "F#4", "B3"]
    var names: [String] = []
    names += first
    names += second
    names += first
    names += fourth
    return names.map { ($0, 0.5) }
}

func mountainKingPiece() -> Piece {
    let themeBeats = mountainKingTheme().reduce(0.0) { $0 + $1.1 }
    let secondPass = themeBeats
    let finalPass = themeBeats * 2
    let themeEnd = themeBeats * 3
    let pieceEnd = themeEnd + 8

    var raw = repeated(mountainKingTheme(), times: 3)
    raw.append(("B3", 8))
    var strings = sequenceEvents(raw, transpose: 12)
    strings = strings.map { event in
        var copy = event
        copy.velocity *= event.startBeat < secondPass ? 0.65 : event.startBeat < finalPass ? 0.82 : 1.0
        return copy
    }

    let harmony = sequenceEvents(raw, transpose: 12, velocity: 0.66, harmonyScale: [11, 1, 2, 4, 5, 7, 9])
    let woodwinds = harmony.filter { $0.startBeat >= secondPass }

    var brass: [ScoreEvent] = []
    for step in 0..<Int(themeEnd / 2) {
        let start = Double(step * 2)
        let phrasePosition = start.truncatingRemainder(dividingBy: themeBeats)
        let root = phrasePosition < themeBeats / 2 ? "B2" : "F#2"
        let intensity = start < secondPass ? 0.55 : start < finalPass ? 0.78 : 1.0
        brass.append(ScoreEvent(startBeat: start, durationBeats: 2, midis: [midi(root)], velocity: intensity))
    }
    brass.append(ScoreEvent(startBeat: themeEnd, durationBeats: 8, midis: [midi("B2"), midi("F#3"), midi("B3")], velocity: 1))

    var percussion: [ScoreEvent] = []
    for beat in 0..<Int(pieceEnd) {
        let start = Double(beat)
        if start < secondPass {
            if beat % 4 == 0 { percussion.append(ScoreEvent(startBeat: start, durationBeats: 0.15, velocity: 0.55, drum: .kick)) }
        } else if start < finalPass {
            if beat % 2 == 0 { percussion.append(ScoreEvent(startBeat: start, durationBeats: 0.15, velocity: 0.72, drum: .kick)) }
            percussion.append(ScoreEvent(startBeat: start + 0.5, durationBeats: 0.06, velocity: 0.35, drum: .hat))
        } else {
            percussion.append(ScoreEvent(startBeat: start, durationBeats: 0.14, velocity: 0.9, drum: .kick))
            if beat % 2 == 1 { percussion.append(ScoreEvent(startBeat: start, durationBeats: 0.1, velocity: 0.55, drum: .tap)) }
            percussion.append(ScoreEvent(startBeat: start + 0.5, durationBeats: 0.06, velocity: 0.45, drum: .hat))
        }
    }
    percussion.append(ScoreEvent(startBeat: themeEnd, durationBeats: 0.24, velocity: 1, drum: .crash))

    let parts: [Part: [ScoreEvent]] = [
        .strings: strings.sorted { $0.startBeat < $1.startBeat },
        .brass: brass.sorted { $0.startBeat < $1.startBeat },
        .woodwinds: woodwinds.sorted { $0.startBeat < $1.startBeat },
        .percussion: percussion.sorted { $0.startBeat < $1.startBeat },
    ]
    return Piece(id: "mountain-king", title: "In the Hall of the Mountain King — Grieg", bpm: 104, beats: scoreBeats(parts), parts: parts)
}

let defaultPieceID = "ode-to-joy"
let availablePieceIDs = ["ode-to-joy", "william-tell", "mountain-king"]

func makePiece(id: String = defaultPieceID) -> Piece? {
    if id == "william-tell" { return williamTellPiece() }
    if id == "mountain-king" { return mountainKingPiece() }
    guard id == defaultPieceID else { return nil }
    let strings = melodyEvents(transpose: 24, velocity: 1)
    let woodwinds = melodyEvents(transpose: 24, velocity: 0.72, harmony: true)
    return Piece(
        id: defaultPieceID,
        title: "Ode to Joy — Beethoven",
        bpm: 76,
        beats: 72,
        parts: [
            .strings: strings.sorted { $0.startBeat < $1.startBeat },
            .brass: brassEvents().sorted { $0.startBeat < $1.startBeat },
            .woodwinds: woodwinds.sorted { $0.startBeat < $1.startBeat },
            .percussion: percussionEvents().sorted { $0.startBeat < $1.startBeat },
        ]
    )
}

func requirePiece(_ id: String) -> Piece {
    guard let piece = makePiece(id: id) else {
        fail("Unknown piece '\(id)'. Available pieces: \(availablePieceIDs.joined(separator: ", ")).", code: 64)
    }
    return piece
}

// MARK: - Instrument renderer

func envelope(age: Double, duration: Double, attack: Double, release: Double) -> Double {
    var e = min(1, age / max(0.001, attack))
    let left = duration - age
    if left < release { e *= max(0, left / release) }
    return max(0, min(1, e))
}

func pitchedTones(part: Part, midiNote: Int, age: Double, duration: Double, velocity: Double) -> [(hz: Double, amp: Double)] {
    var f = frequency(midiNote)
    var result: [(hz: Double, amp: Double)] = []
    switch part {
    case .strings:
        if age > 0.12 { f *= pow(2, 0.16 * sin(2 * .pi * 5.6 * age) / 12) }
        let e = envelope(age: age, duration: duration, attack: 0.025, release: 0.09) * velocity
        result.append((f, 0.78 * e))
        if f * 2 < 3950 { result.append((f * 2, 0.18 * e)) }
        if f * 3 < 3950 { result.append((f * 3, 0.05 * e)) }
    case .woodwinds:
        if age > 0.2 { f *= pow(2, 0.08 * sin(2 * .pi * 4.8 * age) / 12) }
        let e = envelope(age: age, duration: duration, attack: 0.055, release: 0.11) * velocity
        result.append((f, 0.9 * e))
        if f * 2 < 3950 { result.append((f * 2, 0.09 * e)) }
    case .brass:
        if age < 0.035 { f *= pow(2, -0.35 * (1 - age / 0.035) / 12) }
        let e = envelope(age: age, duration: duration, attack: 0.018, release: 0.07) * velocity
        result.append((f, 0.7 * e))
        if f * 2 < 3950 { result.append((f * 2, 0.48 * e)) }
        if f * 3 < 3950 { result.append((f * 3, 0.28 * e)) }
        if f * 4 < 3950 { result.append((f * 4, 0.12 * e)) }
    case .percussion:
        break
    }
    return result
}

func percussionTones(_ drum: Drum, age: Double, velocity: Double) -> [(hz: Double, amp: Double)] {
    switch drum {
    case .kick:
        guard age < 0.16 else { return [] }
        let f = 130 + 700 * exp(-age / 0.022)
        return [(f, 1.25 * velocity * exp(-age / 0.055))]
    case .tap:
        guard age < 0.11 else { return [] }
        return [(760 + 240 * exp(-age / 0.025), 0.8 * velocity * exp(-age / 0.035)),
                (1520, 0.2 * velocity * exp(-age / 0.025))]
    case .hat:
        guard age < 0.045 else { return [] }
        return [(3951, 0.8 * velocity * exp(-age / 0.012))]
    case .crash:
        guard age < 0.22 else { return [] }
        let e = velocity * exp(-age / 0.06)
        return [(Double.random(in: 1800...3900), 0.55 * e),
                (Double.random(in: 1800...3900), 0.45 * e)]
    }
}

func sampleScore(part: Part, events: [ScoreEvent], piece: Piece, at t: Double) -> (tones: [(hz: Double, amp: Double)], step: Double, label: String) {
    let secondsPerBeat = 60 / piece.bpm
    var tones: [(hz: Double, amp: Double)] = []
    var labels: [String] = []
    var percussionActive = false
    var nearestBoundary = piece.seconds
    var nearestStart = piece.seconds

    for event in events {
        let start = event.startBeat * secondsPerBeat
        let duration = event.durationBeats * secondsPerBeat
        let end = start + duration
        if start > t { nearestStart = min(nearestStart, start) }
        if end > t { nearestBoundary = min(nearestBoundary, end) }
        guard t >= start && t < end else { continue }
        let age = t - start
        if let drum = event.drum {
            percussionActive = true
            tones.append(contentsOf: percussionTones(drum, age: age, velocity: event.velocity))
            labels.append(drum.rawValue)
        } else {
            for note in event.midis {
                tones.append(contentsOf: pitchedTones(part: part, midiNote: note, age: age, duration: duration, velocity: event.velocity))
                labels.append(noteName(note))
            }
        }
    }

    tones.sort { $0.amp > $1.amp }
    tones = Array(tones.prefix(6))

    var step = 0.02
    if percussionActive { step = 0.005 }
    if nearestBoundary > t { step = min(step, nearestBoundary - t + 0.0005) }
    if nearestStart > t { step = min(step, nearestStart - t + 0.0002) }
    if tones.isEmpty && nearestStart > t {
        step = max(0.003, nearestStart - t)
    } else {
        step = max(0.002, step)
    }
    return (tones, step, labels.joined(separator: " "))
}

// MARK: - Terminal display

var plainDisplay = false
var displayStarted = false

func enterDisplay() {
    guard !plainDisplay, !displayStarted else { return }
    displayStarted = true
    print("\u{001B}[?1049h\u{001B}[2J", terminator: "")
}

func leaveDisplay() {
    guard !plainDisplay, displayStarted else { return }
    print("\u{001B}[?1049l")
    displayStarted = false
}

func bar(_ value: Double, width: Int) -> String {
    let filled = max(0, min(width, Int((value * Double(width)).rounded())))
    return String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
}

func timelineRows(part: Part, events: [ScoreEvent], piece: Piece, at t: Double) -> [String] {
    let cols = 48
    let rows = part == .percussion ? 4 : 6
    let window = 6.0
    let endLimit = max(window, piece.seconds)
    let start = max(0, min(t - 1, endLimit - window))
    let end = start + window
    var grid = Array(repeating: Array(repeating: Character(" "), count: cols), count: rows)

    let allNotes = events.flatMap { $0.midis }
    let lo = allNotes.min() ?? 0
    let hi = allNotes.max() ?? 1
    func lane(for event: ScoreEvent) -> Int {
        if part == .percussion {
            switch event.drum ?? .hat {
            case .crash: return 0
            case .hat: return 1
            case .tap: return 2
            case .kick: return 3
            }
        }
        let note = event.midis.first ?? lo
        if hi == lo { return rows / 2 }
        return max(0, min(rows - 1, Int((Double(hi - note) / Double(hi - lo)) * Double(rows - 1))))
    }

    let secondsPerBeat = 60 / piece.bpm
    for event in events {
        let eventStart = event.startBeat * secondsPerBeat
        let eventEnd = eventStart + event.durationBeats * secondsPerBeat
        guard eventEnd >= start, eventStart <= end else { continue }
        let x0 = max(0, min(cols - 1, Int(((eventStart - start) / window) * Double(cols))))
        let x1 = max(x0, min(cols - 1, Int(((eventEnd - start) / window) * Double(cols))))
        let lane = lane(for: event)
        for x in x0...x1 where grid[lane][x] == " " { grid[lane][x] = "─" }
        grid[lane][x0] = "●"
    }

    let nowX = max(0, min(cols - 1, Int(((t - start) / window) * Double(cols))))
    for row in 0..<rows where grid[row][nowX] == " " { grid[row][nowX] = "│" }

    let label: String
    if part == .percussion { label = "crash top · kick bottom" } else { label = "\(noteName(hi)) top · \(noteName(lo)) bottom" }
    return ["timeline \(label)"] + grid.map { "  " + String($0) }
}

func drawScreen(title: String, part: Part?, status: String, progress: Double, clock: Double, notes: String, roster: [RosterEntry], timeline: [String] = []) {
    if plainDisplay { return }
    enterDisplay()
    let line = String(repeating: "─", count: 74)
    var rows: [String] = []
    rows.append("  TRACKPAD SYMPHONY".padding(toLength: 74, withPad: " ", startingAt: 0))
    rows.append("  \(title)".padding(toLength: 74, withPad: " ", startingAt: 0))
    rows.append(line)
    rows.append("  part      \(part?.title ?? "assigning…")".padding(toLength: 74, withPad: " ", startingAt: 0))
    rows.append("  status    \(status)".padding(toLength: 74, withPad: " ", startingAt: 0))
    rows.append("  time      \(String(format: "%05.1f", clock))s".padding(toLength: 74, withPad: " ", startingAt: 0))
    rows.append("  progress  \(bar(progress, width: 38)) \(Int((progress * 100).rounded()))%".padding(toLength: 74, withPad: " ", startingAt: 0))
    rows.append("  sounding  \(notes)".padding(toLength: 74, withPad: " ", startingAt: 0))
    if !roster.isEmpty {
        rows.append(line)
        rows.append("  ensemble".padding(toLength: 74, withPad: " ", startingAt: 0))
        for p in roster.sorted(by: { $0.part.rawValue < $1.part.rawValue }) {
            let check = p.ready ? "ready" : "syncing"
            let here = p.local ? " (this Mac)" : ""
            rows.append("    \(p.part.title.padding(toLength: 11, withPad: " ", startingAt: 0)) \(p.name)\(here) — \(check)".padding(toLength: 74, withPad: " ", startingAt: 0))
        }
    }
    if !timeline.isEmpty {
        rows.append(line)
        for row in timeline { rows.append("  \(row)".padding(toLength: 74, withPad: " ", startingAt: 0)) }
    }
    rows.append(line)
    rows.append("  Ctrl-C stops this Mac.".padding(toLength: 74, withPad: " ", startingAt: 0))
    while rows.count < 24 { rows.append("".padding(toLength: 74, withPad: " ", startingAt: 0)) }
    let out = rows.prefix(24).map { "\u{001B}[2K" + $0 }.joined(separator: "\n")
    print("\u{001B}[H" + out, terminator: "")
    fflush(stdout)
}

func plainLine(_ text: String) {
    if plainDisplay { print(text); fflush(stdout) }
}

// MARK: - Network messages

struct Message: Codable {
    var type: String
    var name: String?
    var requestedPart: String?
    var part: String?
    var pingID: Int?
    var serverTime: Double?
    var piece: String?
    var bpm: Double?
    var duration: Double?
    var reason: String?
}

func encodeMessage(_ message: Message) -> Data {
    var data = (try? JSONEncoder().encode(message)) ?? Data()
    data.append(0x0a)
    return data
}

func decodeMessages(from buffer: inout Data) -> [Message] {
    var messages: [Message] = []
    while let newline = buffer.firstIndex(of: 0x0a) {
        let line = buffer.prefix(upTo: newline)
        buffer.removeSubrange(...newline)
        if let message = try? JSONDecoder().decode(Message.self, from: line) { messages.append(message) }
    }
    return messages
}

func machineName() -> String {
    Host.current().localizedName ?? ProcessInfo.processInfo.hostName
}

struct RosterEntry {
    var name: String
    var part: Part
    var ready: Bool
    var local: Bool
}

// MARK: - Conductor server

final class ConductorServer {
    struct Player {
        var id: UUID
        var name: String
        var part: Part
        var ready: Bool
        var local: Bool
    }

    final class Link {
        let id: UUID
        let connection: NWConnection
        var buffer = Data()
        init(id: UUID, connection: NWConnection) { self.id = id; self.connection = connection }
    }

    let port: UInt16
    let expectedPlayers: Int
    let pieceID: String
    let queue = DispatchQueue(label: "trackpad-symphony.conductor")
    let lock = NSLock()
    var listener: NWListener?
    var players: [UUID: Player] = [:]
    var links: [UUID: Link] = [:]
    var startServerTime: Double?
    var listenerError: String?

    init(port: UInt16, expectedPlayers: Int, pieceID: String) {
        self.port = port
        self.expectedPlayers = expectedPlayers
        self.pieceID = pieceID
        let localID = UUID()
        players[localID] = Player(id: localID, name: machineName(), part: .strings, ready: true, local: true)
    }

    func start() {
        do {
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw NSError(domain: "port", code: 1) }
            let listener = try NWListener(using: .tcp, on: endpointPort)
            listener.service = NWListener.Service(name: machineName(), type: "_symphony._tcp")
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state { self?.listenerError = error.localizedDescription }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
            queue.async { self.checkStart() }
        } catch {
            listenerError = error.localizedDescription
        }
    }

    func accept(_ connection: NWConnection) {
        let id = UUID()
        let link = Link(id: id, connection: connection)
        links[id] = link
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed = state { self.removeLink(id) }
            if case .cancelled = state { self.removeLink(id) }
        }
        connection.start(queue: queue)
        receive(link)
    }

    func removeLink(_ id: UUID) {
        queue.async {
            self.links.removeValue(forKey: id)
            if let player = self.players.first(where: { !$0.value.local && $0.key == id }) {
                self.players.removeValue(forKey: player.key)
            }
        }
    }

    func send(_ message: Message, to link: Link) {
        link.connection.send(content: encodeMessage(message), completion: .contentProcessed { _ in })
    }

    func broadcast(_ message: Message) {
        for link in links.values { send(message, to: link) }
    }

    func receive(_ link: Link) {
        link.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                link.buffer.append(data)
                for message in decodeMessages(from: &link.buffer) { self.handle(message, link: link) }
            }
            if error != nil || complete {
                self.removeLink(link.id)
            } else {
                self.receive(link)
            }
        }
    }

    func handle(_ message: Message, link: Link) {
        switch message.type {
        case "hello":
            guard startServerTime == nil else {
                send(Message(type: "reject", reason: "the performance already started"), to: link)
                link.connection.cancel()
                return
            }
            let requested = message.requestedPart.flatMap(Part.init(rawValue:))
            let available = Part.allCases.filter { part in !players.values.contains { $0.part == part } }
            if available.isEmpty {
                send(Message(type: "reject", reason: "all four parts are already taken"), to: link)
                link.connection.cancel()
                return
            }
            let part: Part
            if let requested, available.contains(requested) { part = requested } else { part = available.first! }
            players[link.id] = Player(id: link.id, name: message.name ?? "unknown Mac", part: part, ready: false, local: false)
            send(Message(type: "welcome", part: part.rawValue, serverTime: monotonic()), to: link)
        case "ping":
            send(Message(type: "pong", pingID: message.pingID, serverTime: monotonic()), to: link)
        case "ready":
            players[link.id]?.ready = true
            checkStart()
        default:
            break
        }
    }

    func checkStart() {
        guard startServerTime == nil else { return }
        guard players.count >= expectedPlayers, players.values.allSatisfy({ $0.ready }) else { return }
        guard let piece = makePiece(id: pieceID) else { return }
        let start = monotonic() + 5
        startServerTime = start
        broadcast(Message(type: "start", serverTime: start, piece: piece.id, bpm: piece.bpm, duration: piece.seconds))
    }

    func roster() -> [RosterEntry] {
        queue.sync { players.values.map { RosterEntry(name: $0.name, part: $0.part, ready: $0.ready, local: $0.local) } }
    }

    func snapshot() -> (start: Double?, error: String?, count: Int) {
        queue.sync { (startServerTime, listenerError, players.count) }
    }
}

// MARK: - Player client

enum ClientPhase: String {
    case connecting, syncing, waiting, readyToPlay, failed
}

final class PlayerClient {
    let host: String
    let port: UInt16
    let requestedPart: Part?
    let queue = DispatchQueue(label: "trackpad-symphony.player")
    let lock = NSLock()
    var connection: NWConnection?
    var browser: NWBrowser?
    var buffer = Data()
    var phase: ClientPhase = .connecting
    var errorText: String?
    var assignedPart: Part?
    var pieceID: String?
    var clockOffset: Double?
    var startLocalTime: Double?
    var pingID = 0
    var pingSent: [Int: Double] = [:]
    var samples: [(rtt: Double, offset: Double)] = []
    var syncing = false

    init(host: String, port: UInt16, requestedPart: Part?) {
        self.host = host
        self.port = port
        self.requestedPart = requestedPart
    }

    func connect() {
        if host.isEmpty {
            browse()
        } else {
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
                phase = .failed; errorText = "bad port"; return
            }
            open(NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: endpointPort))
        }
    }

    func browse() {
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_symphony._tcp", domain: nil)
        let browser = NWBrowser(for: descriptor, using: .tcp)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.connection == nil, let endpoint = results.first?.endpoint else { return }
            self.browser?.cancel()
            self.open(endpoint)
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state { self.phase = .failed; self.errorText = error.localizedDescription }
        }
        browser.start(queue: queue)
    }

    func open(_ endpoint: NWEndpoint) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.send(Message(type: "hello", name: machineName(), requestedPart: self.requestedPart?.rawValue))
            case .failed(let error):
                self.phase = .failed; self.errorText = error.localizedDescription
            case .cancelled:
                if self.phase != .readyToPlay { self.phase = .failed; self.errorText = self.errorText ?? "connection closed" }
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive(conn)
    }

    func send(_ message: Message) {
        connection?.send(content: encodeMessage(message), completion: .contentProcessed { _ in })
    }

    func receive(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                for message in decodeMessages(from: &self.buffer) { self.handle(message) }
            }
            if error == nil && !complete { self.receive(conn) }
        }
    }

    func handle(_ message: Message) {
        switch message.type {
        case "welcome":
            if let raw = message.part, let part = Part(rawValue: raw) {
                assignedPart = part
                phase = .syncing
                if !syncing { syncing = true; sendPing() }
            }
        case "pong":
            guard let id = message.pingID, let sent = pingSent[id], let serverTime = message.serverTime else { return }
            let received = monotonic()
            let rtt = received - sent
            let offset = serverTime - (sent + rtt / 2)
            samples.append((rtt, offset))
            if samples.count < 9 {
                queue.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.sendPing() }
            } else {
                finishSync()
            }
        case "start":
            guard let serverStart = message.serverTime, let offset = clockOffset else { return }
            pieceID = message.piece ?? defaultPieceID
            startLocalTime = serverStart - offset
            phase = .readyToPlay
        case "reject":
            phase = .failed
            errorText = message.reason ?? "rejected"
        default:
            break
        }
    }

    func sendPing() {
        guard phase == .syncing || samples.count < 9 else { return }
        pingID += 1
        pingSent[pingID] = monotonic()
        send(Message(type: "ping", pingID: pingID))
    }

    func finishSync() {
        let best = samples.sorted { $0.rtt < $1.rtt }.prefix(3).map { $0.offset }.sorted()
        guard !best.isEmpty else { return }
        clockOffset = best[best.count / 2]
        phase = .waiting
        send(Message(type: "ready"))
    }

    func snapshot() -> (phase: ClientPhase, part: Part?, pieceID: String?, start: Double?, error: String?, offset: Double?) {
        queue.sync { (phase, assignedPart, pieceID, startLocalTime, errorText, clockOffset) }
    }
}

// MARK: - Performance

func render(part: Part, piece: Piece, startClock: Double, secondsLimit: Double?, rosterProvider: () -> [RosterEntry]) {
    let events = piece.parts[part] ?? []
    let total = min(piece.seconds, secondsLimit ?? piece.seconds)
    var lastDraw = 0.0
    var printedStart = false

    while monotonic() < startClock && !stopRequested {
        let remaining = startClock - monotonic()
        if !plainDisplay || Int(remaining * 2) != Int((remaining + 0.1) * 2) {
            drawScreen(title: piece.title, part: part, status: "starting in \(String(format: "%.1f", max(0, remaining)))s", progress: 0, clock: 0, notes: "", roster: rosterProvider(), timeline: timelineRows(part: part, events: events, piece: piece, at: 0))
        }
        if plainDisplay && !printedStart {
            printedStart = true
            plainLine("\(part.title) starts in \(String(format: "%.1f", remaining))s")
        }
        usleep(100_000)
    }

    var t = 0.0
    while t < total && !stopRequested {
        let sample = sampleScore(part: part, events: events, piece: piece, at: t)
        let step = min(sample.step, max(0.001, total - t))
        if !sample.tones.isEmpty {
            let level = Float(min(1, sample.tones.reduce(0) { $0 + $1.amp }))
            playHaptic(sample.tones, ms: step * 1000, level: level)
        }
        if monotonic() - lastDraw > 0.1 {
            lastDraw = monotonic()
            drawScreen(title: piece.title, part: part, status: "playing", progress: t / total, clock: t, notes: sample.label, roster: rosterProvider(), timeline: timelineRows(part: part, events: events, piece: piece, at: t))
        }
        t += step
        waitUntilClock(startClock + t)
    }

    drawScreen(title: piece.title, part: part, status: stopRequested ? "stopped" : "finished", progress: min(1, t / total), clock: t, notes: "", roster: rosterProvider(), timeline: timelineRows(part: part, events: events, piece: piece, at: t))
    plainLine("\(part.title): \(stopRequested ? "stopped" : "finished") after \(String(format: "%.1f", t))s")
    usleep(700_000)
}

// MARK: - Command line

struct Options {
    enum Mode { case conduct, join, solo }
    var mode: Mode = .conduct
    var host = ""
    var part: Part?
    var port: UInt16 = 47777
    var players = 4
    var pieceID = defaultPieceID
    var secondsLimit: Double?
}

func usage() -> String {
    """
      trackpad-symphony                         conduct a 4-Mac performance on this Mac
      trackpad-symphony conduct --players 2      conduct a smaller ensemble
      trackpad-symphony join                     find a conductor on this network
      trackpad-symphony join other-mac.local     join a conductor by name
      trackpad-symphony join HOST --part brass   join as a chosen part
      trackpad-symphony solo strings             rehearse one part without networking

      parts: strings, brass, woodwinds, percussion
      pieces: ode-to-joy, william-tell, mountain-king
      options: --piece NAME --port N --seconds N --external --no-motor --plain
      list pieces: trackpad-symphony --pieces
    """
}

var args = Array(CommandLine.arguments.dropFirst())
if args.contains("--help") || args.contains("-h") {
    print(usage())
    exit(0)
}
if args.contains("--pieces") {
    for id in availablePieceIDs {
        if let piece = makePiece(id: id) {
            print("\(id.padding(toLength: 14, withPad: " ", startingAt: 0)) \(piece.title) · \(Int(piece.seconds.rounded()))s")
        }
    }
    exit(0)
}

var options = Options()
if let first = args.first, !first.hasPrefix("--") {
    args.removeFirst()
    switch first {
    case "conduct": options.mode = .conduct
    case "join": options.mode = .join
    case "solo": options.mode = .solo
    default:
        fail("Unknown command '\(first)'.\n" + usage(), headline: "trackpad-symphony didn't understand that.", code: 64)
    }
}

func value(for flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.remove(at: i + 1); args.remove(at: i)
    return value
}

func flagExists(_ flag: String) -> Bool {
    if let i = args.firstIndex(of: flag) { args.remove(at: i); return true }
    return false
}

if let value = value(for: "--part") {
    guard let part = Part(rawValue: value.lowercased()) else { fail("Unknown part '\(value)'. Use strings, brass, woodwinds, or percussion.", code: 64) }
    options.part = part
}
if let value = value(for: "--port") {
    guard let number = UInt16(value), number > 0 else { fail("--port needs a number from 1 to 65535.", code: 64) }
    options.port = number
}
if let value = value(for: "--players") {
    guard let number = Int(value), number > 0, number <= 4 else { fail("--players needs a number from 1 to 4.", code: 64) }
    options.players = number
}
if let value = value(for: "--seconds") {
    guard let number = Double(value), number > 0 else { fail("--seconds needs a positive number.", code: 64) }
    options.secondsLimit = number
}
if let value = value(for: "--piece") {
    guard makePiece(id: value) != nil else { fail("Unknown piece '\(value)'. Available piece: \(defaultPieceID).", code: 64) }
    options.pieceID = value
}
preferExternal = flagExists("--external")
noMotor = flagExists("--no-motor")
plainDisplay = flagExists("--plain")

if options.mode == .join {
    if let host = args.first, !host.hasPrefix("--") {
        options.host = host
        args.removeFirst()
    }
} else if options.mode == .solo {
    if let first = args.first, !first.hasPrefix("--"), let part = Part(rawValue: first.lowercased()) {
        options.part = part
        args.removeFirst()
    }
}

if let unknown = args.first(where: { $0.hasPrefix("--") }) {
    fail("Unknown option \(unknown).\n" + usage(), code: 64)
}

// MARK: - Run

let piece = requirePiece(options.pieceID)
if !noMotor {
    motor = openMotor()
    motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()
}
if motor == nil && noMotor { motorPointer = nil }

switch options.mode {
case .conduct:
    let server = ConductorServer(port: options.port, expectedPlayers: options.players, pieceID: options.pieceID)
    server.start()
    plainLine("conducting on port \(options.port); waiting for \(options.players) player(s)")
    var lastError: String?
    while !stopRequested {
        let snap = server.snapshot()
        if let error = snap.error, error != lastError {
            lastError = error
            plainLine("listener error: \(error)")
        }
        drawScreen(title: piece.title, part: .strings, status: "waiting for players (\(snap.count)/\(options.players))", progress: 0, clock: 0, notes: "", roster: server.roster())
        if snap.start != nil { break }
        usleep(100_000)
    }
    guard let start = server.snapshot().start, !stopRequested else { leaveDisplay(); exit(1) }
    render(part: .strings, piece: piece, startClock: start, secondsLimit: options.secondsLimit, rosterProvider: { server.roster() })

case .join:
    let client = PlayerClient(host: options.host, port: options.port, requestedPart: options.part)
    client.connect()
    plainLine(options.host.isEmpty ? "looking for a conductor on this network" : "joining \(options.host):\(options.port)")
    while !stopRequested {
        let snap = client.snapshot()
        if snap.phase == .failed {
            leaveDisplay()
            fail(snap.error ?? "could not join", headline: "couldn't join the conductor.")
        }
        let status: String
        switch snap.phase {
        case .connecting: status = options.host.isEmpty ? "looking for conductor" : "connecting"
        case .syncing: status = "syncing clock"
        case .waiting: status = "waiting for other players"
        case .readyToPlay: status = "starting"
        case .failed: status = "failed"
        }
        drawScreen(title: piece.title, part: snap.part, status: status, progress: 0, clock: 0, notes: "", roster: [])
        if snap.phase == .readyToPlay, snap.start != nil { break }
        usleep(100_000)
    }
    let snap = client.snapshot()
    guard let start = snap.start, let part = snap.part, !stopRequested else { leaveDisplay(); exit(1) }
    let selectedPiece = requirePiece(snap.pieceID ?? defaultPieceID)
    render(part: part, piece: selectedPiece, startClock: start, secondsLimit: options.secondsLimit, rosterProvider: { [] })

case .solo:
    let part = options.part ?? .strings
    plainLine("solo \(part.rawValue)")
    render(part: part, piece: piece, startClock: monotonic() + 2, secondsLimit: options.secondsLimit, rosterProvider: { [] })
}

leaveDisplay()
if let motor, let actuatorClose { _ = actuatorClose(motor) }
print("trackpad-symphony: done (\(actuationCount) actuations)")
