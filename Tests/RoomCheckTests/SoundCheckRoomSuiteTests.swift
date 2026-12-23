import XCTest
import Accelerate
@testable import RoomCheck

// The synthetic-room suite for the analysis.
//
// The room model is an assumption, not a measurement: a 60 m³ living room,
// directivity 3, Sabine critical distance rc = 0.057·√(Q·V/T), a diffuse tail of
// energy (r/rc)² relative to the direct sound, four early reflections 1.5 to 12 ms
// after the direct sound at 0.2 to 0.5 of its amplitude, speakers 2.0 to 4.5 m away
// with delays that fall between samples, levels 0 to -6 dB, harmonic distortion at
// about -40 dB, white or pink noise at the signal-to-noise convention the analysis
// tests use, a recording that starts 0.3 to 3.5 s before the first sweep. The
// subwoofer is a real one: its response is low-passed at 120 Hz. Fixed seeds.

/// A seeded xorshift generator, so every room is the same on every run.
struct SoundCheckRoomRNG {
    var s: UInt64
    init(_ seed: UInt64) { s = (seed &+ 1) &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
    mutating func u() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func u(_ a: Double, _ b: Double) -> Double { a + (b - a) * u() }
    mutating func g() -> Double {
        let u1 = max(u(), 1e-12), u2 = u()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

/// One synthetic room and the phone's recording of a sequence played in it.
struct SoundCheckSyntheticRoom {
    enum Noise { case white, pink }
    static let speedOfSound = 343.0

    var sr: Double
    /// Per layout speaker: the direct sound's delay in samples (fractional), its linear gain (0 = disconnected)
    /// and its impulse response.
    var delays: [Speaker: Double] = [:]
    var gains: [Speaker: Double] = [:]
    var irs: [Speaker: [Float]] = [:]
    var rt60: Double

    /// A windowed-sinc delta at a fractional position.
    static func addFractionalDelta(_ ir: inout [Float], at pos: Double, gain: Double) {
        let c = Int(pos.rounded(.down)), frac = pos - Double(c), half = 32
        for k in -half...(half + 1) {
            let idx = c + k
            guard idx >= 0, idx < ir.count else { continue }
            let x = Double(k) - frac
            let sinc = abs(x) < 1e-12 ? 1 : sin(.pi * x) / (.pi * x)
            let w = abs(x) > Double(half + 1) ? 0 : 0.5 + 0.5 * cos(.pi * x / Double(half + 1))
            ir[idx] += Float(gain * sinc * w)
        }
    }

    /// A room built at random per speaker of `layout`.
    init(layout: SpeakerLayout, rt60: Double, rng: inout SoundCheckRoomRNG, sampleRate: Double = 48_000,
         silent: Set<Speaker> = [], reflections: Bool = true) {
        self.sr = sampleRate
        self.rt60 = rt60
        for sp in layout.toneOrder {
            let sub = sp == .lfe
            let d = sub ? rng.u(1.5, 5.0) : rng.u(2.0, 4.5)
            let delay = d / Self.speedOfSound * sr
            var gain = pow(10, rng.u(-6, 0) / 20)
            if silent.contains(sp) { gain = 0 }
            let len = Int(delay + 0.002 * sr + 1.2 * rt60 * sr) + 80
            var ir = [Float](repeating: 0, count: len)
            if gain > 0 {
                Self.addFractionalDelta(&ir, at: delay, gain: gain)
                for _ in 0..<4 {
                    let at = delay + rng.u(0.0015, 0.012) * sr
                    let g = gain * rng.u(0.2, 0.5) * (rng.u() < 0.5 ? -1 : 1)
                    if reflections { Self.addFractionalDelta(&ir, at: at, gain: g) }
                }
                let rc = 0.057 * (3 * 60 / rt60).squareRoot()
                let tailEnergy = gain * gain * pow(d / rc, 2)
                let start = Int(delay + 0.002 * sr)
                var tail = [Double](repeating: 0, count: len - start)
                var e = 0.0
                for i in tail.indices {
                    tail[i] = rng.g() * pow(10, -3 * (Double(i) / sr) / rt60)
                    e += tail[i] * tail[i]
                }
                let scale = (tailEnergy / e).squareRoot()
                for i in tail.indices { ir[start + i] += Float(tail[i] * scale) }
                if sub { ir = RoomDSP.butterworthLowpass(ir, cutoff: 120, sampleRate: sr) }
            }
            delays[sp] = delay
            gains[sp] = gain
            irs[sp] = gain > 0 ? ir : [0]
        }
    }

    /// A hand-built room: per speaker a delay in samples (fractional), a gain, and optionally a response that
    /// replaces the plain delta (it is delayed and scaled the same way).
    init(sampleRate: Double = 48_000, rt60: Double = 0.3, paths: [Speaker: (delay: Double, gain: Double, ir: [Float]?)]) {
        self.sr = sampleRate
        self.rt60 = rt60
        for (sp, p) in paths {
            var delta = [Float](repeating: 0, count: Int(p.delay) + 80)
            Self.addFractionalDelta(&delta, at: p.delay, gain: p.gain)
            irs[sp] = p.ir.map { RoomDSP.fftConvolve(delta, $0) } ?? delta
            delays[sp] = p.delay
            gains[sp] = p.gain
        }
    }

    /// The room with every arrival moved by `cm` (the phone moved away from every speaker), for the closing sync.
    func moved(cm: Double) -> SoundCheckSyntheticRoom {
        var out = self
        let shift = cm / 100 / Self.speedOfSound * sr
        for (sp, ir) in irs where (gains[sp] ?? 0) > 0 {
            let whole = Int(shift.rounded(.down)), frac = shift - Double(whole)
            var fr = [Float](repeating: 0, count: 80)
            Self.addFractionalDelta(&fr, at: 8 + frac, gain: 1)
            let moved = RoomDSP.fftConvolve(ir, fr)
            let lead = 8 - whole
            out.irs[sp] = lead >= 0 ? Array(moved.dropFirst(lead)) : [Float](repeating: 0, count: -lead) + moved
            out.delays[sp] = (delays[sp] ?? 0) + shift
        }
        return out
    }

    /// About -40 dB of 2nd and 3rd harmonic, high-passed at 50 Hz.
    static func distorted(_ x: [Float], sampleRate: Double) -> [Float] {
        let a = x.map { abs($0) }.max() ?? 1
        guard a > 0 else { return x }
        var d = x.map { 0.02 * $0 * $0 / a + 0.04 * $0 * $0 * $0 / (a * a) }
        d = RoomDSP.butterworthHighpass(d, cutoff: 50, sampleRate: sampleRate)
        return zip(x, d).map { $0 + $1 }
    }

    /// How the speakers are fed: discrete (each channel on its own speaker), a receiver sending every channel
    /// to every speaker, or one box (every channel out of the first speaker).
    enum Feed { case discrete, everyChannelOnEverySpeaker, oneBox }

    /// The phone's recording: the sequence through the room, starting `leadSeconds` before the first
    /// sample, plus seeded noise `snrDb` under the sweep's RMS. `closing` replaces the room from the closing
    /// sync on (a phone that moved).
    func record(_ seq: SoundCheckSequence, leadSeconds: Double, snrDb: Double, noise: Noise,
                rng: inout SoundCheckRoomRNG, closing: SoundCheckSyntheticRoom? = nil,
                feed: Feed = .discrete, syncs: Bool = true, extraTailSeconds: Double = 0) -> [Float] {
        let lead = Int(leadSeconds * sr)
        let total = lead + seq.totalSamples + Int(extraTailSeconds * sr)
        var out = [Float](repeating: 0, count: total)
        let main = Self.distorted(seq.sweep, sampleRate: sr)
        let low = Self.distorted(seq.subSweep, sampleRate: sr)
        let syncGain = Float(pow(10, SoundCheckSequence.syncChannelGainDb(channels: seq.layout.channels) / 20))
        let closingStart = seq.syncSlots.last.map { seq.startSample(of: $0) } ?? Int.max
        let order = seq.layout.speakers

        func paths(for channel: Speaker, room: SoundCheckSyntheticRoom) -> [[Float]] {
            switch feed {
            case .discrete: return [room.irs[channel] ?? [0]]
            case .everyChannelOnEverySpeaker: return order.compactMap { room.irs[$0] }
            case .oneBox: return [room.irs[order[0]] ?? [0]]
            }
        }
        func place(_ x: [Float], gain: Float, at start: Int, through irs: [[Float]]) {
            for ir in irs {
                let y = RoomDSP.fftConvolve(x, ir)
                let at = lead + start, m = min(y.count, total - at)
                guard m > 0 else { continue }
                var g = gain
                out.withUnsafeMutableBufferPointer { o in
                    vDSP_vsma(y, 1, &g, o.baseAddress! + at, 1, o.baseAddress! + at, 1, vDSP_Length(m))
                }
            }
        }
        for slot in seq.schedule {
            let start = seq.startSample(of: slot)
            let room = (closing != nil && start >= closingStart) ? closing! : self
            switch slot.kind {
            case .sync:
                guard syncs else { continue }
                for ch in order { place(main, gain: syncGain, at: start, through: paths(for: ch, room: room)) }
            case .speaker:
                place(main, gain: 1, at: start, through: paths(for: slot.speaker!, room: room))
            case .sub:
                place(low, gain: 1, at: start, through: paths(for: slot.speaker!, room: room))
            }
        }
        let sweepRms = (seq.sweep.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(seq.sweep.count)).squareRoot()
        let sigma = sweepRms / pow(10, snrDb / 20)
        var nz = [Double](repeating: 0, count: total)
        switch noise {
        case .white:
            for i in nz.indices { nz[i] = rng.g() }
        case .pink:
            var b0 = 0.0, b1 = 0.0, b2 = 0.0, b3 = 0.0, b4 = 0.0, b5 = 0.0, b6 = 0.0
            for i in nz.indices {
                let w = rng.g()
                b0 = 0.99886 * b0 + w * 0.0555179; b1 = 0.99332 * b1 + w * 0.0750759
                b2 = 0.96900 * b2 + w * 0.1538520; b3 = 0.86650 * b3 + w * 0.3104856
                b4 = 0.55000 * b4 + w * 0.5329522; b5 = -0.7616 * b5 - w * 0.0168980
                nz[i] = b0 + b1 + b2 + b3 + b4 + b5 + b6 + w * 0.5362; b6 = w * 0.115926
            }
        }
        let r = (nz.reduce(0) { $0 + $1 * $1 } / Double(max(1, total))).squareRoot()
        for i in out.indices { out[i] += Float(nz[i] / r * sigma) }
        return out
    }
}

/// What one run measured against the room's truth.
struct SoundCheckRoomScore {
    var runs = 0
    var maxArrivalSamples = 0.0
    var maxLevelDb = 0.0
    var falselyHeard = 0
    var falselyMissing = 0
    var slips = 0
    var notOnSync = 0
    var falselyMoved = 0
    var falselySame = 0
    var subMaxArrivalMs = 0.0
    var subMaxLevelDb = 0.0
    var maxRoomRt60Error = 0.0
    var failures: [String] = []

    mutating func merge(_ o: SoundCheckRoomScore) {
        runs += o.runs
        maxArrivalSamples = max(maxArrivalSamples, o.maxArrivalSamples)
        maxLevelDb = max(maxLevelDb, o.maxLevelDb)
        falselyHeard += o.falselyHeard
        falselyMissing += o.falselyMissing
        slips += o.slips
        notOnSync += o.notOnSync
        falselyMoved += o.falselyMoved
        falselySame += o.falselySame
        subMaxArrivalMs = max(subMaxArrivalMs, o.subMaxArrivalMs)
        subMaxLevelDb = max(subMaxLevelDb, o.subMaxLevelDb)
        maxRoomRt60Error = max(maxRoomRt60Error, o.maxRoomRt60Error)
        failures += o.failures
    }

    /// Scores `r` against `room`. Arrivals and levels are judged for the speakers (not the subwoofer, whose
    /// band reading is reported only), relative to the first heard speaker and to the heard speakers' mean.
    static func score(_ r: SoundCheckAnalysisResult, room: SoundCheckSyntheticRoom, seq: SoundCheckSequence,
                      leadSamples: Int, label: String) -> SoundCheckRoomScore {
        var s = SoundCheckRoomScore()
        s.runs = 1
        let sr = seq.sampleRate
        for slot in seq.slots {
            let sp = slot.speaker
            let present = (room.gains[sp] ?? 0) > 0
            let heard = !(r.analysis(for: sp)?.missing ?? true)
            if present && !heard { s.falselyMissing += 1; s.failures.append("\(label): \(sp.name) falsely missing") }
            if !present && heard { s.falselyHeard += 1; s.failures.append("\(label): \(sp.name) falsely heard") }
        }
        if !r.anchoredOnSync { s.notOnSync += 1; s.failures.append("\(label): not anchored on the syncs") }
        if let L = r.latencySamples, abs(L - leadSamples) > seq.slotPitchSamples / 2 {
            s.slips += 1
            s.failures.append("\(label): labels slipped (anchor \(L), true \(leadSamples))")
        }
        if r.phoneMoved { s.falselyMoved += 1; s.failures.append("\(label): a still phone moved \(r.phoneMovedCm ?? -1) cm") }
        if r.sameSource { s.falselySame += 1; s.failures.append("\(label): discrete speakers called the same source") }
        let mains = seq.slots.map(\.speaker).filter { $0 != .lfe && (room.gains[$0] ?? 0) > 0 && !(r.analysis(for: $0)?.missing ?? true) }
        guard let ref = r.referenceSpeaker, ref != .lfe, let refDelay = room.delays[ref], !mains.isEmpty else { return s }
        let meanTrue = mains.map { 20 * log10(room.gains[$0]!) }.reduce(0, +) / Double(mains.count)
        for sp in mains {
            guard let a = r.analysis(for: sp), let ms = a.arrivalMs, let lv = a.levelDb else { continue }
            let want = room.delays[sp]! - refDelay
            let err = abs(ms / 1000 * sr - want)
            s.maxArrivalSamples = max(s.maxArrivalSamples, err)
            let lerr = abs(lv - (20 * log10(room.gains[sp]!) - meanTrue))
            s.maxLevelDb = max(s.maxLevelDb, lerr)
        }
        if let sub = r.analysis(for: .lfe), !sub.missing, let ms = sub.arrivalMs, let lv = sub.levelDb,
           let d = room.delays[.lfe], let g = room.gains[.lfe], g > 0 {
            s.subMaxArrivalMs = max(s.subMaxArrivalMs, abs(ms - (d - refDelay) / sr * 1000))
            s.subMaxLevelDb = max(s.subMaxLevelDb, abs(lv - (20 * log10(g) - meanTrue)))
        }
        if let rt = r.roomRt60Seconds { s.maxRoomRt60Error = max(s.maxRoomRt60Error, abs(rt - room.rt60)) }
        return s
    }
}

final class SoundCheckRoomSuiteTests: XCTestCase {
    /// The rooms: RT60 0.3, 0.6, 1.0 s by signal-to-noise 40, 25, 15 dB.
    static let rt60s = [0.3, 0.6, 1.0]
    static let snrs = [40.0, 25.0, 15.0]
    static let layouts: [(String, SpeakerLayout)] = [("2.0", .stereo), ("5.1", .fiveOne), ("7.1", .sevenOne)]
    /// The tolerances STANDARD must meet in every room.
    static let arrivalToleranceSamples = 1.0
    static let levelToleranceDb = 0.5

    /// The four kinds of run per room and layout: all connected (white noise), one speaker disconnected at
    /// random (pink), the first speaker silent (white), the last speaker silent (pink). Every recording
    /// starts 0.3 to 3.5 s before the first sweep.
    enum Case: CaseIterable { case allOn, oneOff, firstSilent, lastSilent }

    struct Cell { var layout: String; var rt60: Double; var snr: Double; var score: SoundCheckRoomScore }

    /// Runs every room for `profile`, the runs spread over the machine's cores.
    static func run(_ profile: SoundCheckSequence.Profile) -> [Cell] {
        struct Job { var layout: (String, SpeakerLayout); var rt60: Double; var snr: Double; var c: Case; var seed: UInt64 }
        var jobs: [Job] = []
        var seed: UInt64 = 1
        for l in layouts { for rt in rt60s { for snr in snrs { for c in Case.allCases {
            jobs.append(Job(layout: l, rt60: rt, snr: snr, c: c, seed: seed)); seed += 1
        } } } }
        final class Scores: @unchecked Sendable {
            let lock = NSLock()
            var all: [SoundCheckRoomScore]
            init(_ n: Int) { all = [SoundCheckRoomScore](repeating: SoundCheckRoomScore(), count: n) }
            func set(_ i: Int, _ s: SoundCheckRoomScore) { lock.lock(); all[i] = s; lock.unlock() }
        }
        let box = Scores(jobs.count)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
            let j = jobs[i]
            guard let seq = SoundCheckSequence(layout: j.layout.1, profile: profile) else { return }
            var rng = SoundCheckRoomRNG(j.seed &* 7_919 &+ UInt64(j.rt60 * 1_000) &* 31 &+ UInt64(j.snr))
            let order = j.layout.1.toneOrder
            let silent: Set<Speaker>
            switch j.c {
            case .allOn: silent = []
            case .oneOff: silent = [order[Int(rng.next() % UInt64(order.count))]]
            case .firstSilent: silent = [order.first!]
            case .lastSilent: silent = [order.last!]
            }
            let room = SoundCheckSyntheticRoom(layout: j.layout.1, rt60: j.rt60, rng: &rng, sampleRate: seq.sampleRate,
                                               silent: silent)
            let lead = rng.u(0.3, 3.5)
            let noise: SoundCheckSyntheticRoom.Noise = (j.c == .oneOff || j.c == .lastSilent) ? .pink : .white
            let rec = room.record(seq, leadSeconds: lead, snrDb: j.snr, noise: noise, rng: &rng)
            let r = SoundCheckAnalysis.analyze(recording: rec, sequence: seq)
            let label = "\(profile.rawValue) \(j.layout.0) RT\(j.rt60) SNR\(Int(j.snr)) \(j.c)"
            let s = SoundCheckRoomScore.score(r, room: room, seq: seq, leadSamples: Int(lead * seq.sampleRate), label: label)
            box.set(i, s)
        }
        let scores = box.all
        var cells: [Cell] = []
        for (i, j) in jobs.enumerated() {
            if let k = cells.firstIndex(where: { $0.layout == j.layout.0 && $0.rt60 == j.rt60 && $0.snr == j.snr }) {
                cells[k].score.merge(scores[i])
            } else {
                cells.append(Cell(layout: j.layout.0, rt60: j.rt60, snr: j.snr, score: scores[i]))
            }
        }
        return cells
    }

    static func table(_ profile: SoundCheckSequence.Profile, _ cells: [Cell]) -> String {
        func f(_ x: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", x) }
        var lines = ["ROOM | \(profile.rawValue) | layout | RT60 s | SNR dB | runs | worst arrival (samples) | worst level dB | falsely heard | falsely missing | label slips | not on sync | still phone 'moved' | 'same source' | sub worst arrival ms | sub worst level dB | room RT60 worst error s |"]
        for c in cells {
            let s = c.score
            lines.append("ROOM | \(profile.rawValue) | \(c.layout) | \(c.rt60) | \(Int(c.snr)) | \(s.runs) | \(f(s.maxArrivalSamples)) | \(f(s.maxLevelDb)) | \(s.falselyHeard) | \(s.falselyMissing) | \(s.slips) | \(s.notOnSync) | \(s.falselyMoved) | \(s.falselySame) | \(f(s.subMaxArrivalMs)) | \(f(s.subMaxLevelDb)) | \(f(s.maxRoomRt60Error, 3)) |")
        }
        for (name, layout) in layouts {
            if let seq = SoundCheckSequence(layout: layout, profile: profile) {
                lines.append("ROOM | \(profile.rawValue) | \(name) seconds from the first sample to the end of the tail: \(f(seq.durationSeconds)) |")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// STANDARD, the default: in every room and layout, arrival within 1 sample, level within 0.5 dB, nothing
    /// falsely heard or falsely missing (the subwoofer too, judged in its band), no label slip (including a
    /// silent first speaker, a silent last speaker and a recording that starts up to 3.5 s early), every run
    /// anchored on the syncs, a still phone never said to have moved, discrete speakers never 'the same'.
    func testStandardMeetsTheTolerancesInEveryRoom() {
        let cells = Self.run(.standard)
        print(Self.table(.standard, cells))
        var all = SoundCheckRoomScore()
        for c in cells { all.merge(c.score) }
        XCTAssertEqual(all.runs, Self.layouts.count * Self.rt60s.count * Self.snrs.count * Case.allCases.count)
        XCTAssertLessThanOrEqual(all.maxArrivalSamples, Self.arrivalToleranceSamples)
        XCTAssertLessThanOrEqual(all.maxLevelDb, Self.levelToleranceDb)
        XCTAssertEqual(all.falselyHeard, 0)
        XCTAssertEqual(all.falselyMissing, 0)
        XCTAssertEqual(all.slips, 0)
        XCTAssertEqual(all.notOnSync, 0)
        XCTAssertEqual(all.falselyMoved, 0)
        XCTAssertEqual(all.falselySame, 0)
        XCTAssertTrue(all.failures.isEmpty, all.failures.prefix(12).joined(separator: "\n"))
    }

    /// QUICK is defined and never the default: its numbers are reported, not asserted.
    func testQuickIsReportedNotAsserted() {
        let cells = Self.run(.quick)
        print(Self.table(.quick, cells))
        XCTAssertEqual(cells.count, Self.layouts.count * Self.rt60s.count * Self.snrs.count)
    }
}
