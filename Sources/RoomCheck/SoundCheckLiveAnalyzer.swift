import Foundation
import Accelerate

// The analysis WHILE the recording runs. Fed microphone samples as they arrive
// (any chunk size), it
//   1. finds the opening sync (the sweep on every channel at once) and anchors
//      the schedule on its peak, past the harmonic distortion that comes before
//      it;
//   2. emits each speaker's provisional result as that slot's search window
//      closes, computed by SoundCheckAnalysis's own reader on the same
//      deconvolution the final analysis uses, so heard, arrival and confidence
//      equal the final's; levels are provisional (against the reference
//      speaker) until the end, where they are against the mean of the heard
//      speakers. The subwoofer waits a slot when the recording has no stretch a
//      whole sweep before the opening sync, where its noise is read from;
//   3. says the take is complete `stopMarginSeconds` after the closing sync's
//      window (never more than 5 s) and hands back the final analysis:
//      SoundCheckAnalysis's result at the live anchor, or at its own anchor
//      when the closing sync is not heard where the opening one said;
//   4. fails fast when the opening sync is not heard inside its window.
// `Take.merging(_:)` folds a re-test of a subset into an earlier take, re-based
// on the replayed reference speaker. Every threshold is a named default
// checked only on synthetic rooms (SoundCheckLiveAnalyzerTests).

public struct SoundCheckLiveAnalyzer: Sendable {
    // MARK: Named defaults (checked on synthetic rooms only)

    /// The take is complete 0.5 s after the closing sync's search window.
    public static let stopMarginSeconds = 0.5
    /// The stop margin is never more than 5 s after the sequence.
    public static let maxStopMarginSeconds = 5.0
    /// The opening sync must start playing within 4 s of the window's start (the
    /// recording's first sample unless the caller names another), after the
    /// sequence's own lead-in. It covers recordings that start up to 3.5 s before
    /// the first sweep. Real playback latency is unmeasured.
    public static let openingSyncLatencyAllowanceSeconds = 4.0
    /// While nothing is due, new samples are deconvolved in blocks of 4096 (about
    /// 85 ms at 48 kHz); a slot's window, the stop and the sync deadline deconvolve at once.
    public static let deconvolutionBlockSamples = 4_096
    /// The subwoofer's result waits 0.25 s after its window, so the zero-phase band
    /// filters and the ±25 ms band level around its peak read the same samples as the final analysis.
    public static let subSettleSeconds = 0.25

    // MARK: Types

    public enum Failure: String, Equatable, Sendable {
        /// The opening sync was not heard inside its window: nothing audible played.
        case openingSyncNotHeard
    }

    public enum Phase: Equatable, Sendable {
        case listeningForSync
        case measuring
        case complete
        case failed(Failure)
    }

    /// One speaker's (or the subwoofer's) result as its slot's window closes.
    public struct Provisional: Equatable, Sendable {
        public let speaker: Speaker
        /// True when the speaker passed the heard and onset tests (the final analysis's own tests).
        public let heard: Bool
        /// Arrival relative to `reference`, ms. Nil when not heard, or while no reference is known.
        public let arrivalMs: Double?
        /// PROVISIONAL: dB against the reference speaker (the subwoofer: its band against the reference's
        /// in the same band). The final result's levels are against the mean of the heard speakers.
        public let provisionalLevelDb: Double?
        /// The speaker arrivals and provisional levels are relative to: the replayed reference in a re-test
        /// when heard, otherwise the first heard speaker (the final analysis's rule).
        public let reference: Speaker?
        public let peakToNoiseDb: Double
        public let onsetDb: Double
        /// 0 to 1, as the final analysis's.
        public let confidence: Double
        /// True for the subwoofer, judged in its own band.
        public let judgedInBand: Bool
        /// How many samples had been recorded when this result was emitted.
        public let emittedAtSample: Int
    }

