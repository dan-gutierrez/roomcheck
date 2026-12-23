import XCTest
@testable import RoomCheck

/// Proves, on synthetic 5.1 recordings at 48 kHz: arrival within 1 sample (0.0209 ms),
/// level within 0.5 dB, with white noise at 20 dB SNR against the sweep's own RMS.
/// The recordings play the whole schedule (both syncs, the subwoofer's low sweep);
/// SoundCheckRoomSuiteTests runs the same analysis over every synthetic room.
final class SoundCheckAnalysisTests: XCTestCase {
    private let sr = 48_000.0
    private let arrivalToleranceMs = 1.0 / 48.0       // one sample
    private let levelToleranceDb = 0.5

    private func sequence() throws -> SoundCheckSequence {
        try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, sweepSeconds: 0.5, gapSeconds: 1.0, leadInSeconds: 0.5))
    }

    struct Path { var delaySamples: Double; var gain: Double; var ir: [Float]? = nil }

    /// What a phone hears: the sequence through `paths` (a speaker not in it is silent), starting
    /// `latencySamples` before the first sweep, plus seeded white noise `snrDb` under the sweep RMS.
    private func record(_ seq: SoundCheckSequence, paths: [Speaker: Path], latencySamples: Int = 0,
                        snrDb: Double = 20, seed: UInt64 = 7, syncs: Bool = true,
                        feed: SoundCheckSyntheticRoom.Feed = .discrete,
                        closing: [Speaker: Path]? = nil) -> [Float] {
        let room = Self.room(paths)
        var rng = SoundCheckRoomRNG(seed)
        return room.record(seq, leadSeconds: Double(latencySamples) / sr, snrDb: snrDb, noise: .white, rng: &rng,
                           closing: closing.map { Self.room($0) }, feed: feed, syncs: syncs)
    }

    private static func room(_ paths: [Speaker: Path]) -> SoundCheckSyntheticRoom {
        SoundCheckSyntheticRoom(paths: paths.mapValues { (delay: $0.delaySamples, gain: $0.gain, ir: $0.ir) })
    }

    private let truth: [Speaker: Path] = [
        .l: Path(delaySamples: 480, gain: 1.0),       // 10.00 ms
        .c: Path(delaySamples: 400, gain: 0.8),       // 8.33 ms
        .r: Path(delaySamples: 523, gain: 0.5),       // 10.90 ms
        .rs: Path(delaySamples: 1_105, gain: 0.35),   // 23.02 ms
        .ls: Path(delaySamples: 897, gain: 0.7),      // 18.69 ms
        .lfe: Path(delaySamples: 700, gain: 0.6),
    ]

    /// The anchor lays the schedule on the recording where every slot's peak falls inside its window: the
    /// first sample plus the speakers' acoustic delay, within the anchor's tolerance. A slip would be a
    /// whole slot (more than a second) off.
    private func assertAnchor(_ r: SoundCheckAnalysisResult, _ lead: Int, _ message: String = "",
                              file: StaticString = #filePath, line: UInt = #line) {
        let tolerance = (SoundCheckAnalysis.maxArrivalSpreadMs + 30) / 1000 * sr
        XCTAssertEqual(Double(r.latencySamples ?? -1_000_000), Double(lead), accuracy: tolerance, message,
                       file: file, line: line)
    }

    private func assertRecovered(_ r: SoundCheckAnalysisResult, paths: [Speaker: Path]? = nil,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let truth = paths ?? self.truth
        XCTAssertEqual(r.referenceSpeaker, .l, file: file, line: line)
        XCTAssertTrue(r.anchoredOnSync, file: file, line: line)
        let refDelay = truth[.l]!.delaySamples
        // Levels are against the speakers' mean; the subwoofer's band against theirs.
        let mains = truth.filter { $0.key != .lfe }
        let meanDb = mains.values.map { 20 * log10($0.gain) }.reduce(0, +) / Double(mains.count)
        for (speaker, p) in truth {
            let a = try XCTUnwrap(r.analysis(for: speaker), file: file, line: line)
            XCTAssertFalse(a.missing, "\(speaker)", file: file, line: line)
            let wantMs = (p.delaySamples - refDelay) / sr * 1000
            let wantDb = 20 * log10(p.gain) - meanDb
            if speaker == .lfe {
                XCTAssertTrue(a.judgedInBand, file: file, line: line)
                XCTAssertEqual(try XCTUnwrap(a.arrivalMs), wantMs, accuracy: 0.25, "subwoofer arrival", file: file, line: line)
                XCTAssertEqual(try XCTUnwrap(a.levelDb), wantDb, accuracy: 1.0, "subwoofer level", file: file, line: line)
            } else {
                XCTAssertFalse(a.judgedInBand, file: file, line: line)
                XCTAssertEqual(try XCTUnwrap(a.arrivalMs), wantMs, accuracy: arrivalToleranceMs, "\(speaker) arrival", file: file, line: line)
                XCTAssertEqual(try XCTUnwrap(a.levelDb), wantDb, accuracy: levelToleranceDb, "\(speaker) level", file: file, line: line)
            }
            XCTAssertGreaterThan(a.confidence, 0.5, file: file, line: line)
        }
    }

    func testRecoversDelaysAndGainsFromOneNoisyRecording() throws {
        let seq = try sequence()
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000), sequence: seq)
        try assertRecovered(r)
        assertAnchor(r, 9_000)
        XCTAssertEqual(r.syncs.map(\.heard), [true, true])
        XCTAssertFalse(r.sameSource)
        XCTAssertFalse(r.phoneMoved)
    }

    func testConstantLatencyChangesNothing() throws {
        let seq = try sequence()
        let base = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000), sequence: seq)
        for latency in [4_321, 48_000 * 2 + 17] {
            let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: latency), sequence: seq)
            try assertRecovered(r)
            assertAnchor(r, latency)
            for s in Speaker.allCases {
                guard let a = base.analysis(for: s), let b = r.analysis(for: s) else { continue }
                XCTAssertEqual(a.arrivalMs ?? 0, b.arrivalMs ?? 0, accuracy: arrivalToleranceMs)
                XCTAssertEqual(a.levelDb ?? 0, b.levelDb ?? 0, accuracy: levelToleranceDb)
            }
        }
    }

    func testASilentChannelIsMissingNeverZero() throws {
        let seq = try sequence()
        var paths = truth
        paths[.rs] = nil
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 9_000), sequence: seq)
        let rs = try XCTUnwrap(r.analysis(for: .rs))
        XCTAssertTrue(rs.missing)
        XCTAssertNil(rs.arrivalMs)
        XCTAssertNil(rs.levelDb)
        XCTAssertEqual(rs.confidence, 0)
        XCTAssertNil(r.relativeDistancesM[.rs])
        XCTAssertNil(r.distancesM(referenceDistanceM: 3)[.rs])
        XCTAssertNil(r.alignmentDelaysMs(referenceDistanceM: 3)[.rs])
        XCTAssertFalse(r.analysis(for: .l)!.missing)
        XCTAssertEqual(r.analysis(for: .c)!.arrivalMs!, (400.0 - 480) / sr * 1000, accuracy: arrivalToleranceMs)
    }

    func testReferenceFallsBackWhenFirstSpeakerIsSilent() throws {
        let seq = try sequence()
        var paths = truth
        paths[.l] = nil
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 9_000), sequence: seq)
        XCTAssertTrue(r.anchoredOnSync)
        XCTAssertEqual(r.referenceSpeaker, .c)
        XCTAssertEqual(r.analysis(for: .c)!.arrivalMs!, 0, accuracy: arrivalToleranceMs)
        XCTAssertTrue(r.analysis(for: .l)!.missing)
        XCTAssertEqual(r.analysis(for: .r)!.arrivalMs!, (523.0 - 400) / sr * 1000, accuracy: arrivalToleranceMs)
    }

    func testPureNoiseHearsNothing() throws {
        let seq = try sequence()
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: [:]), sequence: seq)
        XCTAssertNil(r.referenceSpeaker)
        XCTAssertFalse(r.anchoredOnSync)
        XCTAssertTrue(r.speakers.allSatisfy(\.missing))
        XCTAssertNil(r.phoneMovedCm)
        XCTAssertTrue(SoundCheckAnalysis.analyze(recording: [], sequence: seq).speakers.allSatisfy(\.missing))
    }

    func testDistancesAndAlignmentUseSpeakerLayout() throws {
        let seq = try sequence()
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000), sequence: seq)
        let rel = r.relativeDistancesM
        XCTAssertEqual(rel[.l] ?? -1, 0, accuracy: 1e-9)
        let wantRs = Double(1_105 - 480) / sr * SpeakerLayout.speedOfSound
        XCTAssertEqual(rel[.rs] ?? 0, wantRs, accuracy: SpeakerLayout.speedOfSound / sr)
        let dist = r.distancesM(referenceDistanceM: 3.0)
        XCTAssertEqual(dist[.l] ?? 0, 3.0, accuracy: 1e-9)
        XCTAssertEqual(dist[.rs] ?? 0, 3.0 + wantRs, accuracy: SpeakerLayout.speedOfSound / sr)
        let delays = r.alignmentDelaysMs(referenceDistanceM: 3.0)
        XCTAssertEqual(delays[.rs] ?? -1, 0, accuracy: 1e-9)            // farthest waits for nobody
        XCTAssertEqual(delays[.c] ?? 0, Double(1_105 - 400) / sr * 1000, accuracy: 2 * arrivalToleranceMs)
        XCTAssertEqual(delays, SpeakerLayout.alignmentDelaysMs(distancesM: dist))
        XCTAssertTrue(r.distancesM(referenceDistanceM: 0).isEmpty)
    }

    func testRoomDecayIsReadThroughRoomDSP() throws {
        let seq = try sequence()
        // A direct path plus an exponentially decaying noise tail, RT60 0.4 s.
        var s: UInt64 = 99
        var ir = [Float](repeating: 0, count: Int(0.6 * sr))
        ir[0] = 1
        for i in 1..<ir.count {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let noise = Float(Double(s >> 11) / Double(1 << 53) - 0.5)
            ir[i] = noise * 0.3 * Float(pow(10, -3.0 * Double(i) / sr / 0.4))
        }
        var paths = truth
        paths[.l] = Path(delaySamples: 480, gain: 1.0, ir: ir)
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 9_000, snrDb: 40),
                                           sequence: seq)
        let l = try XCTUnwrap(r.analysis(for: .l))
        let expected = try XCTUnwrap(RoomDSP.decayStats(impulseResponse: ir, sampleRate: sr)).rt60
        XCTAssertEqual(try XCTUnwrap(l.rt60Seconds), expected, accuracy: 0.1)
        XCTAssertNotNil(l.bandedDecay)
    }

    // MARK: The labels are anchored on the syncs

    /// The first or the last speaker silent and the recording starting more than a slot early:
    /// the syncs pin every label.
    func testSyncsPinTheLabelsWithASilentSpeakerAtEitherEnd() throws {
        struct Case { var layout: SpeakerLayout; var silent: Speaker; var leadSeconds: Double }
        var cases: [Case] = []
        for layout in [SpeakerLayout.stereo, .fiveOne, .sevenOne] {
            for silent in [layout.toneOrder.first!, layout.toneOrder.last!] {
                for leadSeconds in [0.3, 1.3, 3.5] { cases.append(Case(layout: layout, silent: silent, leadSeconds: leadSeconds)) }
            }
        }
        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var all: [Int: SoundCheckAnalysisResult] = [:]
            func set(_ i: Int, _ r: SoundCheckAnalysisResult) { lock.lock(); all[i] = r; lock.unlock() }
        }
        let results = Results()
        DispatchQueue.concurrentPerform(iterations: cases.count) { i in
            let c = cases[i]
            guard let seq = SoundCheckSequence(layout: c.layout) else { return }
            var paths: [Speaker: Path] = [:]
            for (k, sp) in c.layout.toneOrder.enumerated() where sp != c.silent {
                paths[sp] = Path(delaySamples: 300 + Double(k) * 37.25, gain: 1 - 0.07 * Double(k))
            }
            results.set(i, SoundCheckAnalysis.analyze(
                recording: record(seq, paths: paths, latencySamples: Int(c.leadSeconds * sr)), sequence: seq))
        }
        for (i, c) in cases.enumerated() {
            let label = "\(c.layout.channels) channels, \(c.silent.name) silent, \(c.leadSeconds) s early"
            let r = try XCTUnwrap(results.all[i], label)
            XCTAssertTrue(r.anchoredOnSync, label)
            assertAnchor(r, Int(c.leadSeconds * sr), label)
            for sp in c.layout.toneOrder {
                XCTAssertEqual(r.analysis(for: sp)?.missing, sp == c.silent, "\(label): \(sp.name)")
            }
        }
    }

    /// A recording with no sync in it (an old-style take) falls back to the speaker slots and says so.
    func testWithoutSyncsTheAnalysisSaysItIsNotAnchored() throws {
        let seq = try sequence()
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000, syncs: false),
                                           sequence: seq)
        XCTAssertFalse(r.anchoredOnSync)
        XCTAssertEqual(r.syncs.map(\.heard), [false, false])
        XCTAssertNil(r.phoneMovedCm)
        assertAnchor(r, 9_000, "all speakers playing still line up")
        XCTAssertFalse(r.analysis(for: .rs)!.missing)
    }

    /// The anchor an earlier analysis found can be handed back; the result is the same.
    func testAGivenAnchorGivesTheSameResult() throws {
        let seq = try sequence()
        let rec = record(seq, paths: truth, latencySamples: 9_000)
        let found = SoundCheckAnalysis.analyze(recording: rec, sequence: seq)
        let given = SoundCheckAnalysis.analyze(recording: rec, sequence: seq, latencySamples: found.latencySamples)
        XCTAssertEqual(given, found)
    }

    // MARK: Robust estimators

    /// Level from the energy over ±12 samples does not move when the delay falls between samples (a single
    /// peak sample loses more than 0.5 dB at half a sample once the deconvolved impulse is sharp).
    func testLevelDoesNotMoveWithAHalfSampleDelay() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo))
        func levels(_ rDelay: Double) -> Double {
            let paths: [Speaker: Path] = [.l: Path(delaySamples: 300, gain: 1), .r: Path(delaySamples: rDelay, gain: 1)]
            let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 20_000, snrDb: 60),
                                               sequence: seq)
            return (r.analysis(for: .r)?.levelDb ?? 99) - (r.analysis(for: .l)?.levelDb ?? 0)
        }
        XCTAssertEqual(levels(300), 0, accuracy: 0.1)
        XCTAssertEqual(levels(300.5), 0, accuracy: 0.1)
        XCTAssertEqual(levels(300.25), 0, accuracy: 0.1)
    }

    /// The first-arrival rule: a reflection 2.3 ms after the direct sound and louder than it is not taken
    /// for the arrival.
    func testFirstArrivalIsTheDirectSoundNotALouderReflection() throws {
        let seq = try sequence()
        var ir = [Float](repeating: 0, count: 400)
        ir[0] = 0.6
        ir[Int(0.0023 * sr)] = 1.0
        var paths = truth
        paths[.c] = Path(delaySamples: 400, gain: 0.8, ir: ir)
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 9_000), sequence: seq)
        XCTAssertEqual(try XCTUnwrap(r.analysis(for: .c)?.arrivalMs), (400.0 - 480) / sr * 1000,
                       accuracy: arrivalToleranceMs)
    }

    /// The onset test: in a reverberant room with a short gap, the echo of the speaker before a disconnected
    /// one stands far over the noise-only start but not 20 dB over its own 20 ms before the window.
    func testOnsetTestRefusesThePreviousSpeakersEcho() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, sweepSeconds: 0.25, gapSeconds: 0.05,
                                                   leadInSeconds: 0.25))
        var rng = SoundCheckRoomRNG(5)
        var tail = [Float](repeating: 0, count: Int(1.2 * sr))
        tail[0] = 1
        for i in 1..<tail.count { tail[i] = Float(rng.g() * 0.05 * pow(10, -3 * Double(i) / sr / 1.0)) }
        let paths: [Speaker: Path] = [.l: Path(delaySamples: 300, gain: 1, ir: tail)]
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 30_000, snrDb: 60),
                                           sequence: seq)
        let right = try XCTUnwrap(r.analysis(for: .r))
        XCTAssertTrue(right.missing)
        XCTAssertGreaterThanOrEqual(right.peakToNoiseDb, SoundCheckAnalysis.heardThresholdDb,
                                    "the echo alone would pass the noise test")
        XCTAssertLessThan(right.onsetDb, SoundCheckAnalysis.onsetThresholdDb)
        XCTAssertFalse(r.analysis(for: .l)!.missing)
    }

    // MARK: The subwoofer, judged in its band

    /// A real subwoofer (low-passed at 120 Hz) is heard from its own low sweep; disconnected, it is missing.
    /// Under a full-range sweep a sub like this reads far too low.
    func testARealSubwooferIsHeardInItsBandAndAMissingOneIsNot() throws {
        let seq = try sequence()
        var sub = [Float](repeating: 0, count: 2_400)
        sub[0] = 1
        sub = RoomDSP.butterworthLowpass(sub, cutoff: 120, sampleRate: sr)
        var paths = truth
        paths[.lfe] = Path(delaySamples: 700, gain: 0.6, ir: sub)
        let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 9_000, snrDb: 15),
                                           sequence: seq)
        let heard = try XCTUnwrap(r.analysis(for: .lfe))
        XCTAssertFalse(heard.missing)
        XCTAssertTrue(heard.judgedInBand)
        XCTAssertNotNil(heard.levelDb)
        XCTAssertGreaterThan(heard.levelDb ?? -99, 20 * log10(0.6) - 6, "not the -29 dB of a full-range sweep")
        paths[.lfe] = nil
        let gone = SoundCheckAnalysis.analyze(recording: record(seq, paths: paths, latencySamples: 9_000, snrDb: 15),
                                              sequence: seq)
        XCTAssertTrue(try XCTUnwrap(gone.analysis(for: .lfe)).missing)
        XCTAssertTrue(gone.anchoredOnSync)
    }

    // MARK: Phone movement and 'every speaker the same'

    /// The closing sync against the opening one: 0, 5, 20 and 50 cm resolved within 3 cm; 20 and 50 cm flagged.
    func testThePhoneMovingIsReadFromTheClosingSync() throws {
        let seq = try sequence()
        for cm in [0.0, 5.0, 20.0, 50.0] {
            let shift = cm / 100 / SpeakerLayout.speedOfSound * sr
            let closing = truth.mapValues { Path(delaySamples: $0.delaySamples + shift, gain: $0.gain, ir: $0.ir) }
            let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000, snrDb: 25,
                                                                 closing: closing), sequence: seq)
            XCTAssertEqual(try XCTUnwrap(r.phoneMovedCm), cm, accuracy: 3, "\(cm) cm")
            XCTAssertEqual(r.phoneMoved, cm >= SoundCheckAnalysis.phoneMovedThresholdCm, "\(cm) cm")
        }
    }

    /// A receiver sending every channel to every speaker, or one box playing every channel: every speaker
    /// arrives and sounds the same. Discrete speakers never do; a stereo pair is never judged.
    func testEverySpeakerTheSameIsDetected() throws {
        let seq = try sequence()
        for feed in [SoundCheckSyntheticRoom.Feed.everyChannelOnEverySpeaker, .oneBox] {
            let r = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000, feed: feed),
                                               sequence: seq)
            XCTAssertTrue(r.sameSource, "\(feed)")
        }
        let discrete = SoundCheckAnalysis.analyze(recording: record(seq, paths: truth, latencySamples: 9_000), sequence: seq)
        XCTAssertFalse(discrete.sameSource)
        let pair = try XCTUnwrap(SoundCheckSequence(layout: .stereo))
        let same: [Speaker: Path] = [.l: Path(delaySamples: 300, gain: 1), .r: Path(delaySamples: 300, gain: 1)]
        XCTAssertFalse(SoundCheckAnalysis.analyze(recording: record(pair, paths: same, latencySamples: 9_000),
                                                  sequence: pair).sameSource)
    }

    // MARK: The re-test

    /// A re-test of one speaker replays the reference; its arrival and level against the reference are the
    /// first run's.
    func testARetestMeasuresTheSubsetAgainstTheReplayedReference() throws {
        let full = try sequence()
        let retest = try XCTUnwrap(SoundCheckSequence(retest: [.rs], reference: .l, layout: .fiveOne))
        let first = SoundCheckAnalysis.analyze(recording: record(full, paths: truth, latencySamples: 9_000), sequence: full)
        let again = SoundCheckAnalysis.analyze(recording: record(retest, paths: truth, latencySamples: 20_000, seed: 3),
                                               sequence: retest)
        XCTAssertEqual(again.referenceSpeaker, .l)
        XCTAssertTrue(again.anchoredOnSync)
        XCTAssertEqual(again.speakers.map(\.speaker), [.l, .rs])
        let a = try XCTUnwrap(first.analysis(for: .rs)), b = try XCTUnwrap(again.analysis(for: .rs))
        XCTAssertEqual(try XCTUnwrap(b.arrivalMs), try XCTUnwrap(a.arrivalMs), accuracy: arrivalToleranceMs)
        let firstGap = try XCTUnwrap(a.levelDb) - (first.analysis(for: .l)?.levelDb ?? 0)
        let againGap = try XCTUnwrap(b.levelDb) - (again.analysis(for: .l)?.levelDb ?? 0)
        XCTAssertEqual(againGap, firstGap, accuracy: levelToleranceDb)
    }

    func testSlidingMax() {
        XCTAssertEqual(SoundCheckAnalysis.slidingMax([1, 5, 2, 0, 0, 0, 3], radius: 1), [5, 5, 5, 2, 0, 3, 3])
        XCTAssertEqual(SoundCheckAnalysis.slidingMax([-3, -1, -2], radius: 0), [-3, -1, -2])
        XCTAssertEqual(SoundCheckAnalysis.slidingMax([-3, -1, -2], radius: 5), [-1, -1, -1])
        XCTAssertTrue(SoundCheckAnalysis.slidingMax([], radius: 3).isEmpty)
        var rng = SoundCheckRoomRNG(11)
        let x = (0..<500).map { _ in Float(rng.g()) }
        let fast = SoundCheckAnalysis.slidingMax(x, radius: 7)
        for i in x.indices { XCTAssertEqual(fast[i], x[max(0, i - 7)...min(x.count - 1, i + 7)].max()) }
    }

    // MARK: The subwoofer's arrival is stable against rounding

    /// The subwoofer's envelope has a flat top. Adding 1e-6 to every sample moves its arrival by less
    /// than 0.2 ms, both for a plateau shaped like the band envelope and for an envelope with two nearly
    /// equal humps.
    func testSubwooferArrivalMovesLessThanPointTwoMillisecondsWhenTheEnvelopeIsPerturbed() {
        var rng = SoundCheckRoomRNG(17)
        // A flat-topped hump: a 30 to 200 Hz bump in a smooth envelope, about 40 ms wide.
        let count = 4_000
        var flat = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sr
            let rise = 1 - exp(-t / 0.004)
            let fall = exp(-t / 0.030)
            flat[i] = Float(rise * fall + 1e-5 * rng.g())
        }
        // Two nearly equal humps 30 samples apart, the second a hair taller.
        var twin = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let a = exp(-pow(Double(i - 1_900) / 180, 2))
            let b = 1.0000002 * exp(-pow(Double(i - 1_930) / 180, 2))
            twin[i] = Float(max(a, b))
        }
        for (name, env) in [("flat", flat), ("twin", twin)] {
            let peak = env.indices.max { env[$0] < env[$1] }!
            let base = SoundCheckAnalysis.subArrival(env, peak: peak, within: 0, count - 1)
            let nudged = env.map { $0 + 1e-6 }
            let moved = SoundCheckAnalysis.subArrival(nudged, peak: peak, within: 0, count - 1)
            let changeMs = abs(moved - base) / sr * 1000
            XCTAssertLessThan(changeMs, 0.2, name)
        }
    }
}
