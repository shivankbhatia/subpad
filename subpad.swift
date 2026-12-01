// subpad
//
// Feel your Mac's audio through its trackpad. subpad taps system audio (macOS 14.2+), follows one frequency
// band, tracks its loudness, kicks and pitch, and maps them onto the Force Touch trackpad's haptic motor.
//
//   subpad                       the control panel (arrows to adjust, q to quit)
//   subpad --file song.mp3       play a file and feel it (no system tap needed)
//   subpad --sweep               motor test: a rising tone, 100 Hz to 4 kHz
//   options                        --band --mode --gain --sensitivity --dark --plain
//
// Signal chain: system tap → mono → 2× high-pass + 2× low-pass (the band) → fast/slow envelopes (kicks)
// + autocorrelation (pitch) → a mapper (translate / direct / hybrid) → motor tones, every few ms.
//
// The haptic driver (MultitouchSupport, a private macOS framework) and the terminal renderer come from
// nospeaker by Cody Collier (MIT): https://github.com/os6/nospeaker
//
// Private API: MultitouchSupport is undocumented and may change with any macOS update. The motor is kept to
// 100-4000 Hz, 85% of the driver's maximum, and a long-run heat budget (see Motor safety).

import AVFoundation
import CoreAudio
import Darwin
import IOKit
import Foundation

// MARK: - Run state, clock

var stopRequested = false

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
let t0 = mach_absolute_time()
func now() -> Double { Double(mach_absolute_time() - t0) / ticksPerSecond }
/// Waits for a moment on the clock: sleeps, and spins only for the last ~1.5 ms (keeps timing tight
/// without pinning a CPU core).
func waitUntil(_ t: UInt64) {
    let margin = UInt64(0.0015 * ticksPerSecond)
    while !stopRequested {
        let n = mach_absolute_time()
        if n >= t { return }
        if t - n > margin { usleep(useconds_t(Double(t - n - margin) / ticksPerSecond * 1e6)) }
    }
}

/// Stops with a plain explanation: a headline, then what happened and what to do, indented.
func fail(_ message: String, headline: String = "subpad can't run on this Mac.", code: Int32 = 1) -> Never {
    restoreTerminal()
    let body = message.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    FileHandle.standardError.write(("\n  " + headline + "\n\n" + body + "\n\n").data(using: .utf8)!)
    exit(code)
}
/// A mistake in how it was run: says what's wrong and points at --help.
func usageError(_ message: String) -> Never {
    fail(message + "\nSee subpad --help for the options.", headline: "subpad didn't understand that.", code: 64)
}

// MARK: - The haptic motor (MultitouchSupport, resolved at run time)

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

var deviceCount = 0
var motorDeviceID: UInt64 = 0
var motorBuiltIn = false
var deviceList: CFArray?

/// The Mac's model identifier, like "MacBookPro18,3" or "Mac14,3".
func macModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("hw.model", &buf, &size, nil, 0)
    return String(cString: buf)
}
let isLaptop = macModel().hasPrefix("MacBook") || IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery")) != 0

/// Explains, in plain words, why there's no trackpad to play, and what would fix it.
func noTrackpad(_ found: Bool) -> Never {
    let message: String
    if !found && !isLaptop {
        message = """
        This Mac doesn't have a built-in trackpad, and no trackpad is connected.
        Connect a Magic Trackpad (2 or newer, the ones with Force Touch) and run it again.
        """
    } else if !found {
        message = "No trackpad was found. Make sure the trackpad is on and connected, then run it again."
    } else {
        message = """
        Found a trackpad, but it doesn't have a haptic motor (Force Touch), so it can't make sound.
        It needs a MacBook from 2015 or later, or a Magic Trackpad 2 or newer.
        """
    }
    fail(message)
}

func openMotor() -> CFTypeRef {
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil else {
        fail("This version of macOS doesn't have the trackpad functions this needs. It was made for macOS 12 to 27.")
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
    deviceCount = ids.count
    for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
            motorDeviceID = d.id
            motorBuiltIn = d.builtIn
            return ref
        }
    }
    noTrackpad(true)
}

var motor: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?
var lastMotorHz = 0.0
var lastPlayAt = -9.0

// MARK: - Motor safety
// Every vibration goes through play(), so the limits live there and nothing upstream (keys, CLI, mappers,
// a NaN from the analyser) can get past them. Apple publishes no spec for the actuator; these keep it inside
// the range macOS's own clicks and nospeaker use, and stop it running hot for long stretches.
let motorMinHz = 100.0, motorMaxHz = 4000.0   // the motor's working range
let motorMaxTones = 6                         // tones per actuation
let motorMinMS = 2.0, motorMaxMS = 25.0       // length of one actuation
let motorMaxLevel: Float = 0.85               // ceiling on any single actuation (the driver's own max is 1)
let motorAvgBudget = 0.35                     // long-run average level allowed (heat)
let motorLoadTau = 3.0                        // seconds that average looks back
var motorLoad = 0.0, motorLoadAt = 0.0
var motorLimit = 1.0                          // < 1 while the heat limiter is backing off

/// Plays tones (Hz, relative strength) together for `ms` at overall `level` (0…1), inside the limits above.
/// Strengths are scaled to add up to 1: past that is louder, but the driver starts stalling on long runs.
func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    guard let motorPointer, ms.isFinite, level.isFinite else { return }
    let safe = Array(tones.filter { $0.hz.isFinite && $0.amp.isFinite && $0.amp > 0 }
        .map { (hz: min(motorMaxHz, max(motorMinHz, $0.hz)), amp: $0.amp) }
        .sorted { $0.amp > $1.amp }.prefix(motorMaxTones))
    guard !safe.isEmpty else { return }
    let dur = min(motorMaxMS, max(motorMinMS, ms))

    // Heat: a running time-average of the level actually played. Above budget, scale everything down
    // until the average settles back at the budget.
    let t = now()
    motorLoad *= exp(-max(0, t - motorLoadAt) / motorLoadTau)
    motorLoadAt = t
    motorLimit = min(1, motorAvgBudget / max(motorLoad, 1e-6))
    let lv = Double(min(motorMaxLevel, max(0, level))) * motorLimit
    motorLoad += lv * (1 - exp(-dur / 1000 / motorLoadTau))

    let sum = max(safe.reduce(0) { $0 + $1.amp }, 0.0001)
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": dur],
        "Tones": safe.map { ["Type": "Sine", "Amplitude": $0.amp / sum, "DurationMS": dur, "DelayMS": 0.0, "FrequencykHz": $0.hz / 1000] },
    ]
    guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
    _ = actuationPlay!(act, motorPointer, 0, Float(lv), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
    lastMotorHz = safe[0].hz
    lastPlayAt = t
}

/// Motor test: a rising tone, 100 Hz to 4 kHz.
func sweep(seconds: Double = 5) {
    let start = mach_absolute_time()
    var t = 0.0
    while t < seconds && !stopRequested {
        let f = 100 * pow(40, t / seconds)
        let seg = max(1, (0.02 * f).rounded()) / f
        play([(f, 1)], ms: seg * 1000, level: 1)
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

// MARK: - System volume

/// The default output volume, 0...1. Returns nil if CoreAudio can't report it.
func outputVolume() -> Float32? {
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr else { return nil }

    var muted: UInt32 = 0
    size = 4
    addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                      mScope: kAudioDevicePropertyScopeOutput,
                                      mElement: kAudioObjectPropertyElementMain)
    if AudioObjectHasProperty(device, &addr),
       AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr,
       muted != 0 {
        return 0
    }

    for element in [kAudioObjectPropertyElementMain, 1] {
        var volume: Float32 = 1
        size = 4
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                          mScope: kAudioDevicePropertyScopeOutput,
                                          mElement: element)
        if AudioObjectHasProperty(device, &addr),
           AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &volume) == noErr {
            return min(1, max(0, volume))
        }
    }
    return nil
}

// MARK: - Bass engine (system audio → trackpad)

func makeLock() -> UnsafeMutablePointer<os_unfair_lock> {
    let p = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
    p.initialize(to: os_unfair_lock())
    return p
}

// ---- config: the only state the keys/CLI touch ----
struct BassBand: Equatable { var name: String; var lo: Double; var hi: Double }
let bassBands: [BassBand] = [
    .init(name: "sub", lo: 30, hi: 80), .init(name: "low", lo: 60, hi: 150),
    .init(name: "mid", lo: 150, hi: 400), .init(name: "high", lo: 400, hi: 1000),
    .init(name: "full", lo: 30, hi: 1000),
]
enum MapMode: String { case auto, translate, direct, hybrid, kick }
struct BassConfig {
    var enabled = true
    var band = bassBands[2]
    var mode = MapMode.auto
    var gain = 0.5          // scales motor level (play() still clamps to 1)
    var sensitivity = 0.10  // higher = more kicks detected
}
let bassCfgLock = makeLock()
var bassConfig = BassConfig()
var bassGen = 0             // bumps on band change so the analyzer rebuilds its filters
func bass(_ f: (inout BassConfig) -> Void) {
    os_unfair_lock_lock(bassCfgLock); defer { os_unfair_lock_unlock(bassCfgLock) }
    let old = bassConfig.band
    f(&bassConfig)
    if bassConfig.band != old { bassGen += 1 }
}
func bassSnapshot() -> (cfg: BassConfig, gen: Int) {
    os_unfair_lock_lock(bassCfgLock); defer { os_unfair_lock_unlock(bassCfgLock) }
    return (bassConfig, bassGen)
}