    /// The final analysis of one take.
    public struct Take: Equatable, Sendable {
        /// SoundCheckAnalysis's result for the take.
        public let result: SoundCheckAnalysisResult
        /// Each heard speaker's (not the subwoofer's) energy in the subwoofer's band, dB against their mean.
        /// The subwoofer's level is against that mean, so a merge can re-base it.
        public let subBandLevelsDb: [Speaker: Double]
        /// The speaker a re-test replayed; nil for a full take.
        public let replayedReference: Speaker?
        public let layout: SpeakerLayout
        /// True when the closing sync was not heard where the opening sync put the schedule and the final
        /// analysis anchored a slot or more away: the provisional results may have named the wrong speakers.
        public let anchorMoved: Bool

        public init(result: SoundCheckAnalysisResult, subBandLevelsDb: [Speaker: Double],
                    replayedReference: Speaker?, layout: SpeakerLayout, anchorMoved: Bool) {
            self.result = result
            self.subBandLevelsDb = subBandLevelsDb
            self.replayedReference = replayedReference
            self.layout = layout
            self.anchorMoved = anchorMoved
        }
    }

    public enum Event: Equatable, Sendable {
        /// The opening sync was heard; the schedule is anchored at this recording sample.
        case openingSyncHeard(anchorSample: Int)
        /// One speaker's slot closed.
        case slot(Provisional)
        /// The take is complete; the recorder can stop.
        case complete(Take)
        case failed(Failure)
    }

    // MARK: State

    public let sequence: SoundCheckSequence
    /// The recording sample the opening sync's window starts at.
    public let windowStartSample: Int
    /// The end of the opening sync's window: the latest deconvolved sample at which the sync may first be
    /// heard (its peak may follow within its harmonics' span).
    public let openingSyncWindowEndSample: Int
    public let stopMarginSamples: Int
    public private(set) var phase: Phase = .listeningForSync
    /// The recording sample the schedule is laid on (`SoundCheckAnalysisResult.latencySamples`).
    public private(set) var anchorSample: Int?
    public private(set) var provisionalResults: [Provisional] = []
    public private(set) var take: Take?

    private let template: SoundCheckAnalysis.Reader
    private var recorded: [Float] = []
    private var conv: [Float] = []
    private var env: [Float] = []
    /// The opening sync's search has looked at deconvolved samples up to here.
    private var searchedTo: Int
    /// A heard point in the opening sync's window whose sync peak may still be ahead.
    private var pendingSync: Int?
    /// Schedule indices that name a speaker (the speakers and the subwoofer), in play order.
    private let emitSlots: [Int]
    private var nextEmit = 0
    private var found: [Int: SoundCheckAnalysis.Found] = [:]
    private var referenceSlot: Int?
    private var preroll: SoundCheckAnalysis.Reader.Noise?
    private var subHasPreroll = true

    /// Nil when the sequence cannot be analysed (no opening sync, or no sweep).
    public init?(sequence: SoundCheckSequence, windowStartSample: Int = 0,
                 syncLatencyAllowanceSeconds: Double = SoundCheckLiveAnalyzer.openingSyncLatencyAllowanceSeconds,
                 stopMarginSeconds: Double = SoundCheckLiveAnalyzer.stopMarginSeconds) {
        let n = sequence.sweep.count
        guard sequence.schedule.first?.kind == .sync, sequence.schedule.last?.kind == .sync,
              let template = SoundCheckAnalysis.Reader(recording: [Float](repeating: 0, count: n + 1),
                                                        sequence: sequence)
        else { return nil }
        let sr = sequence.sampleRate
        self.sequence = sequence
        self.template = template
        self.windowStartSample = max(0, windowStartSample)
        let allowance = Int((max(0, syncLatencyAllowanceSeconds) * sr).rounded())
        let spread = Int((SoundCheckAnalysis.maxArrivalSpreadMs / SoundCheckAnalysis.msPerSecond * sr).rounded())
        self.openingSyncWindowEndSample = self.windowStartSample + allowance + template.offsets[0] + n - 1 + spread
        let margin = min(max(0, stopMarginSeconds), Self.maxStopMarginSeconds)
        self.stopMarginSamples = Int((margin * sr).rounded())
        self.searchedTo = max(n - 1, self.windowStartSample)
        self.emitSlots = sequence.schedule.indices.filter { sequence.schedule[$0].speaker != nil }
    }

