import XCTest
@testable import RoomCheck

// The live analyzer, on the synthetic rooms of SoundCheckRoomSuiteTests (assumptions, not
// measurements). Every take is fed in 20 ms chunks, as a microphone delivers it.

final class SoundCheckLiveAnalyzerTests: XCTestCase {
    typealias Live = SoundCheckLiveAnalyzer

    /// 20 ms at 48 kHz.
    static let chunk = 960
    static let sr = 48_000.0
    /// The room suite's tolerances.
    static let arrivalToleranceSamples = SoundCheckRoomSuiteTests.arrivalToleranceSamples
    static let levelToleranceDb = SoundCheckRoomSuiteTests.levelToleranceDb
    /// What 'equals the final analysis' allows for: rounding of the same arithmetic.
    static let sameArrivalSamples = 0.001
    static let sameLevelDb = 0.001
    /// The subwoofer's arrival is the midpoint of the top of its smooth band envelope, within a small
    /// tolerance of the peak (SoundCheckAnalysis.subArrival). The live and the final readings take the
    /// same peak sample and their envelopes agree to about 2e-7, so the two agree to 1 ms. The room
    /// suite reports the subwoofer's arrival without asserting it.
    static let subArrivalAgreementMs = 1.0

    // MARK: Feeding

    struct Fed {
        var analyzer: Live
        /// Each event with the recorded sample count when it came.
        var events: [(at: Int, event: Live.Event)] = []
        var provisional: [Live.Provisional] { events.compactMap { if case .slot(let p) = $0.event { return p } else { return nil } } }
        var take: Live.Take? { events.compactMap { if case .complete(let t) = $0.event { return t } else { return nil } }.first }
        var completedAt: Int? { events.first { if case .complete = $0.event { return true } else { return false } }?.at }
        var failedAt: Int? { events.first { if case .failed = $0.event { return true } else { return false } }?.at }
        /// Seconds spent in `append`, all calls, and the longest single call.
        var appendSeconds = 0.0
        var longestAppendSeconds = 0.0
    }

    /// Feeds `rec` in `chunk`-sample pieces until the analyzer completes or fails (bounded by the recording).
    static func feed(_ rec: [Float], _ seq: SoundCheckSequence, chunk: Int = chunk, windowStart: Int = 0) -> Fed {
        var fed = Fed(analyzer: Live(sequence: seq, windowStartSample: windowStart)!)
        var i = 0
        while i < rec.count {
            let j = min(rec.count, i + chunk)
            let piece = Array(rec[i..<j])
            let t0 = DispatchTime.now().uptimeNanoseconds
            let events = fed.analyzer.append(piece)
            let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            fed.appendSeconds += dt
            fed.longestAppendSeconds = max(fed.longestAppendSeconds, dt)
            for e in events { fed.events.append((j, e)) }
            i = j
            if fed.analyzer.phase != .listeningForSync && fed.analyzer.phase != .measuring { break }
        }
        return fed
    }

    // MARK: The rooms

    struct Metrics {
        var runs = 0
        var flipsVsFinal = 0
        var flipsVsBatch = 0
        var maxArrivalVsFinal = 0.0
        var maxLevelVsFinal = 0.0
        var maxSubLevelVsFinal = 0.0
        var maxConfidenceVsFinal = 0.0
        var maxArrivalVsBatch = 0.0
        var maxLevelVsBatch = 0.0
        var maxSubArrivalVsFinalMs = 0.0
        var maxSubArrivalVsBatchMs = 0.0
        var maxEmitDelaySeconds = 0.0
        var completionOff = 0
        var notComplete = 0
        var anchorSlips = 0
        var anchorMoved = 0
        var finalScore = SoundCheckRoomScore()
        var failures: [String] = []

        mutating func merge(_ o: Metrics) {
            runs += o.runs
            flipsVsFinal += o.flipsVsFinal
            flipsVsBatch += o.flipsVsBatch
            maxArrivalVsFinal = max(maxArrivalVsFinal, o.maxArrivalVsFinal)
            maxLevelVsFinal = max(maxLevelVsFinal, o.maxLevelVsFinal)
            maxSubLevelVsFinal = max(maxSubLevelVsFinal, o.maxSubLevelVsFinal)
            maxConfidenceVsFinal = max(maxConfidenceVsFinal, o.maxConfidenceVsFinal)
            maxArrivalVsBatch = max(maxArrivalVsBatch, o.maxArrivalVsBatch)
            maxLevelVsBatch = max(maxLevelVsBatch, o.maxLevelVsBatch)
            maxSubArrivalVsFinalMs = max(maxSubArrivalVsFinalMs, o.maxSubArrivalVsFinalMs)
            maxSubArrivalVsBatchMs = max(maxSubArrivalVsBatchMs, o.maxSubArrivalVsBatchMs)
            maxEmitDelaySeconds = max(maxEmitDelaySeconds, o.maxEmitDelaySeconds)
            completionOff += o.completionOff
            notComplete += o.notComplete
            anchorSlips += o.anchorSlips
            anchorMoved += o.anchorMoved
            finalScore.merge(o.finalScore)
            failures += o.failures
        }
    }