// ---- interfaces ----
protocol AudioSource: AnyObject {
    /// Delivers mono float buffers and the sample rate. Returns false if it can't start.
    func start(_ onBuffer: @escaping (UnsafeBufferPointer<Float>, Double) -> Void) -> Bool
    func stop()
    var finished: Bool { get }
}
struct BassFrame {
    var active = false; var level: Float = 0; var kickAt = -9.0; var kickAmp = 1.0; var f0 = 0.0; var share = 0.0
    var kickLearned = 0     // clean kicks folded into the kick shape so far
    var beatPeriod = 0.0    // seconds between kicks once the beat grid has locked, else 0
}
struct MotorOut { var tones: [(hz: Double, amp: Double)] = []; var step = 0.005 }
protocol MotorMapper { func map(_ f: BassFrame, _ t: Double) -> MotorOut }

// ---- analysis: band-pass, envelope, onsets, f0 ----
struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0, z1 = 0.0, z2 = 0.0
    static func make(high: Bool, _ fc: Double, _ fs: Double, q: Double = 0.7071) -> Biquad {
        let w = 2 * Double.pi * fc / fs, c = cos(w), al = sin(w) / (2 * q), a0 = 1 + al
        var q = Biquad()
        if high { q.b0 = (1 + c) / 2 / a0; q.b1 = -(1 + c) / a0; q.b2 = (1 + c) / 2 / a0 }
        else { q.b0 = (1 - c) / 2 / a0; q.b1 = (1 - c) / a0; q.b2 = (1 - c) / 2 / a0 }
        q.a1 = -2 * c / a0; q.a2 = (1 - al) / a0
        return q
    }
    /// Band-pass, 0 dB at `fc`.
    static func bandpass(_ fc: Double, _ fs: Double, q: Double) -> Biquad {
        let w = 2 * Double.pi * fc / fs, al = sin(w) / (2 * q), a0 = 1 + al
        var f = Biquad()
        f.b0 = al / a0; f.b1 = 0; f.b2 = -al / a0
        f.a1 = -2 * cos(w) / a0; f.a2 = (1 - al) / a0
        return f
    }
    mutating func run(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// 8th-order Butterworth as four biquads (48 dB/octave each side), so neighbouring bands barely leak in.
let butterworth8Q = [0.5098, 0.6013, 0.9000, 2.5629]
/// How much of the whole mix (envelope ratio) must sit in the band. Below `bandMinShare` the band counts as
/// silent; from `bandFullShare` up it drives the motor at full strength. Leakage alone stays under the floor.
let bandMinShare = 0.04, bandFullShare = 0.25

// ---- kick detection: a learned kick shape + beat grid, matched in the mix ----
/// Kicks are found by their shape, not just by getting louder. A bank of band-pass filters (10 bands from
/// 40 to 300 Hz, plus a "click" band around 3.5 kHz for the beater) tracks how fast each band's level rises
/// (positive flux, in log units, over ~20 ms). Sustained bass adds almost no flux; a kick lifts the low bands
/// together and, on most kicks, clicks at the top, which a bass note doesn't.
///
/// 1. Shape: the detector starts from a generic kick (weight around 50–110 Hz) and folds every clean hit
///    (one that jumps out of a quiet background: a kick as close to isolated as the song gets) into a template
///    of the low bands, plus how much this song's kick clicks. Then it matches that shape when bass and other
///    instruments play over it. If the song's kicks click, a hit must click too, which rejects bass notes.
/// 2. Beat grid: from strong hits it learns the kick interval. Within ±35 ms of the next expected kick the
///    threshold halves (masked kicks still land); elsewhere it rises 30%. The grid expires after 4 beats with
///    no strong hit, so it can't keep itself alive on bass notes once the kick stops.
///
/// Detection doesn't depend on the selected band. "r" (or 3 s of silence, likely a new song) relearns.
/// Tuned on synthetic mixes (kick alone, kick under a loud bassline, bass + hats with no kick).
let kickLowBands = 10
let kickClickHz = 3500.0
var kickResetRequested = false      // set by the "r" key; the audio thread clears it

final class KickDetector {
    private(set) var sampleRate = 0.0
    private(set) var learned = 0
    private(set) var beatPeriod = 0.0               // seconds between kicks, 0 while there's no grid
    private var filters: [Biquad] = []
    private var env: [Double] = []
    private var hist: [[Double]] = []               // log levels for the last few hops (oldest first)
    private var template: [Double] = []             // low bands only, unit length
    private var clickRatio = 0.5                    // this song's click flux / mean low flux, on clean hits
    private var hop = 256, count = 0, hopSeconds = 0.005
    private var aAtt = 0.0, aRel = 0.0
    private var mean = 0.0, variance = 0.0
    private var prev = (s: 0.0, base: 0.0, shape: 0.0, rise: 0.0, click: 0.0)
    private var prev2S = 0.0
    private var prevLow: [Double] = []
    private var lastKick = -9.0
    private var strongHits: [Double] = []           // times of recent strong hits, for the grid
    private var lastStrong = -9.0, beatAnchor = -9.0
    private var silentHops = 0

    static let floorLevel = 1e-3    // log floor (-60 dBFS): rising out of silence doesn't look infinite
    static let fluxCap = 3.0

    static func center(_ i: Int) -> Double { 40 * pow(300.0 / 40, Double(i) / Double(kickLowBands - 1)) }
    static func normalized(_ v: [Double]) -> [Double] {
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return n > 1e-12 ? v.map { $0 / n } : v
    }
    /// The starting shape: the body of most kicks, around 50–110 Hz.
    static func prior() -> [Double] {
        normalized((0..<kickLowBands).map { i -> Double in let d = log2(center(i) / 70) / 0.7; return exp(-0.5 * d * d) })
    }

    func configure(_ rate: Double) {
        sampleRate = rate
        filters = (0..<kickLowBands).map { Biquad.bandpass(KickDetector.center($0), rate, q: 2.5) }
            + [Biquad.bandpass(min(kickClickHz, rate * 0.4), rate, q: 0.8)]
        let n = filters.count
        env = [Double](repeating: 0, count: n)
        hist = [[Double]](repeating: [Double](repeating: log(KickDetector.floorLevel), count: n), count: 4)
        prevLow = [Double](repeating: 0, count: kickLowBands)
        if template.count != kickLowBands { relearn() }
        hop = max(64, Int(rate * 0.005))                  // a decision every ~5 ms
        hopSeconds = Double(hop) / rate
        aAtt = 1 - exp(-1 / (0.002 * rate)); aRel = 1 - exp(-1 / (0.040 * rate))
        count = 0
    }

    private func relearn() {
        template = KickDetector.prior(); clickRatio = 0.5; learned = 0
        strongHits = []; beatPeriod = 0; lastStrong = -9
    }

    /// One sample of the full mix, at time `t`. Returns the kick's time when one is confirmed
    /// (one hop, ~5 ms, after its peak).
    func feed(_ x: Double, sensitivity: Double, at t: Double) -> Double? {
        for k in filters.indices {
            let y = abs(filters[k].run(x))
            env[k] += (y > env[k] ? aAtt : aRel) * (y - env[k])
        }
        count += 1
        guard count >= hop else { return nil }
        count = 0
        return decide(sensitivity, t)
    }

    private func decide(_ sens: Double, _ t: Double) -> Double? {
        if kickResetRequested { kickResetRequested = false; relearn() }
        let n = env.count
        let level = env.map { log($0 + KickDetector.floorLevel) }
        let old = hist[0]                                  // ~20 ms ago
        hist.removeFirst(); hist.append(level)
        var low = [Double](repeating: 0, count: kickLowBands)
        for k in 0..<kickLowBands { low[k] = min(KickDetector.fluxCap, max(0, level[k] - old[k])) }
        let click = min(KickDetector.fluxCap, max(0, level[n - 1] - old[n - 1]))

        // Score: the rise along the learned kick shape, plus the click as much as this song's kick clicks.
        var dot = 0.0, norm = 0.0
        for k in 0..<kickLowBands { dot += low[k] * template[k]; norm += low[k] * low[k] }
        let s = dot + 2 * clickRatio * click
        let shape = norm > 1e-12 ? dot / sqrt(norm) : 0    // cosine: how kick-shaped the low rise is
        let rise = low.reduce(0, +) / Double(kickLowBands) // 1.0 ≈ +8.7 dB in 20 ms: out of a quiet background

        // Adaptive threshold: running mean + k·std over ~1.5 s. Higher sensitivity → lower k.
        let a = hopSeconds / 1.5
        let sd = sqrt(max(variance, 1e-9))
        let clipped = min(s, mean + 4 * sd)                // big kicks don't drag the baseline up
        mean += a * (clipped - mean)
        variance += a * ((clipped - mean) * (clipped - mean) - variance)
        let base = mean + max(0.8, 3.0 - sens) * sd + 0.3
        var threshold = base
        var needClick = learned >= 4 && clickRatio > 0.25  // this song's kicks click: so must a hit

        // Beat grid, judged at the candidate (the previous hop).
        let tc = t - hopSeconds
        if beatPeriod > 0, tc - lastStrong > 4 * beatPeriod { beatPeriod = 0 }
        if beatPeriod > 0 {
            let phase = (tc - beatAnchor) / beatPeriod
            if abs(phase - phase.rounded()) * beatPeriod < 0.035 { threshold *= 0.5; needClick = false }
            else { threshold *= 1.3 }
        }

        // New song? 3 s of near-silence in the low bands → learn again.
        if level.prefix(kickLowBands).allSatisfy({ $0 < log(2e-3) }) {
            silentHops += 1
            if silentHops == Int(3.0 / hopSeconds) { relearn() }
        } else { silentHops = 0 }

        // Peak-pick the previous hop: over threshold, a local maximum, kick-shaped, clicking if it should.
        var kickAt: Double?
        if prev.s > threshold, prev.s >= s, prev.s > prev2S, prev.shape >= 0.5,
           !needClick || prev.click >= 0.3, tc - lastKick > 0.09 {
            kickAt = tc
            lastKick = tc
            if prev.s > 1.5 * threshold, prev.rise > 1.0 { learn(prevLow, click: prev.click) }  // clean hit
            if prev.s > 0.8 * prev.base, prev.shape >= 0.6 { strongHit(tc) }               // feeds the grid
        }
        prev2S = prev.s
        prev = (s, base, shape, rise, click)
        prevLow = low
        return kickAt
    }

    /// Fold one clean hit into the template and the click ratio.
    private func learn(_ low: [Double], click: Double) {
        let w = learned == 0 ? 0.35 : 0.15                // the first clean hit counts more
        template = KickDetector.normalized(zip(template, KickDetector.normalized(low)).map { (1 - w) * $0 + w * $1 })
        let meanLow = low.reduce(0, +) / Double(kickLowBands)
        clickRatio = (1 - w) * clickRatio + w * min(2, click / max(meanLow, 1e-6))
        learned += 1
    }

    /// A strong hit: update the beat grid from the spacing of recent strong hits (0.25–1.5 s apart).
    private func strongHit(_ t: Double) {
        lastStrong = t
        strongHits.append(t)
        if strongHits.count > 9 { strongHits.removeFirst() }
        var gaps: [Double] = []
        for i in 1..<max(1, strongHits.count) {
            let g = strongHits[i] - strongHits[i - 1]
            if g > 0.25 && g < 1.5 { gaps.append(g) }
        }
        guard gaps.count >= 4 else { return }
        let m = gaps.sorted()[gaps.count / 2]
        let steady = Double(gaps.filter { abs($0 - m) < 0.08 * m }.count) / Double(gaps.count)
        if steady >= 0.6 { beatPeriod = m; beatAnchor = t } else { beatPeriod = 0 }
    }
}

final class BandAnalyzer {
    private let lock = makeLock()
    private var out = BassFrame()
    private var gen = -1, lastRate = 0.0
    private var hp: [Biquad] = [], lp: [Biquad] = []
    private var fast = 0.0, slow = 0.0, peak = 0.0, prevFast = 0.0
    private var fullFast = 0.0, fullSlow = 0.0      // envelopes of the whole mix, for the band share
    private var lastKick = -9.0
    private let kick = KickDetector()
    private var decim = 1, decimCount = 0, anaRate = 1000.0
    private var ring: [Double] = [], lin: [Double] = [], rs: [Double] = []
    private var ringPos = 0, minLag = 2, maxLag = 8, sinceF0 = 0, f0 = 0.0

    func latest() -> BassFrame {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return out
    }

    private func configure(_ b: BassBand, _ rate: Double) {
        let hi = min(b.hi, rate * 0.45)
        hp = butterworth8Q.map { Biquad.make(high: true, b.lo, rate, q: $0) }
        lp = butterworth8Q.map { Biquad.make(high: false, hi, rate, q: $0) }
        decim = max(1, Int(rate / (8 * b.hi)))
        anaRate = rate / Double(decim); decimCount = 0
        minLag = max(2, Int(anaRate / b.hi))
        maxLag = max(minLag + 3, Int(anaRate / b.lo) + 1)
        let win = max(16, Int(max(0.05, 2.5 / b.lo) * anaRate), 2 * maxLag + 8)
        ring = [Double](repeating: 0, count: win); lin = ring; ringPos = 0
        rs = [Double](repeating: 0, count: maxLag + 2)
        fast = 0; slow = 0; peak = 0; prevFast = 0; f0 = 0; sinceF0 = 0; fullFast = 0; fullSlow = 0
    }

    private func estimateF0() {
        let n = ring.count
        for k in 0..<n { lin[k] = ring[(ringPos + k) % n] }
        var best = 0.0
        for lag in minLag...maxLag {
            var s = 0.0, ea = 0.0, eb = 0.0
            for k in 0..<(n - lag) { s += lin[k] * lin[k + lag]; ea += lin[k] * lin[k]; eb += lin[k + lag] * lin[k + lag] }
            let r = s / max(sqrt(ea * eb), 1e-12)
            rs[lag] = r; best = max(best, r)
        }
        guard best > 0.5 else { f0 = 0; return }
        var pick = 0
        for lag in minLag...maxLag where rs[lag] >= 0.85 * best && rs[lag] >= rs[lag - 1] && rs[lag] >= rs[lag + 1] { pick = lag; break }
        f0 = pick > 0 ? anaRate / Double(pick) : 0
    }

    func process(_ x: UnsafeBufferPointer<Float>, rate: Double) {
        let (c, g) = bassSnapshot()
        if g != gen || rate != lastRate { configure(c.band, rate); gen = g; lastRate = rate }
        if rate != kick.sampleRate { kick.configure(rate) }   // not on band changes: the learned kick stays
        let aF = 1 - exp(-1 / (0.004 * rate)), aS = 1 - exp(-1 / (0.150 * rate)), dP = exp(-1 / (3.0 * rate))
        let tb = now()
        for i in 0..<x.count {
            let raw = Double(x[i])
            var s = raw
            for k in hp.indices { s = hp[k].run(s) }
            for k in lp.indices { s = lp[k].run(s) }
            fast += aF * (abs(s) - fast); slow += aS * (abs(s) - slow)
            fullFast += aF * (abs(raw) - fullFast); fullSlow += aS * (abs(raw) - fullSlow)
            peak = max(peak * dP, fast)
            decimCount += 1
            if decimCount >= decim { decimCount = 0; ring[ringPos] = s; ringPos = (ringPos + 1) % ring.count; sinceF0 += 1 }
            let ti = tb + Double(i) / rate
            if let k = kick.feed(raw, sensitivity: c.sensitivity, at: ti) { lastKick = k }
            prevFast = fast
        }
        let share = min(1, slow / max(fullSlow, 1e-6))
        let active = peak > 3e-4 && share >= bandMinShare
        if sinceF0 >= Int(0.02 * anaRate) { sinceF0 = 0; if active { estimateF0() } else { f0 = 0 } }
        // Shape within the band (fast vs its recent peak), then weight by how much of the mix the band holds,
        // so a quiet band feels quiet instead of being normalised up to full strength.
        let weight = min(1, share / bandFullShare)
        let level = Float(pow(min(1, fast / max(peak, 1e-4)), 0.6) * weight)
        os_unfair_lock_lock(lock)
        out = BassFrame(active: active, level: level, kickAt: lastKick, kickAmp: 1.0, f0: f0, share: share, kickLearned: kick.learned, beatPeriod: kick.beatPeriod)
        os_unfair_lock_unlock(lock)
    }
}

// ---- mappers: analysis frame → motor tones ----
/// Fill after measuring your trackpad (Hz ranges where the glass resonates badly).
let bassDeadSpots: [ClosedRange<Double>] = []
func avoidDead(_ hz: Double) -> Double {
    for r in bassDeadSpots where r.contains(hz) { return r.upperBound + 1 }
    return hz
}
/// A felt kick: a fast pitch dive.
func kickTones(age: Double, amp: Double) -> [(hz: Double, amp: Double)] {
    guard age >= 0, age < 0.14 else { return [] }
    return [(150 + 850 * exp(-age / 0.018), amp * 1.17 * exp(-age / 0.05))]
}

/// Sub-100 Hz content: the motor can't make it, so play a kick thump plus harmonics of the bass pitch
/// in the motor's loud range (the ear hears the missing fundamental).
struct TranslateMapper: MotorMapper {
    func map(_ f: BassFrame, _ t: Double) -> MotorOut {
        var o = MotorOut()
        if f.f0 > 0 {
            var carrier = f.f0
            while carrier < 80 { carrier *= 2 }
            while carrier > 300 { carrier /= 2 }
            o.step = 1 / carrier
            let env = Double(f.level) * 0.45
            for (target, w) in [(880.0, 0.6), (1320.0, 0.4)] {
                o.tones.append((avoidDead(max(1, (target / carrier).rounded()) * carrier), env * w))
            }
        }
        let k = kickTones(age: t - f.kickAt, amp: f.kickAmp)
        if !k.isEmpty { o.tones += k; o.step = min(o.step, 0.006) }
        return o
    }
}
/// Band already inside the motor's range: play the detected pitch (and its octave) as-is.
struct DirectMapper: MotorMapper {
    func map(_ f: BassFrame, _ t: Double) -> MotorOut {
        var o = MotorOut()
        guard f.f0 >= 90, f.f0 <= 4000 else { return o }
        let hz = avoidDead(f.f0), lv = Double(f.level)
        o.tones = [(hz, lv)]
        if hz * 2 <= 4000 { o.tones.append((hz * 2, lv * 0.4)) }
        o.step = max(1, (0.02 * hz).rounded()) / hz
        return o
    }
}
/// Kick mode's thump: one fixed low tone, like a Force Touch press. No pitch dive (its high start is what
/// you hear as a tick), and each actuation is exactly one cycle, so restarts land on zero crossings and add
/// no buzz. Every kick feels the same.
let kickThumpHz = 150.0         // the motor's floor is 100; ~150 is felt more than heard
let kickThumpDecay = 0.025      // seconds for the thump to fall to ~37%
let kickThumpLength = 0.08      // then it stops

/// Kicks only: a fixed-frequency thump on each hit, nothing in between.
struct KickMapper: MotorMapper {
    func map(_ f: BassFrame, _ t: Double) -> MotorOut {
        var o = MotorOut()
        let age = t - f.kickAt
        guard age >= 0, age < kickThumpLength else { return o }
        o.tones = [(kickThumpHz, f.kickAmp * 1.17 * exp(-age / kickThumpDecay))]
        o.step = 1 / kickThumpHz
        return o
    }
}
struct HybridMapper: MotorMapper {
    func map(_ f: BassFrame, _ t: Double) -> MotorOut {
        let a = TranslateMapper().map(f, t), b = DirectMapper().map(f, t)
        var o = MotorOut()
        o.tones = a.tones.map { (hz: $0.hz, amp: $0.amp * 0.6) } + b.tones.map { (hz: $0.hz, amp: $0.amp * 0.6) }
        o.step = b.tones.isEmpty ? a.step : min(a.step, b.step)
        return o
    }
}

// ---- sources ----
@available(macOS 14.2, *)
final class SystemTapSource: AudioSource {
    var finished: Bool { false }
    private var tap = AudioObjectID(kAudioObjectUnknown), agg = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var running = false
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 32768)

    private func defaultOutputUID() -> String? {
        var dev = AudioDeviceID(0), sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &dev) == noErr else { return nil }
        var uid: Unmanaged<CFString>?
        sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &sz, &uid) == noErr, let u = uid else { return nil }
        return u.takeRetainedValue() as String
    }

    func start(_ onBuffer: @escaping (UnsafeBufferPointer<Float>, Double) -> Void) -> Bool {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.name = "subpad"
        desc.muteBehavior = .unmuted      // speakers keep playing
        desc.isPrivate = true
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr, let outUID = defaultOutputUID() else { stop(); return false }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "subpad-tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else { stop(); return false }
        var asbd = AudioStreamBasicDescription(), sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(tap, &a, 0, nil, &sz, &asbd) == noErr else { stop(); return false }
        let rate = asbd.mSampleRate, ch = max(1, Int(asbd.mChannelsPerFrame))
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let scratch = self.scratch
        let err = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            var n = 0
            if nonInterleaved {
                guard let first = abl.first else { return }
                n = min(Int(first.mDataByteSize) / 4, 32768)
                for i in 0..<n {
                    var s: Float = 0
                    for b in abl { s += b.mData!.assumingMemoryBound(to: Float.self)[i] }
                    scratch[i] = s / Float(abl.count)
                }
            } else {
                guard let b = abl.first, let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
                n = min(Int(b.mDataByteSize) / 4 / ch, 32768)
                for i in 0..<n {
                    var s: Float = 0
                    for c in 0..<ch { s += p[i * ch + c] }
                    scratch[i] = s / Float(ch)
                }
            }
            onBuffer(UnsafeBufferPointer(start: scratch, count: n), rate)
        }
        guard err == noErr, AudioDeviceStart(agg, proc) == noErr else { stop(); return false }
        running = true
        return true
    }

    func stop() {
        if running { AudioDeviceStop(agg, proc); running = false }
        if let p = proc, agg != kAudioObjectUnknown { AudioDeviceDestroyIOProcID(agg, p); proc = nil }
        if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg); agg = AudioObjectID(kAudioObjectUnknown) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
    }
}