    // MARK: Public reads

    public var samplesRecorded: Int { recorded.count }

    /// The recording sample at which the take is complete, once the opening sync was heard.
    public var stopSample: Int? {
        anchorSample.map { closingWindowEnd($0) + stopMarginSamples }
    }

    /// The recorded sample count at which a missing opening sync is declared: the end of its window plus
    /// the search window a peak there needs.
    public var openingSyncFailSample: Int { openingSyncWindowEndSample + guardSamples + 1 }

    /// The end of the closing sync's search window for the schedule anchored at `anchor`.
    public func closingWindowEnd(_ anchor: Int) -> Int {
        template.nominal(sequence.schedule.count - 1, anchor) + template.radius
    }

    // MARK: Feeding

    /// Adds the next microphone samples (mono, at the sequence's rate) and returns what they decided.
    public mutating func append(_ samples: [Float]) -> [Event] {
        guard phase == .listeningForSync || phase == .measuring else { return [] }
        recorded.append(contentsOf: samples)
        var target = recorded.count
        if let stop = stopSample { target = min(target, stop) }
        guard target - conv.count >= Self.deconvolutionBlockSamples || target >= nextDecisionSample else { return [] }
        deconvolve(to: target)
        return advance()
    }

    /// The recorder stopped before the take completed (a timeout or an error): the final analysis of what
    /// was recorded, or the failure when the opening sync was never heard.
    public mutating func finish() -> [Event] {
        guard phase == .listeningForSync || phase == .measuring else { return [] }
        let stop = min(recorded.count, stopSample ?? recorded.count)
        deconvolve(to: stop)
        var events = phase == .listeningForSync ? searchOpeningSync(finishing: true) : []
        guard let anchor = anchorSample else {
            phase = .failed(.openingSyncNotHeard)
            return events + [.failed(.openingSyncNotHeard)]
        }
        let t = finalTake(stop: stop, anchor: anchor)
        take = t
        phase = .complete
        events.append(.complete(t))
        return events
    }

    // MARK: Steps

    private var guardSamples: Int { template.radius + SoundCheckAnalysis.levelHalfWidthSamples + 2 }

    /// The deconvolved length at which something can next be decided.
    private var nextDecisionSample: Int {
        guard let anchor = anchorSample else {
            return pendingSync.map { $0 + syncSpanSamples + guardSamples + 1 } ?? openingSyncFailSample
        }
        if nextEmit < emitSlots.count { return min(closeSample(emitSlots[nextEmit], anchor), stopSample ?? .max) }
        return stopSample ?? .max
    }

    /// The deconvolved length a slot needs before its result equals the final analysis's: its search
    /// window, the level and peak samples after it, the subwoofer's band filters, and, when there is no
    /// noise-only start, the slot's own neighbourhood the noise is then read from.
    private func closeSample(_ k: Int, _ anchor: Int) -> Int {
        let nom = template.nominal(k, anchor)
        let isSub = sequence.schedule[k].kind == .sub
        var close = isSub ? nom + template.radius + Int((Self.subSettleSeconds * sequence.sampleRate).rounded())
                          : nom + guardSamples
        if isSub ? !subHasPreroll : preroll == nil { close = max(close, nom + sequence.slotPitchSamples + 1) }
        return close
    }