    /// One take of the room suite, fed live, against its own final analysis and against SoundCheckAnalysis's
    /// batch analysis of the whole recording (the suite's recording, or with `extraTailSeconds` more of it).
    static func measure(_ seq: SoundCheckSequence, room: SoundCheckSyntheticRoom, rng: inout SoundCheckRoomRNG,
                        noise: SoundCheckSyntheticRoom.Noise, snr: Double, label: String,
                        extraTailSeconds: Double = 0) -> Metrics {
        var m = Metrics()
        m.runs = 1
        let lead = rng.u(0.3, 3.5)
        let leadSamples = Int(lead * seq.sampleRate)
        let rec = room.record(seq, leadSeconds: lead, snrDb: snr, noise: noise, rng: &rng,
                              extraTailSeconds: extraTailSeconds)
        let fed = feed(rec, seq)
        guard let take = fed.take, let anchor = fed.analyzer.anchorSample, let stop = fed.analyzer.stopSample,
              let at = fed.completedAt else {
            m.notComplete = 1
            m.failures.append("\(label): did not complete (\(fed.events.count) events)")
            return m
        }
        // The anchor is the first sweep's sample plus the nearest speaker's acoustic delay.
        let spread = Int(SoundCheckAnalysis.maxArrivalSpreadMs / 1000 * seq.sampleRate)
        if anchor < leadSamples || anchor - leadSamples > spread {
            m.anchorSlips += 1
            m.failures.append("\(label): anchor \(anchor), true \(leadSamples)")
        }
        if take.anchorMoved { m.anchorMoved += 1; m.failures.append("\(label): the final anchor moved") }
        // Complete 0.5 s after the closing sync's window, in the chunk that reached it, and never later than
        // 5 s after the sequence.
        let want = fed.analyzer.closingWindowEnd(anchor) + Int((Live.stopMarginSeconds * seq.sampleRate).rounded())
        if stop != want || at < stop || at >= stop + chunk
            || stop > leadSamples + seq.totalSamples + Int(Live.maxStopMarginSeconds * seq.sampleRate) {
            m.completionOff += 1
            m.failures.append("\(label): completion at \(at), stop \(stop), want \(want)")
        }
        let batch = SoundCheckAnalysis.analyze(recording: rec, sequence: seq)
        let final = take.result
        let n = seq.sweep.count
        let provisional = fed.provisional
        if provisional.map(\.speaker) != seq.slots.map(\.speaker) {
            m.failures.append("\(label): slots emitted \(provisional.map(\.speaker.name))")
            m.completionOff += 1
        }
        for p in provisional {
            guard let slot = seq.schedule.first(where: { $0.speaker == p.speaker }),
                  let f = final.analysis(for: p.speaker), let b = batch.analysis(for: p.speaker) else { continue }
            let delay = Double(p.emittedAtSample - (leadSamples + seq.startSample(of: slot) + n)) / seq.sampleRate
            m.maxEmitDelaySeconds = max(m.maxEmitDelaySeconds, delay)
            if p.heard == f.missing { m.flipsVsFinal += 1; m.failures.append("\(label): \(p.speaker.name) flips against the final") }
            if p.heard == b.missing { m.flipsVsBatch += 1; m.failures.append("\(label): \(p.speaker.name) flips against the batch") }
            m.maxConfidenceVsFinal = max(m.maxConfidenceVsFinal, abs(p.confidence - f.confidence))
            guard p.heard, let pa = p.arrivalMs, let pl = p.provisionalLevelDb, let ref = p.reference else { continue }
            if p.judgedInBand {
                if let fa = f.arrivalMs { m.maxSubArrivalVsFinalMs = max(m.maxSubArrivalVsFinalMs, abs(pa - fa)) }
                if let ba = b.arrivalMs { m.maxSubArrivalVsBatchMs = max(m.maxSubArrivalVsBatchMs, abs(pa - ba)) }
            } else {
                if let fa = f.arrivalMs { m.maxArrivalVsFinal = max(m.maxArrivalVsFinal, abs(pa - fa) / 1000 * seq.sampleRate) }
                if let ba = b.arrivalMs { m.maxArrivalVsBatch = max(m.maxArrivalVsBatch, abs(pa - ba) / 1000 * seq.sampleRate) }
            }
            guard let fl = f.levelDb, let frl = final.analysis(for: ref)?.levelDb else { continue }
            if p.judgedInBand {
                if ref != p.speaker, let band = take.subBandLevelsDb[ref] {
                    m.maxSubLevelVsFinal = max(m.maxSubLevelVsFinal, abs(pl - (fl - band)))
                }
            } else {
                m.maxLevelVsFinal = max(m.maxLevelVsFinal, abs(pl - (fl - frl)))
                if let bl = b.levelDb, let brl = batch.analysis(for: ref)?.levelDb {
                    m.maxLevelVsBatch = max(m.maxLevelVsBatch, abs(pl - (bl - brl)))
                }
            }
        }
        m.finalScore = SoundCheckRoomScore.score(final, room: room, seq: seq, leadSamples: leadSamples, label: label)
        m.failures += m.finalScore.failures
        return m
    }

    /// Whether a room of the suite is fed live: every room for 5.1; for 2.0 and 7.1 the middle room (RT60
    /// 0.6 s, 25 dB), to keep the suite's time down.
    static func runsLive(_ layout: String, _ rt60: Double, _ snr: Double) -> Bool {
        layout == "5.1" || (rt60 == 0.6 && snr == 25)
    }