/// Test source: plays a file with afplay (through the speakers) and feeds the same audio to the analyzer.
final class FileSource: AudioSource {
    let path: String
    private var player: Process?
    private var stopFlag = false
    private let finishLock = makeLock()
    private var isFinished = false
    init(path: String) { self.path = path }

    var finished: Bool {
        os_unfair_lock_lock(finishLock); defer { os_unfair_lock_unlock(finishLock) }
        return isFinished
    }

    func start(_ onBuffer: @escaping (UnsafeBufferPointer<Float>, Double) -> Void) -> Bool {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: buf)) != nil, let chd = buf.floatChannelData else { return false }
        let n = Int(buf.frameLength), ch = Int(buf.format.channelCount), rate = buf.format.sampleRate
        let mono: [Float] = (0..<n).map { i in var s: Float = 0; for c in 0..<ch { s += chd[c][i] }; return s / Float(ch) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = [path]
        try? p.run(); player = p
        let t = Thread { [weak self] in
            var i = 0
            let start = mach_absolute_time()
            while i < n, !(self?.stopFlag ?? true) {
                let m = min(480, n - i)
                mono[i..<(i + m)].withUnsafeBufferPointer { onBuffer($0, rate) }
                i += m
                waitUntil(start + UInt64(Double(i) / rate * ticksPerSecond))
            }
            guard let self else { return }
            os_unfair_lock_lock(self.finishLock)
            self.isFinished = true
            os_unfair_lock_unlock(self.finishLock)
        }
        t.start()
        return true
    }
    func stop() { stopFlag = true; player?.terminate() }
}