    private mutating func advance() -> [Event] {
        var events: [Event] = []
        if phase == .listeningForSync {
            events += searchOpeningSync()
            if anchorSample == nil {
                if pendingSync == nil, conv.count >= openingSyncFailSample {
                    phase = .failed(.openingSyncNotHeard)
                    events.append(.failed(.openingSyncNotHeard))
                }
                return events
            }
        }
        guard let anchor = anchorSample else { return events }
        while nextEmit < emitSlots.count, conv.count >= closeSample(emitSlots[nextEmit], anchor) {
            let p = provisional(slot: emitSlots[nextEmit], anchor: anchor)
            provisionalResults.append(p)
            events.append(.slot(p))
            nextEmit += 1
        }
        if let stop = stopSample, conv.count >= stop {
            let t = finalTake(stop: stop, anchor: anchor)
            take = t
            phase = .complete
            events.append(.complete(t))
        }
        return events
    }

    /// The samples from the first heard point of the opening sync to its own peak at the latest: a sweep's
    /// harmonic distortion lands before its peak (up to the 5th harmonic, SoundCheckAnalysis's clearance), and
    /// stands far enough over the deconvolved noise to pass the heard test first.
    private var syncSpanSamples: Int { template.clearance + template.radius }

    /// Looks for the opening sync in the deconvolved samples whose search window is complete, in stretches
    /// of one search radius on a fixed grid (so the chunk sizes never change the answer). The first stretch
    /// whose loudest point is heard (SoundCheckAnalysis's heard and onset tests on the opening sync's slot)
    /// may be the sync's harmonics, so the anchor waits for the loudest point within `syncSpanSamples` after
    /// it, the sync's own peak, and is laid on that peak's first arrival.
    private mutating func searchOpeningSync(finishing: Bool = false) -> [Event] {
        let settled = conv.count - guardSamples - 1
        let c0 = template.offsets[0] + template.n - 1
        while true {
            if let q = pendingSync {
                let through = q + syncSpanSamples
                guard settled >= through || finishing else { return [] }
                pendingSync = nil
                let end = min(through, env.count - 1)
                var p = q
                for i in q...max(q, end) where env[i] > env[p] { p = i }
                let reader = prefixReader()
                let f = reader.find(slot: 0, at: p - c0, preroll: reader.prerollNoise(p - c0))
                let anchor = f.peakIndex - c0
                guard f.heard, anchor >= 0 else { continue }
                anchorSample = anchor
                preroll = reader.prerollNoise(anchor)
                subHasPreroll = reader.preroll(anchor, margin: template.n) != nil
                phase = .measuring
                return [.openingSyncHeard(anchorSample: anchor)]
            }
            let upper = min(settled, openingSyncWindowEndSample)
            guard searchedTo <= upper else { return [] }
            var end = searchedTo + template.radius - 1
            if end > upper {
                // Only the window's last, shorter stretch is read before it is whole.
                guard settled >= openingSyncWindowEndSample else { return [] }
                end = upper
            }
            var q = searchedTo
            var v: Float = -1
            for i in searchedTo...end where env[i] > v { v = env[i]; q = i }
            searchedTo = end + 1
            guard cheapOnsetPasses(q) else { continue }
            let reader = prefixReader()
            if reader.find(slot: 0, at: q - c0, preroll: reader.prerollNoise(q - c0)).heard { pendingSync = q }
        }
    }

    /// The onset test alone, on the stretch's loudest point: a cheap filter before the full test.
    private func cheapOnsetPasses(_ q: Int) -> Bool {
        let lo = max(0, q - template.radius)
        return template.onsetDb(peak: Double(env[q]), windowStart: lo, magnitude: env,
                                ms: SoundCheckAnalysis.onsetWindowMs) >= SoundCheckAnalysis.onsetThresholdDb
    }

    private func prefixReader() -> SoundCheckAnalysis.Reader {
        SoundCheckAnalysis.Reader(template: template, recording: recorded, conv: conv, env: env)
    }