    /// The room suite's layouts, rooms and cases (STANDARD) that `runsLive` names, fed live.
    static func runRooms() -> [(String, Metrics)] {
        struct Job { var layout: (String, SpeakerLayout); var rt60: Double; var snr: Double
                     var c: SoundCheckRoomSuiteTests.Case; var seed: UInt64 }
        var jobs: [Job] = []
        var seed: UInt64 = 101
        for l in SoundCheckRoomSuiteTests.layouts { for rt in SoundCheckRoomSuiteTests.rt60s {
            for snr in SoundCheckRoomSuiteTests.snrs { for c in SoundCheckRoomSuiteTests.Case.allCases {
                if runsLive(l.0, rt, snr) { jobs.append(Job(layout: l, rt60: rt, snr: snr, c: c, seed: seed)) }
                seed += 1
            } } } }
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var all: [Metrics]
            init(_ n: Int) { all = [Metrics](repeating: Metrics(), count: n) }
            func set(_ i: Int, _ m: Metrics) { lock.lock(); all[i] = m; lock.unlock() }
        }
        let box = Box(jobs.count)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
            let j = jobs[i]
            guard let seq = SoundCheckSequence(layout: j.layout.1, profile: .standard) else { return }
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
            let noise: SoundCheckSyntheticRoom.Noise = (j.c == .oneOff || j.c == .lastSilent) ? .pink : .white
            let label = "\(j.layout.0) RT\(j.rt60) SNR\(Int(j.snr)) \(j.c)"
            box.set(i, measure(seq, room: room, rng: &rng, noise: noise, snr: j.snr, label: label))
        }
        var out: [(String, Metrics)] = []
        for (i, j) in jobs.enumerated() {
            if let k = out.firstIndex(where: { $0.0 == j.layout.0 }) { out[k].1.merge(box.all[i]) }
            else { out.append((j.layout.0, box.all[i])) }
        }
        return out
    }

    /// Fed a take in 20 ms chunks, in every room of the suite for 5.1 (RT60 0.3, 0.6, 1.0 s by signal-to-noise
    /// 40, 25, 15 dB; all on, one off, first silent, last silent) and its middle room for 2.0 and 7.1: each
    /// speaker's result comes within 0.5 s of its sweep's end and equals the final analysis (no heard/not-heard
    /// flip; arrival, confidence and level against the reference the same; the subwoofer's arrival to
    /// `subArrivalAgreementMs`); it also matches SoundCheckAnalysis's batch analysis of the whole recording;
    /// the anchor is the first sweep's sample plus the nearest speaker's delay; completion comes in the chunk
    /// that reaches 0.5 s after the closing sync's window; the final analysis meets the room suite's
    /// tolerances.
    func testLiveResultsEqualTheFinalAnalysisInEveryRoom() {
        let started = Date()
        let rows = Self.runRooms()
        var all = Metrics()
        func f(_ x: Double, _ d: Int = 4) -> String { String(format: "%.\(d)f", x) }
        print("LIVE | layout | runs | flips vs final | flips vs batch | worst arrival vs final (samples) | worst level vs final dB | sub: worst arrival vs final ms | sub: worst level vs final dB | worst confidence vs final | worst arrival vs batch (samples) | worst level vs batch dB | sub: worst arrival vs batch ms (reported) | latest result after its sweep s | completion off | anchor off | final: worst arrival (samples) | final: worst level dB | final: falsely heard | final: falsely missing | final: sub worst arrival against the room ms (reported) |")
        for (name, m) in rows {
            all.merge(m)
            let s = m.finalScore
            print("LIVE | \(name) | \(m.runs) | \(m.flipsVsFinal) | \(m.flipsVsBatch) | \(f(m.maxArrivalVsFinal)) | \(f(m.maxLevelVsFinal)) | \(f(m.maxSubArrivalVsFinalMs)) | \(f(m.maxSubLevelVsFinal)) | \(f(m.maxConfidenceVsFinal)) | \(f(m.maxArrivalVsBatch)) | \(f(m.maxLevelVsBatch)) | \(f(m.maxSubArrivalVsBatchMs, 2)) | \(f(m.maxEmitDelaySeconds, 3)) | \(m.completionOff) | \(m.anchorSlips) | \(f(s.maxArrivalSamples, 2)) | \(f(s.maxLevelDb, 2)) | \(s.falselyHeard) | \(s.falselyMissing) | \(f(s.subMaxArrivalMs, 2)) |")
        }
        print("LIVE | wall time on this machine: \(f(Date().timeIntervalSince(started), 1)) s |")
        var expected = 0
        for l in SoundCheckRoomSuiteTests.layouts { for rt in SoundCheckRoomSuiteTests.rt60s {
            for snr in SoundCheckRoomSuiteTests.snrs where Self.runsLive(l.0, rt, snr) {
                expected += SoundCheckRoomSuiteTests.Case.allCases.count
            } } }
        XCTAssertEqual(all.runs, expected)
        XCTAssertEqual(rows.first { $0.0 == "5.1" }?.1.runs,
                       SoundCheckRoomSuiteTests.rt60s.count * SoundCheckRoomSuiteTests.snrs.count
                        * SoundCheckRoomSuiteTests.Case.allCases.count)
        XCTAssertEqual(all.notComplete, 0)
        XCTAssertEqual(all.flipsVsFinal, 0)
        XCTAssertEqual(all.flipsVsBatch, 0)
        XCTAssertLessThanOrEqual(all.maxArrivalVsFinal, Self.sameArrivalSamples)
        XCTAssertLessThanOrEqual(all.maxLevelVsFinal, Self.sameLevelDb)
        XCTAssertLessThanOrEqual(all.maxSubArrivalVsFinalMs, Self.subArrivalAgreementMs)
        XCTAssertLessThanOrEqual(all.maxSubLevelVsFinal, Self.sameLevelDb)
        XCTAssertLessThanOrEqual(all.maxConfidenceVsFinal, 1e-6)
        XCTAssertLessThanOrEqual(all.maxArrivalVsBatch, Self.arrivalToleranceSamples)
        XCTAssertLessThanOrEqual(all.maxLevelVsBatch, Self.levelToleranceDb)
        XCTAssertLessThanOrEqual(all.maxEmitDelaySeconds, 0.5)
        XCTAssertEqual(all.completionOff, 0)
        XCTAssertEqual(all.anchorSlips, 0)
        XCTAssertEqual(all.anchorMoved, 0)
        XCTAssertLessThanOrEqual(all.finalScore.maxArrivalSamples, Self.arrivalToleranceSamples)
        XCTAssertLessThanOrEqual(all.finalScore.maxLevelDb, Self.levelToleranceDb)
        XCTAssertEqual(all.finalScore.falselyHeard, 0)
        XCTAssertEqual(all.finalScore.falselyMissing, 0)
        XCTAssertEqual(all.finalScore.slips, 0)
        XCTAssertEqual(all.finalScore.notOnSync, 0)
        XCTAssertTrue(all.failures.isEmpty, all.failures.prefix(12).joined(separator: "\n"))
    }

    /// Stopping 0.5 s after the closing sync's window gives what a 5 s margin gives:
    /// 5.1, every RT60 at 25 dB, the batch analysis of the take recorded 5 s longer.
    func testStoppingEarlyEqualsTodaysFiveSecondMargin() throws {
        var all = Metrics()
        var seed: UInt64 = 900
        for rt in SoundCheckRoomSuiteTests.rt60s {
            let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
            var rng = SoundCheckRoomRNG(seed)
            seed += 1
            let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: rt, rng: &rng)
            all.merge(Self.measure(seq, room: room, rng: &rng, noise: .pink, snr: 25, label: "5.1 RT\(rt) 5 s margin",
                                   extraTailSeconds: Live.maxStopMarginSeconds))
        }
        print("FIVE SECONDS | runs \(all.runs) | flips \(all.flipsVsBatch) | worst arrival \(f(all.maxArrivalVsBatch)) samples | worst level \(f(all.maxLevelVsBatch)) dB |")
        XCTAssertEqual(all.runs, SoundCheckRoomSuiteTests.rt60s.count)
        XCTAssertEqual(all.flipsVsBatch, 0)
        XCTAssertLessThanOrEqual(all.maxArrivalVsBatch, Self.arrivalToleranceSamples)
        XCTAssertLessThanOrEqual(all.maxLevelVsBatch, Self.levelToleranceDb)
        XCTAssertTrue(all.failures.isEmpty, all.failures.prefix(12).joined(separator: "\n"))
    }

    /// The subwoofer's noise is read from a whole sweep before the opening sync (SoundCheckAnalysis.SubBand).
    /// A recording that starts less than about 0.33 s before the first sweep has no such stretch, and
    /// the final analysis then reads the subwoofer's noise from the slot after it; its live result waits for
    /// that slot, so it still equals the final, a slot later. With 0.4 s of recording first, it does not wait.
    func testTheSubwooferWaitsForItsNoiseWhenTheRecordingStartsLate() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        let template = try XCTUnwrap(SoundCheckAnalysis.Reader(recording: [Float](repeating: 0, count: seq.sweep.count + 1),
                                                               sequence: seq))
        let k = try XCTUnwrap(seq.schedule.firstIndex { $0.kind == .sub })
        for (lead, waits) in [(0.30, true), (0.40, false)] {
            var rng = SoundCheckRoomRNG(55)
            let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 0.6, rng: &rng)
            let rec = room.record(seq, leadSeconds: lead, snrDb: 25, noise: .white, rng: &rng)
            let fed = Self.feed(rec, seq)
            let take = try XCTUnwrap(fed.take)
            let anchor = try XCTUnwrap(fed.analyzer.anchorSample)
            let sub = try XCTUnwrap(fed.provisional.first { $0.judgedInBand })
            let nom = template.nominal(k, anchor)
            XCTAssertEqual(sub.emittedAtSample > nom + seq.slotPitchSamples, waits, "lead \(lead)")
            XCTAssertEqual(sub.heard, !(take.result.analysis(for: .lfe)?.missing ?? true))
            let sweepEnd = Int(lead * Self.sr) + seq.startSample(of: seq.schedule[k]) + seq.sweep.count
            if !waits { XCTAssertLessThanOrEqual(sub.emittedAtSample - sweepEnd, Int(0.5 * Self.sr)) }
            for p in fed.provisional where !p.judgedInBand {
                let slot = try XCTUnwrap(seq.schedule.first { $0.speaker == p.speaker })
                let end = Int(lead * Self.sr) + seq.startSample(of: slot) + seq.sweep.count
                XCTAssertLessThanOrEqual(p.emittedAtSample - end, Int(0.5 * Self.sr), p.speaker.name)
            }
        }
    }

    // MARK: Fail fast

    /// Nothing from the speakers: the failure comes after the opening sync's window ends and within 0.5 s of it,
    /// and nothing else is said.
    func testNoOpeningSyncFailsWithinTheSyncWindowPlusHalfASecond() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        var rng = SoundCheckRoomRNG(4_242)
        let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 0.6, rng: &rng, silent: Set(Speaker.allCases))
        let rec = room.record(seq, leadSeconds: 1.0, snrDb: 25, noise: .pink, rng: &rng, syncs: false,
                              extraTailSeconds: 5)
        let fed = Self.feed(rec, seq)
        let end = fed.analyzer.openingSyncWindowEndSample
        let at = try XCTUnwrap(fed.failedAt)
        print("FAIL FAST | window ends at \(f(Double(end) / Self.sr)) s | failed at \(f(Double(at) / Self.sr)) s |")
        XCTAssertGreaterThan(at, end)
        XCTAssertLessThanOrEqual(at, end + Int(0.5 * Self.sr))
        XCTAssertEqual(fed.events.count, 1)
        XCTAssertEqual(fed.events.first?.event, .failed(.openingSyncNotHeard))
        XCTAssertEqual(fed.analyzer.phase, .failed(.openingSyncNotHeard))
        XCTAssertNil(fed.analyzer.anchorSample)
        var after = fed.analyzer
        XCTAssertEqual(after.append([Float](repeating: 0, count: Self.chunk)), [])
        XCTAssertEqual(after.finish(), [])
    }

    /// The sweep starts after the window: the run stops at the window's end, not
    /// when the sync finally plays.
    func testASyncAfterItsWindowStillFailsAtTheWindow() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, profile: .standard))
        var rng = SoundCheckRoomRNG(77)
        let room = SoundCheckSyntheticRoom(layout: .stereo, rt60: 0.3, rng: &rng)
        let lead = Live.openingSyncLatencyAllowanceSeconds + 1.5
        let rec = room.record(seq, leadSeconds: lead, snrDb: 40, noise: .white, rng: &rng)
        let fed = Self.feed(rec, seq)
        let end = fed.analyzer.openingSyncWindowEndSample
        let at = try XCTUnwrap(fed.failedAt)
        XCTAssertGreaterThan(at, end)
        XCTAssertLessThanOrEqual(at, end + Int(0.5 * Self.sr))
        XCTAssertLessThan(at, Int(lead * Self.sr) + seq.startSample(of: seq.schedule[0]) + seq.sweep.count)
    }

    /// A window that starts later (the sample the caller names) moves the deadline with it.
    func testTheSyncWindowStartsWhereTheCallerSays() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, profile: .standard))
        let a = try XCTUnwrap(Live(sequence: seq))
        let b = try XCTUnwrap(Live(sequence: seq, windowStartSample: 48_000))
        XCTAssertEqual(b.openingSyncWindowEndSample - a.openingSyncWindowEndSample, 48_000)
        let tight = try XCTUnwrap(Live(sequence: seq, syncLatencyAllowanceSeconds: 1))
        XCTAssertEqual(a.openingSyncWindowEndSample - tight.openingSyncWindowEndSample,
                       Int((Live.openingSyncLatencyAllowanceSeconds - 1) * Self.sr))
    }

    // MARK: Completion margin

    /// 0.5 s by default; a longer margin is never more than 5 s.
    func testTheStopMarginIsHalfASecondAndNeverMoreThanFiveSeconds() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        XCTAssertEqual(try XCTUnwrap(Live(sequence: seq)).stopMarginSamples, Int(0.5 * Self.sr))
        XCTAssertEqual(try XCTUnwrap(Live(sequence: seq, stopMarginSeconds: 9)).stopMarginSamples, Int(5 * Self.sr))
        XCTAssertEqual(try XCTUnwrap(Live(sequence: seq, stopMarginSeconds: -1)).stopMarginSamples, 0)
    }

    // MARK: The final analysis

    /// The take is SoundCheckAnalysis's own analysis of the recording up to the stop, at the live anchor.
    func testTheTakeIsTheBatchAnalysisAtTheLiveAnchor() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        var rng = SoundCheckRoomRNG(9)
        let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 0.6, rng: &rng)
        let rec = room.record(seq, leadSeconds: 1.2, snrDb: 25, noise: .white, rng: &rng, extraTailSeconds: 2)
        let fed = Self.feed(rec, seq)
        let take = try XCTUnwrap(fed.take)
        let anchor = try XCTUnwrap(fed.analyzer.anchorSample)
        let stop = try XCTUnwrap(fed.analyzer.stopSample)
        let t0 = DispatchTime.now().uptimeNanoseconds
        let batch = SoundCheckAnalysis.analyze(recording: Array(rec[0..<stop]), sequence: seq, latencySamples: anchor)
        let batchSeconds = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        print("TIME | 5.1 STANDARD, \(f(Double(stop) / Self.sr)) s recorded | live, every append: \(f(fed.appendSeconds)) s | longest append (the one that runs the final analysis): \(f(fed.longestAppendSeconds)) s | batch analysis of the same take: \(f(batchSeconds)) s | this machine |")
        XCTAssertEqual(take.result.latencySamples, anchor)
        XCTAssertEqual(take.result.referenceSpeaker, batch.referenceSpeaker)
        XCTAssertEqual(take.result.anchoredOnSync, batch.anchoredOnSync)
        XCTAssertTrue(take.result.anchoredOnSync)
        for b in batch.speakers {
            let t = try XCTUnwrap(take.result.analysis(for: b.speaker))
            XCTAssertEqual(t.missing, b.missing, b.speaker.name)
            assertClose(t.arrivalMs, b.arrivalMs, Self.sameArrivalSamples / Self.sr * 1000)
            assertClose(t.levelDb, b.levelDb, Self.sameLevelDb)
            XCTAssertEqual(t.confidence, b.confidence, accuracy: 1e-4)
        }
        assertClose(take.result.roomRt60Seconds, batch.roomRt60Seconds, 1e-3)
        XCTAssertEqual(take.subBandLevelsDb.keys.sorted { $0.name < $1.name },
                       [Speaker.l, .r, .c, .ls, .rs].sorted { $0.name < $1.name })
        XCTAssertEqual(take.subBandLevelsDb.values.reduce(0, +), 0, accuracy: 1e-9)
        XCTAssertFalse(take.anchorMoved)
        XCTAssertNil(take.replayedReference)
    }

    /// The block-by-block deconvolution is the whole-recording one (RoomDSP.fftConvolve), so the reader the
    /// live analyzer builds over it reads what SoundCheckAnalysis's own reader reads.
    func testTheBlockDeconvolutionIsTheWholeRecordingsOne() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, profile: .standard))
        var rng = SoundCheckRoomRNG(31)
        let room = SoundCheckSyntheticRoom(layout: .stereo, rt60: 0.3, rng: &rng)
        let rec = room.record(seq, leadSeconds: 0.5, snrDb: 40, noise: .white, rng: &rng)
        let whole = RoomDSP.fftConvolve(rec, seq.inverseFilter)
        var blocks: [Float] = []
        var a = 0
        for b in [1, 700, 5_000, 20_000, rec.count, whole.count] where b > a {
            blocks += Live.deconvolve(rec, from: a, to: b, inverse: seq.inverseFilter)
            a = b
        }
        XCTAssertEqual(blocks.count, whole.count)
        let peak = whole.map { abs($0) }.max() ?? 1
        let worst = zip(blocks, whole).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(worst / peak, 1e-5)
    }

    /// `bandLevelDb` is the per-peak reading SubBand.speakersBandDb averages: one formula, pinned.
    func testBandLevelIsTheSubBandsReadingPerPeak() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        var rng = SoundCheckRoomRNG(12)
        let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 0.6, rng: &rng)
        let rec = room.record(seq, leadSeconds: 0.8, snrDb: 25, noise: .white, rng: &rng)
        let reader = try XCTUnwrap(SoundCheckAnalysis.Reader(recording: rec, sequence: seq))
        let L = reader.anchor().L
        let sub = try XCTUnwrap(SoundCheckAnalysis.SubBand(reader: reader, L: L))
        let pre = reader.prerollNoise(L)
        var peaks: [Int] = []
        for k in seq.schedule.indices where seq.schedule[k].kind == .speaker {
            let p = reader.find(slot: k, at: L, preroll: pre).peakIndex
            peaks.append(p)
            XCTAssertEqual(Live.bandLevelDb(conv: reader.conv, peak: p, sequence: seq),
                           try XCTUnwrap(sub.speakersBandDb([p])), accuracy: 1e-9)
        }
        let mean = peaks.map { Live.bandLevelDb(conv: reader.conv, peak: $0, sequence: seq) }.reduce(0, +)
            / Double(peaks.count)
        XCTAssertEqual(mean, try XCTUnwrap(sub.speakersBandDb(peaks)), accuracy: 1e-9)
    }

    // MARK: Chunks, messages, early finish

    /// The answer does not depend on how the microphone slices the take.
    func testChunkSizeDoesNotChangeTheResults() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        var rng = SoundCheckRoomRNG(5)
        let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 1.0, rng: &rng)
        let rec = room.record(seq, leadSeconds: 2.0, snrDb: 15, noise: .pink, rng: &rng, extraTailSeconds: 1)
        let a = Self.feed(rec, seq, chunk: 960)
        let b = Self.feed(rec, seq, chunk: 256)
        let c = Self.feed(rec, seq, chunk: 9_600)
        XCTAssertEqual(a.analyzer.anchorSample, b.analyzer.anchorSample)
        XCTAssertEqual(a.analyzer.anchorSample, c.analyzer.anchorSample)
        let ta = try XCTUnwrap(a.take), tb = try XCTUnwrap(b.take), tc = try XCTUnwrap(c.take)
        for other in [tb, tc] {
            for s in ta.result.speakers {
                let o = try XCTUnwrap(other.result.analysis(for: s.speaker))
                XCTAssertEqual(s.missing, o.missing)
                assertClose(s.arrivalMs, o.arrivalMs, 1e-4)
                assertClose(s.levelDb, o.levelDb, 1e-3)
            }
        }
        XCTAssertEqual(a.provisional.map(\.speaker), b.provisional.map(\.speaker))
        XCTAssertEqual(a.provisional.map(\.heard), c.provisional.map(\.heard))
    }

    /// The provisional results: the first heard speaker is the reference (0 ms, 0 dB), a silent speaker is not
    /// heard, the subwoofer is judged in its band, and the events come in order.
    func testProvisionalResultsNameTheReferenceAndTheSilentSpeaker() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        var rng = SoundCheckRoomRNG(21)
        let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 0.3, rng: &rng, silent: [.c])
        let rec = room.record(seq, leadSeconds: 0.7, snrDb: 40, noise: .white, rng: &rng)
        let fed = Self.feed(rec, seq)
        let p = fed.provisional
        XCTAssertEqual(p.map(\.speaker), seq.layout.toneOrder)
        let first = try XCTUnwrap(p.first)
        XCTAssertEqual(first.reference, .l)
        XCTAssertEqual(first.arrivalMs, 0)
        XCTAssertEqual(first.provisionalLevelDb, 0)
        let center = try XCTUnwrap(p.first { $0.speaker == .c })
        XCTAssertFalse(center.heard)
        XCTAssertNil(center.arrivalMs)
        XCTAssertNil(center.provisionalLevelDb)
        XCTAssertEqual(center.confidence, 0)
        let sub = try XCTUnwrap(p.last)
        XCTAssertEqual(sub.speaker, .lfe)
        XCTAssertTrue(sub.judgedInBand)
        XCTAssertTrue(sub.heard)
        // The events come in order: the sync, the slots, then the take.
        guard case .openingSyncHeard = fed.events.first?.event else { return XCTFail("the sync comes first") }
        guard case .complete = fed.events.last?.event else { return XCTFail("the take comes last") }
        XCTAssertEqual(fed.analyzer.phase, .complete)
        XCTAssertEqual(fed.analyzer.provisionalResults, p)
    }

    /// A recorder that stops early hands back the analysis of what it recorded; before the sync, a failure.
    func testFinishBeforeTheStopAnalysesWhatWasRecorded() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, profile: .standard))
        var rng = SoundCheckRoomRNG(8)
        let room = SoundCheckSyntheticRoom(layout: .stereo, rt60: 0.3, rng: &rng)
        let rec = room.record(seq, leadSeconds: 0.6, snrDb: 40, noise: .white, rng: &rng)
        var live = try XCTUnwrap(Live(sequence: seq))
        let cut = Int(0.6 * Self.sr) + seq.startSample(of: seq.schedule[2]) + seq.sweep.count + Int(0.3 * Self.sr)
        _ = live.append(Array(rec[0..<cut]))
        XCTAssertEqual(live.phase, .measuring)
        let events = live.finish()
        guard case .complete(let take)? = events.last else { return XCTFail("a take") }
        XCTAssertFalse(take.result.analysis(for: .l)!.missing)
        XCTAssertFalse(take.result.analysis(for: .r)!.missing)
        XCTAssertFalse(take.result.anchoredOnSync)   // the closing sync was never recorded
        var early = try XCTUnwrap(Live(sequence: seq))
        _ = early.append(Array(rec[0..<Int(0.3 * Self.sr)]))
        XCTAssertEqual(early.finish(), [.failed(.openingSyncNotHeard)])
    }

    // MARK: Re-test merge

    struct MergeMetrics {
        var runs = 0
        var flips = 0
        var maxArrival = 0.0
        var maxLevel = 0.0
        var maxSubArrivalMs = 0.0
        var maxSubLevelDb = 0.0
        var score = SoundCheckRoomScore()
        var failures: [String] = []
        mutating func merge(_ o: MergeMetrics) {
            runs += o.runs; flips += o.flips
            maxArrival = max(maxArrival, o.maxArrival); maxLevel = max(maxLevel, o.maxLevel)
            maxSubArrivalMs = max(maxSubArrivalMs, o.maxSubArrivalMs); maxSubLevelDb = max(maxSubLevelDb, o.maxSubLevelDb)
            score.merge(o.score); failures += o.failures
        }
    }

    /// One room: the first take with `missing` disconnected; it is plugged in, and a re-test of it alone
    /// (with the reference replayed) is merged in; against a full re-run in the same room.
    static func mergeRun(layout: SpeakerLayout, rt60: Double, snr: Double, missing pick: (inout SoundCheckRoomRNG, SpeakerLayout) -> Speaker,
                         seed: UInt64, label: String) -> MergeMetrics {
        var m = MergeMetrics()
        m.runs = 1
        guard let full = SoundCheckSequence(layout: layout, profile: .standard) else { return m }
        var rng = SoundCheckRoomRNG(seed)
        let room = SoundCheckSyntheticRoom(layout: layout, rt60: rt60, rng: &rng, sampleRate: full.sampleRate)
        let x = pick(&rng, layout)
        var unplugged = room
        unplugged.gains[x] = 0
        unplugged.irs[x] = [0]
        func take(_ seq: SoundCheckSequence, _ r: SoundCheckSyntheticRoom, _ noise: SoundCheckSyntheticRoom.Noise)
            -> (Live.Take?, Int) {
            let lead = rng.u(0.3, 3.5)
            let rec = r.record(seq, leadSeconds: lead, snrDb: snr, noise: noise, rng: &rng, extraTailSeconds: 1)
            return (feed(rec, seq).take, Int(lead * seq.sampleRate))
        }
        let (first, firstLead) = take(full, unplugged, .white)
        guard let first, let ref = first.result.referenceSpeaker, first.result.analysis(for: x)?.missing == true,
              let retestSeq = SoundCheckSequence(retest: [x], reference: ref, layout: layout) else {
            m.failures.append("\(label): the first take did not miss \(x.name)")
            return m
        }
        let (retest, _) = take(retestSeq, room, .pink)
        let (rerun, _) = take(full, room, .white)
        guard let retest, let rerun, let merged = first.merging(retest) else {
            m.failures.append("\(label): no merge")
            return m
        }
        let r = merged.result
        let rr = rerun.result
        if r.referenceSpeaker != rr.referenceSpeaker {
            m.failures.append("\(label): reference \(r.referenceSpeaker?.name ?? "-") against \(rr.referenceSpeaker?.name ?? "-")")
        }
        for s in layout.toneOrder {
            guard let a = r.analysis(for: s), let b = rr.analysis(for: s) else { m.flips += 1; continue }
            if a.missing != b.missing { m.flips += 1; m.failures.append("\(label): \(s.name) flips"); continue }
            guard let aa = a.arrivalMs, let ba = b.arrivalMs, let al = a.levelDb, let bl = b.levelDb else { continue }
            if s == .lfe {
                m.maxSubArrivalMs = max(m.maxSubArrivalMs, abs(aa - ba))
                m.maxSubLevelDb = max(m.maxSubLevelDb, abs(al - bl))
            } else {
                m.maxArrival = max(m.maxArrival, abs(aa - ba) / 1000 * full.sampleRate)
                m.maxLevel = max(m.maxLevel, abs(al - bl))
            }
        }
        m.score = SoundCheckRoomScore.score(r, room: room, seq: full, leadSamples: firstLead, label: label + " merged")
        m.failures += m.score.failures
        return m
    }

    /// A speaker missed in the first take (a 5.1 speaker in every room of the suite, the 5.1 subwoofer at every
    /// RT60, and a speaker and the subwoofer of 2.0 and 7.1 in the middle room) is plugged in and re-tested
    /// alone with the reference replayed, and the merge equals
    /// a full re-run within the suite's tolerances: the same speakers heard, arrivals within 1 sample, levels
    /// within 0.5 dB, and the merged result meets the suite's tolerances against the room itself.
    func testAMergedRetestEqualsAFullRerunInEveryRoom() {
        struct Job { var name: String; var layout: SpeakerLayout; var rt60: Double; var snr: Double; var sub: Bool; var seed: UInt64 }
        var jobs: [Job] = []
        var seed: UInt64 = 3_001
        // 5.1: a speaker in every room, the subwoofer at every RT60 at 25 dB; 2.0 and 7.1 in the middle room
        // (RT60 0.6 s, 25 dB). Fewer rooms than the live test, to keep the suite's time down.
        for (name, layout) in SoundCheckRoomSuiteTests.layouts {
            for rt in SoundCheckRoomSuiteTests.rt60s { for snr in SoundCheckRoomSuiteTests.snrs {
                for sub in layout.speakers.contains(.lfe) ? [false, true] : [false]
                    where (name == "5.1" && (!sub || snr == 25)) || (rt == 0.6 && snr == 25) {
                    jobs.append(Job(name: name, layout: layout, rt60: rt, snr: snr, sub: sub, seed: seed)); seed += 1
                }
            } }
        }
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var all: [MergeMetrics]
            init(_ n: Int) { all = [MergeMetrics](repeating: MergeMetrics(), count: n) }
            func set(_ i: Int, _ m: MergeMetrics) { lock.lock(); all[i] = m; lock.unlock() }
        }
        let box = Box(jobs.count)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
            let j = jobs[i]
            let label = "\(j.name) RT\(j.rt60) SNR\(Int(j.snr)) \(j.sub ? "subwoofer" : "speaker")"
            box.set(i, Self.mergeRun(layout: j.layout, rt60: j.rt60, snr: j.snr, missing: { rng, layout in
                if j.sub { return .lfe }
                let mains = layout.toneOrder.filter { $0 != .lfe }
                return mains[Int(rng.next() % UInt64(mains.count))]
            }, seed: j.seed, label: label))
        }
        var all = MergeMetrics()
        for m in box.all { all.merge(m) }
        func f(_ x: Double) -> String { String(format: "%.3f", x) }
        print("MERGE | runs \(all.runs) | flips against a full re-run \(all.flips) | worst arrival \(f(all.maxArrival)) samples | worst level \(f(all.maxLevel)) dB | subwoofer: worst arrival \(f(all.maxSubArrivalMs)) ms, worst level \(f(all.maxSubLevelDb)) dB (reported, as the room suite reports the subwoofer) | merged against the room: worst arrival \(f(all.score.maxArrivalSamples)) samples, worst level \(f(all.score.maxLevelDb)) dB |")
        XCTAssertEqual(all.runs, jobs.count)
        XCTAssertEqual(all.flips, 0)
        XCTAssertLessThanOrEqual(all.maxArrival, Self.arrivalToleranceSamples)
        XCTAssertLessThanOrEqual(all.maxLevel, Self.levelToleranceDb)
        XCTAssertLessThanOrEqual(all.score.maxArrivalSamples, Self.arrivalToleranceSamples)
        XCTAssertLessThanOrEqual(all.score.maxLevelDb, Self.levelToleranceDb)
        XCTAssertEqual(all.score.falselyHeard, 0)
        XCTAssertEqual(all.score.falselyMissing, 0)
        XCTAssertTrue(all.failures.isEmpty, all.failures.prefix(12).joined(separator: "\n"))
    }

    /// The merge refuses takes that cannot be lined up: a full take as the re-test (no replayed reference), a
    /// reference the first take did not hear, another layout.
    func testMergeNeedsTheReplayedReferenceHeardInBothTakes() throws {
        let full = try XCTUnwrap(SoundCheckSequence(layout: .stereo, profile: .standard))
        var rng = SoundCheckRoomRNG(64)
        let room = SoundCheckSyntheticRoom(layout: .stereo, rt60: 0.3, rng: &rng)
        var noLeft = room
        noLeft.gains[.l] = 0
        noLeft.irs[.l] = [0]
        func take(_ seq: SoundCheckSequence, _ r: SoundCheckSyntheticRoom) throws -> Live.Take {
            let rec = r.record(seq, leadSeconds: 0.8, snrDb: 40, noise: .white, rng: &rng, extraTailSeconds: 1)
            return try XCTUnwrap(Self.feed(rec, seq).take)
        }
        let good = try take(full, room)
        let missingLeft = try take(full, noLeft)
        XCTAssertTrue(missingLeft.result.analysis(for: .l)!.missing)
        let retestOnLeft = try take(XCTUnwrap(SoundCheckSequence(retest: [.r], reference: .l, layout: .stereo)), room)
        XCTAssertEqual(retestOnLeft.replayedReference, .l)
        XCTAssertNil(good.merging(good))
        XCTAssertNil(missingLeft.merging(retestOnLeft))
        XCTAssertNotNil(good.merging(retestOnLeft))
        let other = Live.Take(result: retestOnLeft.result, subBandLevelsDb: retestOnLeft.subBandLevelsDb,
                              replayedReference: .l, layout: .fiveOne, anchorMoved: false)
        XCTAssertNil(good.merging(other))
    }

    /// A re-tested speaker still not heard stays missing, the rest keep the first take's results.
    func testARetestThatStillMissesKeepsTheSpeakerMissing() throws {
        let full = try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard))
        var rng = SoundCheckRoomRNG(88)
        let room = SoundCheckSyntheticRoom(layout: .fiveOne, rt60: 0.6, rng: &rng)
        var noRs = room
        noRs.gains[.rs] = 0
        noRs.irs[.rs] = [0]
        func take(_ seq: SoundCheckSequence) throws -> Live.Take {
            let rec = noRs.record(seq, leadSeconds: 1.1, snrDb: 25, noise: .white, rng: &rng, extraTailSeconds: 1)
            return try XCTUnwrap(Self.feed(rec, seq).take)
        }
        let first = try take(full)
        let retest = try take(XCTUnwrap(SoundCheckSequence(retest: [.rs], reference: .l, layout: .fiveOne)))
        let merged = try XCTUnwrap(first.merging(retest))
        XCTAssertTrue(merged.result.analysis(for: .rs)!.missing)
        for s in [Speaker.l, .c, .r, .ls] {
            let a = try XCTUnwrap(merged.result.analysis(for: s)), b = try XCTUnwrap(first.result.analysis(for: s))
            assertClose(a.arrivalMs, b.arrivalMs, 1e-9)
            assertClose(a.levelDb, b.levelDb, 1e-9)
        }
        XCTAssertEqual(merged.result.referenceSpeaker, .l)
    }

    private func f(_ x: Double) -> String { String(format: "%.3f", x) }

    /// Both nil, or both there and within `accuracy`.
    private func assertClose(_ a: Double?, _ b: Double?, _ accuracy: Double, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        switch (a, b) {
        case let (x?, y?): XCTAssertEqual(x, y, accuracy: accuracy, message, file: file, line: line)
        case (nil, nil): break
        default: XCTFail("one is nil: \(String(describing: a)), \(String(describing: b)) \(message)", file: file, line: line)
        }
    }
}