// ---- engine ----
var bassQuit = false
var bassEngineRef: BassEngine?
var bassGainOffset = 0.0
var bassVolume: Float32?     // the system volume the engine last saw, for the panel

final class BassEngine {
    let source: AudioSource
    let analyzer = BandAnalyzer()
    let mappers: [MapMode: MotorMapper] = [.translate: TranslateMapper(), .direct: DirectMapper(), .hybrid: HybridMapper(), .kick: KickMapper()]
    init(source: AudioSource) { self.source = source }

    let spectrum = SpectrumTap()
    func start() -> Bool {
        let a = analyzer, sp = spectrum
        return source.start { buf, rate in a.process(buf, rate: rate); sp.push(buf, rate: rate) }
    }
    func stop() { source.stop() }

    static func resolve(_ c: BassConfig) -> MapMode {
        if c.mode != .auto { return c.mode }
        return c.band.hi <= 120 ? .translate : c.band.lo >= 150 ? .direct : .hybrid
    }

    /// Fixed step: poll keys, follow the volume, map the latest frame to tones, play(), waitUntil().
    func run(hud: Bool) {
        let start = mach_absolute_time()
        var t = 0.0, lastHUD = 0.0
        while !bassQuit && !source.finished {
            pollBassKeys()
            let volume = outputVolume()
            bassVolume = volume
            if let volume {
                // Muted or at zero: gain 0, nothing plays. Otherwise follow the volume, plus the key offset.
                let gain = volume <= 0.001 ? 0 : min(0.5, max(0.1, gainFromOutputVolume(volume) + bassGainOffset))
                if abs(bassSnapshot().cfg.gain - gain) > 0.01 {
                    bass { $0.gain = gain }
                }
            }
            let c = bassSnapshot().cfg, f = analyzer.latest(), tNow = now()
            var step = 0.005
            let mode = BassEngine.resolve(c)
            if c.enabled, c.gain > 0, f.active || mode == .kick, let m = mappers[mode] {
                let o = m.map(f, tNow)
                let use = Array(o.tones.sorted { $0.amp > $1.amp }.prefix(6))
                let total = use.reduce(0) { $0 + $1.amp }
                if total > 0.01 { play(use, ms: o.step * 1000, level: Float(min(1, total * c.gain))); step = o.step }
            }
            if hud, tNow - lastHUD > 0.1 { bassHUD(c, f); lastHUD = tNow }
            t += step
            let target = start + UInt64(t * ticksPerSecond)
            if mach_absolute_time() > target + UInt64(0.05 * ticksPerSecond) {   // fell behind: resync
                t = Double(mach_absolute_time() - start) / ticksPerSecond
            } else { waitUntil(target) }
        }
    }
}

/// 0 when muted or at zero volume; otherwise 0.1…0.5 with the volume.
func gainFromOutputVolume(_ volume: Float32) -> Double {
    volume <= 0.001 ? 0 : min(0.5, max(0.1, 0.1 + Double(min(1, max(0, volume))) * 0.4))
}
/// True when the Mac is muted or at zero volume (gain is held at 0 then).
var bassMuted: Bool { (bassVolume ?? 1) <= 0.001 }

// MARK: - Controls (shared by the panel and --plain)