    private mutating func provisional(slot k: Int, anchor: Int) -> Provisional {
        let reader = prefixReader()
        let isSub = sequence.schedule[k].kind == .sub
        let f: SoundCheckAnalysis.Found? = isSub
            ? SoundCheckAnalysis.SubBand(reader: reader, L: anchor)?.find(slot: k)
            : reader.find(slot: k, at: anchor, preroll: preroll)
        found[k] = f
        if referenceSlot == nil { referenceSlot = currentReference() }
        let speaker = sequence.schedule[k].speaker!
        var arrival: Double?
        var level: Double?
        if let f, f.heard, let ref = referenceSlot, let rf = found[ref] {
            arrival = (f.lag - rf.lag) / sequence.sampleRate * SoundCheckAnalysis.msPerSecond
            if !isSub {
                level = f.levelDb - rf.levelDb
            } else if ref == k {
                level = 0
            } else {
                level = f.levelDb - Self.bandLevelDb(conv: conv, peak: rf.peakIndex, sequence: sequence)
            }
        }
        return Provisional(
            speaker: speaker, heard: f?.heard ?? false, arrivalMs: arrival, provisionalLevelDb: level,
            reference: referenceSlot.flatMap { sequence.schedule[$0].speaker },
            peakToNoiseDb: f?.snrDb ?? 0, onsetDb: f?.onsetDb ?? 0,
            confidence: (f?.heard ?? false)
                ? min(1, max(0, f!.snrDb / SoundCheckAnalysis.fullConfidenceDb)) : 0,
            judgedInBand: isSub, emittedAtSample: recorded.count)
    }

    /// The final analysis's reference rule over the slots closed so far: the replayed reference if heard,
    /// else the first heard speaker, else a heard subwoofer. Nil while a slot that rule reads is still open.
    private func currentReference() -> Int? {
        let schedule = sequence.schedule
        if let want = sequence.retestReference, let k = schedule.indices.first(where: { schedule[$0].speaker == want }) {
            guard let f = found[k] else { return nil }
            if f.heard { return k }
        }
        for kind in [SoundCheckSequence.SlotKind.speaker, .sub] {
            for k in schedule.indices where schedule[k].kind == kind {
                guard emitSlots.prefix(nextEmit + 1).contains(k) else { return nil }
                if found[k]?.heard == true { return k }
            }
        }
        return nil
    }

    // MARK: Final

    private func finalTake(stop: Int, anchor: Int) -> Take {
        let n = template.n
        let rec = Array(recorded.prefix(stop))
        // The batch analysis deconvolves the whole recording, so its output runs one inverse filter past
        // the last sample (the recording continued by zeros): the same here.
        var c = Array(conv.prefix(stop))
        c += Self.deconvolve(rec, from: stop, to: stop + sequence.inverseFilter.count - 1,
                             inverse: sequence.inverseFilter)
        var e = [Float](repeating: 0, count: c.count)
        vDSP_vabs(c, 1, &e, 1, vDSP_Length(c.count))
        let reader = SoundCheckAnalysis.Reader(template: template, recording: rec, conv: c, env: e)
        var L = anchor
        var onSync = rec.count > n && reader.syncsHeard(at: anchor)
        var moved = false
        if !onSync {
            let a = reader.anchor()
            if a.onSync {
                L = a.L
                onSync = true
                moved = abs(a.L - anchor) > sequence.slotPitchSamples / 2
            }
        }
        let result = reader.result(at: L, anchoredOnSync: onSync, referenceSpeaker: sequence.retestReference)
        // Each heard speaker's band level, from the same peaks the result read.
        let pre = reader.prerollNoise(L)
        var bands: [Speaker: Double] = [:]
        for k in sequence.schedule.indices where sequence.schedule[k].kind == .speaker {
            let f = reader.find(slot: k, at: L, preroll: pre)
            if f.heard, let s = sequence.schedule[k].speaker {
                bands[s] = Self.bandLevelDb(conv: c, peak: f.peakIndex, sequence: sequence)
            }
        }
        let mean = bands.isEmpty ? 0 : bands.values.reduce(0, +) / Double(bands.count)
        return Take(result: result, subBandLevelsDb: bands.mapValues { $0 - mean },
                    replayedReference: sequence.retestReference, layout: sequence.layout, anchorMoved: moved)
    }