enum BassRow: Int, CaseIterable { case power, mode, band, gain, sensitivity }
var bassSelected = BassRow.power
/// The two modes: bass (auto picks translate / direct / hybrid from the band) and kick.
let bassModes: [MapMode] = [.auto, .kick]

/// b: bass. The mid band, with the mapping picked from the band.
func bassPreset() { bass { $0.mode = .auto; $0.band = bassBands[2] }; bassSelected = .mode }
/// k: kick. A fixed thump on each detected kick (on any band).
func kickPreset() { bass { $0.mode = .kick }; bassSelected = .mode }
var bassKeysOn = false

/// One step on a row: right/up is +1, left/down is -1.
func adjust(_ row: BassRow, _ dir: Int) {
    switch row {
    case .power:
        bass { $0.enabled.toggle() }
    case .band:
        bass { c in
            let k = bassBands.firstIndex(of: c.band) ?? (dir > 0 ? -1 : bassBands.count)   // custom: step onto the list
            c.band = bassBands[min(bassBands.count - 1, max(0, k + dir))]
        }
    case .mode:
        bass { c in
            let k = bassModes.firstIndex(of: c.mode) ?? 0
            c.mode = bassModes[(k + dir + bassModes.count) % bassModes.count]
        }
    case .gain:
        if bassMuted { return }        // gain is pinned to 0 while muted; don't build up a hidden offset
        bass { c in
            let old = c.gain
            c.gain = dir > 0 ? min(0.5, c.gain * 1.15) : max(0.1, c.gain / 1.15)
            bassGainOffset += c.gain - old
        }
    case .sensitivity:
        bass { c in c.sensitivity = dir > 0 ? min(2, max(0.1, c.sensitivity) * 1.15) : max(0, c.sensitivity / 1.15) }
    }
}

func moveSelection(_ d: Int) {
    bassSelected = BassRow(rawValue: min(BassRow.allCases.count - 1, max(0, bassSelected.rawValue + d)))!
}

// ---- mouse: click or drag on the spectrum to pick the band, click a control row to select it ----
var panelOriginX = 0, panelOriginY = 0   // where the 80×24 panel sits in the window (set by the panel thread)
var dragStartCol: Int?
var dragMoved = false

/// Sets a custom band, kept inside what subpad listens to (30 Hz–4 kHz) and at least a third of an octave wide.
func setBand(_ lo: Double, _ hi: Double) {
    var l = lo, h = max(hi, lo * 1.26)
    if l < listenLoHz { h *= listenLoHz / l; l = listenLoHz }   // slide inside, keeping the width
    if h > listenHiHz { l *= listenHiHz / h; h = listenHiHz }
    l = max(listenLoHz, l)
    bass { $0.band = BassBand(name: "custom", lo: l.rounded(), hi: h.rounded()) }
    bassSelected = .band
}

/// Drag across the graph: the band spans the drag. Click: the current band's width, centred where you clicked.
func handleMouse(btn: Int, x: Int, y: Int, press: Bool) {
    if btn & 64 != 0 { return }                                  // scroll wheel
    let cx = x - 1 - panelOriginX, cy = y - 1 - panelOriginY      // SGR coordinates are 1-based
    let col = min(specCol(listenHiHz), max(specCol(listenLoHz), cx - specX))
    let onGraph = cy >= specTop && cy <= labelsY && cx >= specX && cx < specX + specW
    let motion = btn & 32 != 0, left = btn & 3 == 0
    if press && !motion && left {
        if onGraph { dragStartCol = col; dragMoved = false }
        else if cy >= controlsTop, (cy - controlsTop) % rowStep == 0,
                let r = BassRow(rawValue: (cy - controlsTop) / rowStep) { bassSelected = r }
    } else if press && motion && left, let s = dragStartCol {
        if col != s { dragMoved = true; setBand(specHz(Double(min(s, col))), specHz(Double(max(s, col)))) }
    } else if !press, let s = dragStartCol {
        if !dragMoved {
            let band = bassSnapshot().cfg.band, half = sqrt(band.hi / band.lo), f = specHz(Double(s))
            setBand(f / half, f * half)
        }
        dragStartCol = nil
    }
}

/// True when a byte is waiting on stdin. (poll, not O_NONBLOCK: stdin and stdout usually share one tty, and
/// a non-blocking tty drops frames.)
func stdinReady() -> Bool {
    var p = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    return poll(&p, 1, 0) > 0 && (p.revents & Int16(POLLIN)) != 0
}

func pollBassKeys() {
    guard bassKeysOn, stdinReady() else { return }
    var b = [UInt8](repeating: 0, count: 256)
    let n = read(STDIN_FILENO, &b, 256)
    guard n > 0 else { return }
    func hot(_ r: BassRow, _ d: Int) { bassSelected = r; adjust(r, d) }
    var i = 0
    while i < n {
        if b[i] == 27, i + 2 < n, b[i + 1] == 91, b[i + 2] == 60 {   // mouse: ESC [ < btn ; x ; y (M press | m release)
            var j = i + 3, nums: [Int] = [], cur = 0
            while j < n, b[j] != 77, b[j] != 109 {
                if b[j] >= 48 && b[j] <= 57 { cur = cur * 10 + Int(b[j] - 48) } else if b[j] == 59 { nums.append(cur); cur = 0 }
                j += 1
            }
            if j < n, nums.count == 2 { handleMouse(btn: nums[0], x: nums[1], y: cur, press: b[j] == 77) }
            i = j + 1
            continue
        }
        if b[i] == 27 {
            if i + 2 < n, b[i + 1] == 91 || b[i + 1] == 79 {   // arrows: ESC [ A…D (or ESC O A…D)
                switch b[i + 2] {
                case 65: moveSelection(-1)
                case 66: moveSelection(1)
                case 67: adjust(bassSelected, 1)
                case 68: adjust(bassSelected, -1)
                default: break
                }
                i += 3
                continue
            }
            if n == 1 { bassQuit = true }   // a lone esc
            i += 1
            continue
        }
        switch Character(UnicodeScalar(b[i])) {
        case "q", "Q": bassQuit = true
        case "r": kickResetRequested = true      // forget the learned kick, learn again
        case " ": hot(.power, 1)
        case "b": bassPreset()
        case "k": kickPreset()
        case "]": hot(.band, 1)
        case "[": hot(.band, -1)
        case "m": hot(.mode, 1)
        case "+", "=": hot(.gain, 1)
        case "-", "_": hot(.gain, -1)
        case ".", ">": hot(.sensitivity, 1)
        case ",", "<": hot(.sensitivity, -1)
        default: break
        }
        i += 1
    }
}

/// --plain: one status line, rewritten in place.
func bassHUD(_ c: BassConfig, _ f: BassFrame) {
    let m = BassEngine.resolve(c)
    let meter = f.active ? asciiBar(Double(f.level), width: 12) : "[ silent   ]"
    let macVolume = bassVolume.map { " | vol \(Int(($0 * 100).rounded()))%" } ?? ""
    let line = " bass \(c.enabled ? "ON " : "OFF") | \(c.band.name) \(Int(c.band.lo))-\(Int(c.band.hi)) Hz | "
        + "\(c.mode == .kick ? "kick" : "bass auto>" + m.rawValue) | gain \(String(format: "%.2f", c.gain)) | "
        + "sens \(String(format: "%.2f", c.sensitivity))\(macVolume) | \(meter)"
    fputs("\r\u{1B}[K" + line, stdout); fflush(stdout)
}

// MARK: - Terminal

var savedTermios = termios()
var terminalTaken = false
/// Where the panel draws. While it runs, stdout and stderr point at /dev/null, because MultitouchSupport
/// prints its own debug lines ("Recognized family…") when the device opens.
var outFD = STDOUT_FILENO
var savedOut: Int32 = -1, savedErr: Int32 = -1
func silenceOthers() {
    fflush(stdout); fflush(stderr)
    savedOut = dup(STDOUT_FILENO); savedErr = dup(STDERR_FILENO)
    outFD = savedOut
    let null = open("/dev/null", O_WRONLY)
    dup2(null, STDOUT_FILENO); dup2(null, STDERR_FILENO); close(null)
}
func unsilence() {
    guard savedOut >= 0 else { return }
    fflush(stdout); fflush(stderr)
    dup2(savedOut, STDOUT_FILENO); dup2(savedErr, STDERR_FILENO)
    close(savedOut); close(savedErr)
    savedOut = -1; savedErr = -1; outFD = STDOUT_FILENO
}
func out(_ s: String) {
    let bytes = Array(s.utf8)
    let count = bytes.count
    bytes.withUnsafeBytes { buf in
        var off = 0
        while off < count {
            let n = write(outFD, buf.baseAddress! + off, count - off)
            if n <= 0 { break }
            off += n
        }
    }
}
func takeTerminal() {
    terminalTaken = true
    silenceOthers()
    tcgetattr(STDIN_FILENO, &savedTermios)
    var t = savedTermios
    t.c_lflag &= ~tcflag_t(ICANON | ECHO)
    tcsetattr(STDIN_FILENO, TCSANOW, &t)
    out("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h" + fillScreen())   // + mouse (click/drag, SGR)
}
func restoreTerminal() {
    guard terminalTaken else { return }
    terminalTaken = false
    out("\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?1000l\u{1B}[0m\u{1B}[2J\u{1B}[?25h\u{1B}[?1049l")
    unsilence()
    tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
}
/// Paints the whole terminal in the theme's background (not just the panel's 80×24 block), so the panel sits
/// centred on one page however big the window is.
func fillScreen() -> String {
    let size = terminalSize()
    let row = String(repeating: " ", count: size.w)
    var s = "\u{1B}[0m" + screenBackground + "\u{1B}[2J"
    for y in 0..<size.h { s += "\u{1B}[\(y + 1);1H" + row }
    return s
}

func terminalSize() -> (w: Int, h: Int) {
    var ws = winsize()
    if ioctl(outFD, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0 { return (Int(ws.ws_col), Int(ws.ws_row)) }
    return (80, 24)
}

struct Cell: Equatable { var ch: Character = " "; var fg: UInt8 = 250; var bg: UInt8 = 16; var bold = false }

/// Colours are chosen as xterm 256-colour indexes but sent as exact 24-bit RGB, so a terminal's own theme
/// (light themes remap the palette) can't change them: black stays black.
var rgbTable: [String] = (0..<256).map { n -> String in
    let v: (Int, Int, Int)
    if n < 16 {
        let base = [(0, 0, 0), (128, 0, 0), (0, 128, 0), (128, 128, 0), (0, 0, 128), (128, 0, 128), (0, 128, 128), (192, 192, 192),
                    (128, 128, 128), (255, 0, 0), (0, 255, 0), (255, 255, 0), (0, 0, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255)]
        v = base[n]
    } else if n >= 232 {
        let g = 8 + (n - 232) * 10
        v = (g, g, g)
    } else {
        let c = n - 16
        let f = { (x: Int) in x == 0 ? 0 : 55 + x * 40 }
        v = (f(c / 36), f((c / 6) % 6), f(c % 6))
    }
    return "\(v.0);\(v.1);\(v.2)"
}
var screenBackground = "\u{1B}[48;2;0;0;0m"
var lightTheme = false

/// Mono: black on off-white (default, as in nospeaker), or `--dark` for white on black. Greys run between the two.
func applyTheme(light: Bool) {
    lightTheme = light
    let paper = light ? (246, 245, 241) : (0, 0, 0)
    let ink = light ? (12, 12, 12) : (255, 255, 255)
    func str(_ c: (Int, Int, Int)) -> String { "\(c.0);\(c.1);\(c.2)" }
    func mix(_ u: Double) -> (Int, Int, Int) {
        (Int(Double(paper.0) + Double(ink.0 - paper.0) * u), Int(Double(paper.1) + Double(ink.1 - paper.1) * u),
         Int(Double(paper.2) + Double(ink.2 - paper.2) * u))
    }
    for n in 232...255 { rgbTable[n] = str(mix(0.05 + 0.95 * Double(n - 232) / 23)) }
    rgbTable[16] = str(paper)
    screenBackground = "\u{1B}[48;2;\(str(paper))m"
}

final class Canvas {
    let w: Int, h: Int
    var cells: [Cell]
    init(w: Int = 80, h: Int = 24) { self.w = w; self.h = h; cells = [Cell](repeating: Cell(), count: w * h) }
    func clear() { for i in cells.indices { cells[i] = Cell() } }
    func put(_ x: Int, _ y: Int, _ ch: Character, _ fg: UInt8, bg: UInt8 = 16, bold: Bool = false) {
        guard x >= 0, y >= 0, x < w, y < h else { return }
        cells[y * w + x] = Cell(ch: ch, fg: fg, bg: bg, bold: bold)
    }
    func text(_ x: Int, _ y: Int, _ s: String, _ fg: UInt8, bg: UInt8 = 16, bold: Bool = false) {
        var i = x
        for c in s { put(i, y, c, fg, bg: bg, bold: bold); i += 1 }
    }
    func centered(_ y: Int, _ s: String, _ fg: UInt8, bold: Bool = false) { text((w - s.count) / 2, y, s, fg, bold: bold) }
    /// What the terminal is showing now, to send only the cells that changed.
    var shown: [Cell]?
    func changes(originX: Int, originY: Int) -> String {
        var s = ""
        var pen: Cell?
        var writeAt = -1
        for i in 0..<(w * h) {
            let c = cells[i]
            if let shown, shown[i] == c { continue }
            if writeAt != i { s += "\u{1B}[\(originY + i / w + 1);\(originX + i % w + 1)H" }
            if pen == nil || pen!.bold != c.bold { s += c.bold ? "\u{1B}[1m" : "\u{1B}[22m" }
            if pen == nil || pen!.fg != c.fg { s += "\u{1B}[38;2;\(rgbTable[Int(c.fg)])m" }
            if pen == nil || pen!.bg != c.bg { s += "\u{1B}[48;2;\(rgbTable[Int(c.bg)])m" }
            s.append(c.ch)
            pen = c
            writeAt = (i % w == w - 1) ? -1 : i + 1
        }
        shown = cells
        return s.isEmpty ? "" : s + "\u{1B}[0m"
    }

}

// MARK: - Look

let inkC: UInt8 = 255, bodyC: UInt8 = 251, midC: UInt8 = 247, dimC: UInt8 = 243, ruleC: UInt8 = 240, faintC: UInt8 = 236
let paperC: UInt8 = 16

/// Classic ASCII shading, light to dense.
let ramp: [Character] = [" ", ".", ":", "-", "=", "+", "*", "#", "%", "@"]
func shade(_ v: Double) -> Character { ramp[max(0, min(ramp.count - 1, Int(v * Double(ramp.count - 1) + 0.5)))] }
/// "[=======>        ]" style bar, inside the given width (brackets included).
func asciiBar(_ v: Double, width: Int) -> String {
    let inner = width - 2, fill = Int(max(0, min(1, v)) * Double(inner))
    return "[" + String(repeating: "=", count: max(0, fill - 1)) + (fill > 0 ? ">" : "") + String(repeating: " ", count: inner - fill) + "]"
}

// MARK: - Panel

let wordmark = [
    "   _____ __  ______  ____  ___    ____ ",
    "  / ___// / / / __ )/ __ \\/   |  / __ \\",
    "  \\__ \\/ / / / __  / /_/ / /| | / / / /",
    " ___/ / /_/ / /_/ / ____/ ___ |/ /_/ / ",
    "/____/\\____/_____/_/   /_/  |_/_____/  ",
]
let wordmarkWidth = wordmark.map(\.count).max() ?? 0
var bassSourceName = "system audio"
var panelRunning = false
var panelThread: Thread?

/// A rule across the panel, with an optional label on the left (quiet) and the right (bold).
func rule(_ cv: Canvas, y: Int, left: String = "", right: String = "") {
    let L = panelLeft, R = panelLeft + panelWidth
    for x in (L + 4)..<(R - 4) { cv.put(x, y, "─", ruleC) }
    if !left.isEmpty { cv.text(L + 6, y, " " + left + " ", midC) }
    if !right.isEmpty { cv.text(R - 8 - right.count, y, " " + right + " ", inkC, bold: true) }
}

// ---- spectrum: the whole mix, 20 Hz to 20 kHz on a log axis ----

/// The last few thousand samples of the full mix (before the band filter), for the spectrum display.
final class SpectrumTap {
    static let size = 4096
    private let lock = makeLock()
    private var ring = [Float](repeating: 0, count: SpectrumTap.size)
    private var pos = 0
    private var rate = 48000.0

    /// Called from the audio thread: copies samples in, nothing else.
    func push(_ x: UnsafeBufferPointer<Float>, rate r: Double) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        rate = r
        for v in x { ring[pos] = v; pos = (pos + 1) % ring.count }
    }
    /// Oldest-first copy of the window, and the sample rate.
    func window() -> ([Float], Double) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return (Array(ring[pos...] + ring[..<pos]), rate)
    }
}

/// Hann-windowed radix-2 FFT → amplitude per bin (a full-scale sine reads 1.0). `x.count` must be a power of 2.
func spectrumMagnitudes(_ x: [Float]) -> [Double] {
    let n = x.count
    var re = [Double](repeating: 0, count: n), im = [Double](repeating: 0, count: n)
    for i in 0..<n { re[i] = Double(x[i]) * (0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))) }
    var j = 0
    for i in 1..<n {                       // bit-reversal permutation
        var bit = n >> 1
        while j & bit != 0 { j ^= bit; bit >>= 1 }
        j |= bit
        if i < j { re.swapAt(i, j) }
    }
    var len = 2
    while len <= n {                       // butterflies
        let ang = -2 * Double.pi / Double(len), wr = cos(ang), wi = sin(ang)
        var i = 0
        while i < n {
            var cr = 1.0, ci = 0.0
            for k in 0..<(len / 2) {
                let a = i + k, b = a + len / 2
                let tr = re[b] * cr - im[b] * ci, ti = re[b] * ci + im[b] * cr
                re[b] = re[a] - tr; im[b] = im[a] - ti
                re[a] += tr; im[a] += ti
                let ncr = cr * wr - ci * wi
                ci = cr * wi + ci * wr; cr = ncr
            }
            i += len
        }
        len <<= 1
    }
    return (0..<(n / 2)).map { sqrt(re[$0] * re[$0] + im[$0] * im[$0]) * 4 / Double(n) }
}