    // MARK: DSP helpers

    private mutating func deconvolve(to target: Int) {
        guard target > conv.count else { return }
        let block = Self.deconvolve(recorded, from: conv.count, to: target, inverse: sequence.inverseFilter)
        var mag = [Float](repeating: 0, count: block.count)
        vDSP_vabs(block, 1, &mag, 1, vDSP_Length(block.count))
        conv += block
        env += mag
    }

    /// `RoomDSP.fftConvolve(source, inverse)[a..<b]`, with `source` zero outside its own samples, from
    /// only the samples those outputs read.
    static func deconvolve(_ source: [Float], from a: Int, to b: Int, inverse: [Float]) -> [Float] {
        let m = inverse.count
        guard b > a, m > 0 else { return [] }
        let segStart = a - (m - 1)
        var seg = [Float](repeating: 0, count: b - segStart)
        let lo = max(segStart, 0), hi = min(b, source.count)
        if hi > lo { seg.replaceSubrange((lo - segStart)..<(hi - segStart), with: source[lo..<hi]) }
        let y = RoomDSP.fftConvolve(seg, inverse)
        guard y.count >= m - 1 + (b - a) else { return [Float](repeating: 0, count: b - a) }
        return Array(y[(m - 1)..<(m - 1 + b - a)])
    }

    /// One speaker's energy in the subwoofer's band around its peak: the per-peak reading
    /// `SoundCheckAnalysis.SubBand.speakersBandDb` averages (a test pins the two equal).
    static func bandLevelDb(conv: [Float], peak p: Int, sequence: SoundCheckSequence) -> Double {
        let sr = sequence.sampleRate
        let half = Int(SoundCheckAnalysis.subLevelHalfWindowMs / SoundCheckAnalysis.msPerSecond * sr)
        let pad = 4 * half
        let lo = max(0, p - pad), hi = min(conv.count, p + pad)
        guard hi > lo else { return -300 }
        let seg = SoundCheckAnalysis.zeroPhaseLowpass(Array(conv[lo..<hi]), cutoff: SoundCheckAnalysis.subBandHz,
                                                      sampleRate: sr)
        return SoundCheckAnalysis.bandEnergyDb(seg, around: p - lo, half: half, sequence: sequence, lowpassed: true)
    }
}

// MARK: - Re-test merge