/// Layout (80×24, centred in the window): header 0, wordmark 1–5, rule 6, controls 7–11, rule 12,
/// spectrum 13–20, selection line 21, labels 22, keys 23.
let panelLeft = 0, panelWidth = 80
let headerY = 0, wordmarkY = 1, rule1Y = 6, controlsTop = 7, rowStep = 1, rule2Y = 12
let specTop = 13, specRows = 8, lineY = 21, labelsY = 22, keysY = 23
let specX = 4, specW = 72
let specLoHz = 20.0, specHiHz = 20000.0
/// The range the band can be placed in. The spectrum shows everything; outside this it's drawn faint.
let listenLoHz = 30.0, listenHiHz = 4000.0
func specHz(_ col: Double) -> Double { specLoHz * pow(specHiHz / specLoHz, col / Double(specW - 1)) }
func specCol(_ hz: Double) -> Int { Int((log(hz / specLoHz) / log(specHiHz / specLoHz) * Double(specW - 1)).rounded()) }

// Display state, owned by the panel thread.
var specLevel: [Double] = [], specPeak: [Double] = [], specPeakAt: [Double] = []

/// One frame: FFT the mix, take each column's loudest bin (-60…0 dBFS → 0…1), rise fast, fall slowly,
/// and hold peaks for a moment before they drop.
/// The tap hears audio before the volume knob, so scale by the system volume: the bars shrink with it
/// and go flat on mute.
func updateSpectrum(_ tap: SpectrumTap, _ t: Double, _ dt: Double) {
    let (x, rate) = tap.window()
    let volume = Double(bassVolume ?? 1)
    let mags = spectrumMagnitudes(x)
    let binHz = rate / Double(SpectrumTap.size)
    if specLevel.count != specW {   // the window changed width
        specLevel = [Double](repeating: 0, count: specW); specPeak = specLevel; specPeakAt = specLevel
    }
    for c in 0..<specW {
        let lo = specHz(Double(c) - 0.5), hi = specHz(Double(c) + 0.5)
        let k0 = max(1, Int(lo / binHz)), k1 = min(mags.count - 1, max(k0, Int(hi / binHz)))
        var m = 0.0
        for k in k0...k1 { m = max(m, mags[k]) }
        m *= volume
        let v = min(1, max(0, (20 * log10(max(m, 1e-9)) + 60) / 60))
        specLevel[c] = max(v, specLevel[c] - 1.6 * dt)
        if specLevel[c] >= specPeak[c] { specPeak[c] = specLevel[c]; specPeakAt[c] = t }
        else if t - specPeakAt[c] > 0.6 { specPeak[c] = max(specLevel[c], specPeak[c] - 0.6 * dt) }
    }
}

let eighths: [Character] = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]

/// Motor heat as macOS traffic lights (red · yellow · green), right end of the spectrum rule. One is lit:
/// green while the motor's running average is comfortably under its heat budget, yellow from 70% of it,
/// red while the heat limiter is actually scaling vibration down. The other two stay faint.
let macRedC: UInt8 = 196, macYellowC: UInt8 = 220, macGreenC: UInt8 = 34
func installMacColors() {   // exact macOS window-button colours, whatever the terminal's palette
    rgbTable[Int(macRedC)] = "255;95;87"; rgbTable[Int(macYellowC)] = "254;188;46"; rgbTable[Int(macGreenC)] = "40;200;64"
}
func drawMotorLights(_ cv: Canvas, y: Int) {
    let state = motorLimit < 0.98 ? 0 : motorLoad > 0.7 * motorAvgBudget ? 1 : 2
    let x = panelLeft + panelWidth - 13
    cv.text(x, y, "       ", ruleC)                       // clear the rule under them, a space either side
    for (i, color) in [macRedC, macYellowC, macGreenC].enumerated() {
        cv.put(x + 1 + 2 * i, y, "●", i == state ? color : faintC, bold: i == state)
    }
}

/// The one colour in the panel: green marks where the band can go. Darker on the light theme.
var greenC: UInt8 { lightTheme ? 28 : 41 }

/// Bars for the whole mix, 20 Hz–20 kHz. Brightness says what it means: the selected band is bright (bold while
/// the motor plays), the rest of the selectable range is mid-grey, and outside it (below 30 Hz, above 4 kHz) the
/// bars still move but stay faint: subpad never uses that audio.
func drawSpectrum(_ cv: Canvas, _ c: BassConfig, _ f: BassFrame, _ t: Double) {
    let bandLo = specCol(c.band.lo), bandHi = specCol(c.band.hi)
    let okLo = specCol(listenLoHz), okHi = specCol(listenHiHz)
    let motorOn = c.enabled && c.gain > 0 && t - lastPlayAt < 0.1
    let bottom = specTop + specRows - 1
    for col in 0..<specW {
        let x = specX + col
        let inBand = col >= bandLo && col <= bandHi
        let valid = col >= okLo && col <= okHi
        let color = inBand ? (motorOn ? inkC : bodyC) : valid ? dimC : faintC
        let h = Int((specLevel[col] * Double(specRows * 8)).rounded())
        for r in 0..<specRows {
            let fill = min(8, max(0, h - r * 8))
            if fill > 0 { cv.put(x, bottom - r, eighths[fill], color, bold: inBand && motorOn) }
        }
        let p = Int((specPeak[col] * Double(specRows * 8)).rounded())
        let pr = min(specRows - 1, max(0, (p - 1) / 8))
        if p > 0, p > h + 2, pr >= h / 8 { cv.put(x, bottom - pr, "-", inBand ? midC : valid ? ruleC : faintC) }
    }

    // Selection line: green over the range the band can use, the band itself bright on top of it.
    // The band thickens on every kick.
    let line = bottom + 1
    let kick = t - f.kickAt < 0.1
    for col in 0..<specW {
        let valid = col >= okLo && col <= okHi
        cv.put(specX + col, line, valid ? "─" : "┄", valid ? greenC : faintC)
    }
    let bandColor = c.enabled ? inkC : midC
    for col in max(okLo, bandLo)...min(okHi, max(bandLo, bandHi)) {
        cv.put(specX + col, line, kick ? "━" : "─", bandColor, bold: true)
    }
    cv.put(specX + bandLo, line, "┣", bandColor, bold: true)
    cv.put(specX + bandHi, line, "┫", bandColor, bold: true)

    // Frequency labels; the ends of the selectable range (30, 4k) in green.
    let labels: [(Double, String, UInt8)] = [(20, "20", dimC), (30, "30", greenC), (100, "100", dimC), (200, "200", dimC),
        (500, "500", dimC), (1000, "1k", dimC), (2000, "2k", dimC), (4000, "4k", greenC), (10000, "10k", dimC), (20000, "20k", dimC)]
    for (hz, label, color) in labels {
        let x = min(specX + specW - label.count, max(specX, specX + specCol(hz) - label.count / 2))
        cv.text(x, line + 1, label, color)
    }
}

func drawPanel(_ cv: Canvas, _ c: BassConfig, _ f: BassFrame, _ t: Double) {
    cv.clear()
    let L = panelLeft, R = panelLeft + panelWidth
    cv.centered(headerY, "subpad  ·  " + bassSourceName, dimC)

    let x0 = (cv.w - wordmarkWidth) / 2
    for (i, line) in wordmark.enumerated() { cv.text(x0, wordmarkY + i, line, c.enabled ? inkC : midC, bold: true) }
    rule(cv, y: rule1Y, left: "audio → haptics", right: c.enabled ? "● live" : "○ paused")

    // Controls.
    let m = BassEngine.resolve(c)
    let vol = bassMuted ? "muted" : bassVolume.map { "vol \(Int(($0 * 100).rounded()))%" } ?? "vol -"
    let rows: [(row: BassRow, label: String, value: String, bar: Double?, keys: String)] = [
        (.power, "power", c.enabled ? "ON" : "OFF", nil, "space"),
        (.mode, "mode", c.mode == .kick ? "kick" : "bass  ·  auto › \(m.rawValue)", nil, "b  k"),
        (.band, "band", "\(c.band.name)  \(Int(c.band.lo))–\(Int(c.band.hi)) hz", nil, "[ ]  click"),
        (.gain, "gain", String(format: "%.2f  ", c.gain) + vol, c.gain / 0.5, "- +"),
        (.sensitivity, "sensitivity", String(format: "%.2f", c.sensitivity), c.sensitivity / 2, ", ."),
    ]
    for (i, r) in rows.enumerated() {
        let y = controlsTop + i * rowStep, sel = r.row == bassSelected
        let bg = sel ? faintC : paperC
        if sel { for x in (L + 4)..<(R - 4) { cv.put(x, y, " ", inkC, bg: bg) } }
        cv.text(L + 5, y, sel ? "▸" : " ", inkC, bg: bg, bold: true)
        cv.text(L + 7, y, r.label, sel ? inkC : bodyC, bg: bg, bold: sel)
        if let v = r.bar {
            cv.text(L + 21, y, asciiBar(v, width: 18), sel ? inkC : midC, bg: bg)
            cv.text(L + 41, y, r.value, sel ? inkC : bodyC, bg: bg)
        } else {
            let off = r.row == .power && !c.enabled
            cv.text(L + 21, y, r.value, off ? dimC : (sel ? inkC : bodyC), bg: bg, bold: r.row == .power || r.row == .mode)
        }
        cv.text(R - 6 - r.keys.count, y, r.keys, dimC, bg: bg)
    }

    // Spectrum.
    let kick = "kick " + (f.kickLearned < 4 ? "○" : "●") + (f.beatPeriod > 0 ? "  \(Int((60 / f.beatPeriod).rounded())) bpm" : "")
    let status = (f.active ? "listening" : "silent") + String(format: "  ·  in band %.0f%%  ·  ", f.share * 100) + kick
    rule(cv, y: rule2Y, left: status)
    drawMotorLights(cv, y: rule2Y)
    drawSpectrum(cv, c, f, t)

    cv.centered(keysY, "↑↓ select  ←→ adjust  b bass  k kick  drag graph: band  space on/off  q quit", midC)
}