extension SoundCheckLiveAnalyzer.Take {
    /// This take with `retest` (a re-test of a subset, which replayed a reference speaker) folded in. The
    /// re-test's results are re-based on the replayed reference: its arrival and level in this take, and
    /// for the subwoofer its band level. Re-tested speakers take the re-test's verdict (heard or still not
    /// heard); every other speaker keeps this take's. Then, as a full run reports them, levels are against
    /// the mean of the heard speakers (the subwoofer's against theirs in its band) and arrivals against the
    /// first heard speaker.
    /// Nil when the two takes do not line up: another layout, no replayed reference, the reference is the
    /// subwoofer, or it was not heard in both takes.
    public func merging(_ retest: SoundCheckLiveAnalyzer.Take) -> SoundCheckLiveAnalyzer.Take? {
        guard retest.layout == layout, let ref = retest.replayedReference, ref != .lfe,
              retest.result.referenceSpeaker == ref,
              let e = result.analysis(for: ref), !e.missing, let ea = e.arrivalMs, let el = e.levelDb,
              let r = retest.result.analysis(for: ref), !r.missing, let ra = r.arrivalMs, let rl = r.levelDb
        else { return nil }
        let arrivalShift = ea - ra
        let levelShift = el - rl
        let bandShift = (subBandLevelsDb[ref] ?? 0) - (retest.subBandLevelsDb[ref] ?? 0)
        let retested = retest.result.speakers.map(\.speaker).filter { $0 != ref }

        // In this take's frame: arrivals against its reference, levels against its heard mean.
        var rows = result.speakers
        for s in retested where !rows.contains(where: { $0.speaker == s }) {
            if let a = retest.result.analysis(for: s) { rows.append(a) }
        }
        var bands = subBandLevelsDb
        for (i, row) in rows.enumerated() where retested.contains(row.speaker) {
            guard let a = retest.result.analysis(for: row.speaker) else { continue }
            bands[row.speaker] = nil
            guard !a.missing, let arrival = a.arrivalMs, let level = a.levelDb else {
                rows[i] = a
                continue
            }
            rows[i] = Self.row(a, arrivalMs: arrival + arrivalShift,
                               levelDb: level + (a.judgedInBand ? bandShift : levelShift))
            if !a.judgedInBand, let b = retest.subBandLevelsDb[row.speaker] { bands[row.speaker] = b + bandShift }
        }

        // As a full run reports them.
        let heardMains = rows.filter { !$0.missing && !$0.judgedInBand }
        let levelMean = heardMains.isEmpty ? 0
            : heardMains.compactMap(\.levelDb).reduce(0, +) / Double(heardMains.count)
        let bandValues = heardMains.compactMap { bands[$0.speaker] }
        let bandMean = bandValues.isEmpty ? 0 : bandValues.reduce(0, +) / Double(bandValues.count)
        let newRef = heardMains.first?.speaker ?? rows.first(where: { !$0.missing })?.speaker
        let refArrival = newRef.flatMap { s in rows.first { $0.speaker == s }?.arrivalMs } ?? 0
        rows = rows.map { row in
            guard !row.missing, let a = row.arrivalMs, let l = row.levelDb else { return row }
            return Self.row(row, arrivalMs: a - refArrival, levelDb: l - (row.judgedInBand ? bandMean : levelMean))
        }
        var merged = SoundCheckAnalysisResult(referenceSpeaker: newRef, speakers: rows)
        merged.anchoredOnSync = result.anchoredOnSync && retest.result.anchoredOnSync
        merged.syncs = result.syncs
        merged.phoneMovedCm = [result.phoneMovedCm, retest.result.phoneMovedCm].compactMap { $0 }.max()
        merged.sameSource = SoundCheckAnalysis.sameSource(rows.filter { !$0.missing && !$0.judgedInBand })
        merged.roomRt60Seconds = result.roomRt60Seconds ?? retest.result.roomRt60Seconds
        merged.latencySamples = result.latencySamples
        var keptBands: [Speaker: Double] = [:]
        for row in heardMains { if let b = bands[row.speaker] { keptBands[row.speaker] = b - bandMean } }
        return SoundCheckLiveAnalyzer.Take(result: merged, subBandLevelsDb: keptBands,
                                           replayedReference: replayedReference, layout: layout,
                                           anchorMoved: anchorMoved || retest.anchorMoved)
    }

    private static func row(_ a: SoundCheckSpeakerAnalysis, arrivalMs: Double, levelDb: Double) -> SoundCheckSpeakerAnalysis {
        var out = SoundCheckSpeakerAnalysis(
            speaker: a.speaker, arrivalMs: arrivalMs, levelDb: levelDb, peakToNoiseDb: a.peakToNoiseDb,
            confidence: a.confidence, missing: a.missing, rt60Seconds: a.rt60Seconds, bandedDecay: a.bandedDecay)
        out.onsetDb = a.onsetDb
        out.judgedInBand = a.judgedInBand
        return out
    }
}

// MARK: - A reader over a deconvolution made elsewhere

extension SoundCheckAnalysis.Reader {
    /// `template`'s schedule bookkeeping over `conv` (and its magnitude `env`), the deconvolution of
    /// `recording` the live analyzer built block by block.
    init(template: SoundCheckAnalysis.Reader, recording: [Float], conv: [Float], env: [Float]) {
        self.recording = recording
        self.sequence = template.sequence
        self.n = template.n
        self.sr = template.sr
        self.conv = conv
        self.env = env
        self.offsets = template.offsets
        self.radius = template.radius
        self.clearance = template.clearance
    }
}