func startPanel(_ engine: BassEngine) {
    panelRunning = true
    let th = Thread {
        let cv = Canvas()
        var lastSize = (w: 0, h: 0), tooSmall = false
        var next = now(), lastT = now()
        while panelRunning {
            let t = now()
            let c = bassSnapshot().cfg, f = engine.analyzer.latest()
            updateSpectrum(engine.spectrum, t, t - lastT)
            lastT = t
            let size = terminalSize()
            if size.w < 80 || size.h < 24 {
                // Too small: say so, and pick up again as soon as it's big enough.
                if !tooSmall || size != lastSize {
                    out(fillScreen() + "\u{1B}[1;1H" + screenBackground + "\u{1B}[38;2;\(rgbTable[Int(inkC)])m"
                        + "  subpad needs a window of at least 80 × 24. Drag a corner to make it bigger.")
                }
                tooSmall = true; lastSize = size; cv.shown = nil
            } else {
                var prefix = ""
                if size != lastSize || tooSmall { prefix = fillScreen(); lastSize = size; cv.shown = nil; tooSmall = false }
                panelOriginX = (size.w - 80) / 2; panelOriginY = (size.h - 24) / 2
                drawPanel(cv, c, f, t)
                let frame = prefix + cv.changes(originX: panelOriginX, originY: panelOriginY)
                if !frame.isEmpty { out(frame) }
            }
            next += 1.0 / 30
            let wait = next - now()
            if wait > 0 { usleep(useconds_t(wait * 1e6)) } else { next = now() }
        }
    }
    th.qualityOfService = .userInitiated
    panelThread = th
    th.start()
}

// MARK: - Run

var bassSavedTermios = termios()
var bassPlainRaw = false

/// Safe to call twice (explicitly, then again from atexit).
func bassCleanup() {
    if panelRunning { panelRunning = false; usleep(60_000) }
    bassEngineRef?.stop(); bassEngineRef = nil
    restoreTerminal()
    if bassPlainRaw { tcsetattr(STDIN_FILENO, TCSANOW, &bassSavedTermios); bassPlainRaw = false }
    bassKeysOn = false
}

func runBass(file: String?, panel: Bool) -> Never {
    let source: AudioSource
    if let file {
        guard FileManager.default.fileExists(atPath: file) else { usageError("There's no file at \(file).") }
        source = FileSource(path: file)
        bassSourceName = "file  ·  " + (file as NSString).lastPathComponent
    } else if #available(macOS 14.2, *) {
        source = SystemTapSource()
    } else {
        fail("System audio capture needs macOS 14.2 or later.\nTry: subpad --file <audio file>", headline: "subpad can't capture system audio.")
    }

    let engine = BassEngine(source: source)
    bassEngineRef = engine
    atexit { bassCleanup() }

    // Start listening before taking the terminal, so a failure prints normally.
    guard engine.start() else {
        if file != nil { fail("It couldn't read that audio file. Try an mp3, m4a, wav or aiff.", headline: "subpad can't play that file.") }
        fail("It couldn't capture system audio.\nAllow your terminal under System Settings > Privacy & Security > Screen & System Audio Recording, then run it again.",
             headline: "subpad couldn't listen to your Mac.")
    }

    if panel {
        takeTerminal()          // alt screen, raw keys, stdout/stderr silenced (MultitouchSupport logs)
        bassKeysOn = true
        startPanel(engine)
    } else {
        if isatty(STDIN_FILENO) != 0 {
            tcgetattr(STDIN_FILENO, &bassSavedTermios)
            var t = bassSavedTermios
            t.c_lflag &= ~tcflag_t(ICANON | ECHO)
            tcsetattr(STDIN_FILENO, TCSANOW, &t)
            bassPlainRaw = true
            bassKeysOn = true
        }
        fputs("\n keys: b bass  k kick  space on/off  [ ] band  - + gain  , . sensitivity  q quit\n\n", stdout)
    }

    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    engine.run(hud: !panel)
    bassCleanup()
    if !panel { fputs("\n", stdout) }
    if let motor { _ = actuatorClose?(motor) }
    exit(0)
}

func applyBassOptions(band: String?, mode: String?, gain: String?, sensitivity: String?) {
    if let v = band {
        if let b = bassBands.first(where: { $0.name == v }) { bass { $0.band = b } }
        else {
            let p = v.split(separator: "-").compactMap { Double($0) }
            guard p.count == 2, p[0] >= 30, p[0] < p[1], p[1] <= 4000 else {
                usageError("--band takes sub, low, mid, high, full, or a range like 80-300 (30 to 4000 Hz).")
            }
            bass { $0.band = BassBand(name: "custom", lo: p[0], hi: p[1]) }
        }
    }
    if let v = mode {
        switch v {
        case "bass", "auto": bass { $0.mode = .auto }
        case "kick": bass { $0.mode = .kick }
        default: usageError("--mode takes bass or kick.")
        }
    }
    if let v = gain {
        guard let g = Double(v), (0.1...0.5).contains(g) else { usageError("--gain takes a number from 0.1 to 0.5.") }
        bass { $0.gain = g }
    }
    if let v = sensitivity {
        guard let s = Double(v), (0...2).contains(s) else { usageError("--sensitivity takes a number from 0 to 2.") }
        bass { $0.sensitivity = s }
    }
}

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
/// The value after `flag` (and removes both), or nil if the flag isn't there. A flag with no value is a mistake.
func option(_ flag: String, example: String) -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count, !args[i + 1].hasPrefix("-") else { usageError("\(flag) needs a value, like: \(flag) \(example)") }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func flag(_ f: String) -> Bool { if let i = args.firstIndex(of: f) { args.remove(at: i); return true }; return false }

if flag("--help") || flag("-h") {
    print("""
    subpad · feel your Mac's audio through the trackpad

      subpad                        open the panel and feel system audio (macOS 14.2+)
      subpad --file song.mp3        play a file and feel it instead
      subpad --sweep                motor test: a rising tone, 100 Hz to 4 kHz

      --band sub|low|mid|high|full|LO-HI     band to follow (default: mid, 150-400 Hz)
      --mode bass|kick                       bass: follow the band (default)  kick: a thump on each kick
      --gain 0.1-0.5                         motor strength (follows your Mac's volume; 0 when muted)
      --sensitivity 0-2                      higher catches more kicks (default: 0.10)
                                             kicks are found by a learned kick shape, on any band; r relearns
      --dark                                 white on black instead of black on off-white
      --plain                                one status line instead of the panel

      keys  b bass (mid band)  k kick  ↑↓ select  ←→ adjust  space on/off  [ ] band  - + gain
            , . sensitivity  m switch mode  r relearn the kick  q quit
      mouse click the graph to move the band there, drag across it to set the band's range

    Motor limits: 100-4000 Hz, at most 85% strength, and a heat limiter that backs off on long loud stretches
    (panel lights: green ok, yellow warm, red limiting).
    First run: allow your terminal under System Settings > Privacy & Security > Screen & System Audio Recording.
    Haptic driver from nospeaker by Cody Collier (MIT).
    """)
    exit(0)
}

applyTheme(light: !flag("--dark"))
installMacColors()
let plain = flag("--plain")
let wantsSweep = flag("--sweep")
let bassFile = option("--file", example: "song.mp3")
applyBassOptions(band: option("--band", example: "mid"), mode: option("--mode", example: "kick"),
                 gain: option("--gain", example: "0.3"), sensitivity: option("--sensitivity", example: "0.5"))
if let extra = args.first {
    usageError(extra.hasPrefix("-") ? "\"\(extra)\" isn't an option." : "subpad doesn't take \"\(extra)\". To feel a file: subpad --file \(extra)")
}

signal(SIGINT) { _ in bassQuit = true; stopRequested = true }
signal(SIGTERM) { _ in bassQuit = true; stopRequested = true }
atexit { restoreTerminal() }

motor = openMotor()
motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()

if wantsSweep {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    print("sweeping 100 Hz → 4 kHz…")
    sweep()
    usleep(120_000)
    if let motor { _ = actuatorClose?(motor) }
    exit(0)
}

let interactive = isatty(STDOUT_FILENO) == 1 && isatty(STDIN_FILENO) == 1
runBass(file: bassFile, panel: !plain && interactive)
