import Foundation
import Accelerate

// Reads one mono recording of a `SoundCheckSequence`.
// Deconvolution, convolution, filters and decay analysis are RoomDSP's; this
// file finds peaks and does the bookkeeping (no FFT of its own). No clock sync
// is needed: every result is relative to the reference speaker's own arrival
// minus its scheduled offset, so a constant recording latency drops out.
//
// Measured on synthetic rooms in SoundCheckRoomSuiteTests:
// - the labels are anchored on the two all-channel sync sweeps: the one
//   alignment of the whole schedule that hears both syncs; a shift by one slot
//   always loses a sync.
// - a speaker is heard only if its peak stands 20 dB over the noise-only start
//   AND 20 dB over the 20 ms before its window (the onset test);
// - its arrival is the earliest peak within 10 dB of the window's loudest
//   (first-arrival rule), refined to a fraction of a sample;
// - its level is the energy over ±12 samples around that peak;
// - the subwoofer is judged in its own band, from its own low sweep;
// - the closing sync measures a phone that moved; arrival and level spreads
//   near zero say every speaker played the same sound.

/// One speaker as measured.
public struct SoundCheckSpeakerAnalysis: Equatable, Sendable {
    public let speaker: Speaker
    /// Arrival minus scheduled offset, relative to the reference speaker, ms. Nil when missing.
    public let arrivalMs: Double?
    /// Level in dB relative to the mean of the heard speakers (the subwoofer: its band against the other
    /// speakers in the same band). Nil when missing.
    public let levelDb: Double?
    /// Impulse-response peak over the median of the deconvolved noise, dB.
    public let peakToNoiseDb: Double
    /// 0 to 1.
    public let confidence: Double
    public let missing: Bool
    /// Broadband T20 reverberation time (RoomDSP.decayStats), when it could be read.
    public let rt60Seconds: Double?
    /// Banded decay (RoomDSP.bandedDecay), when it could be read.
    public let bandedDecay: BandedDecay?
    /// The peak over the median of the 20 ms before its search window (the onset test), dB.
    public var onsetDb: Double = 0
    /// True for the subwoofer, which is judged in its own band from its own low sweep.
    public var judgedInBand: Bool = false
}

public struct SoundCheckAnalysisResult: Equatable, Sendable {
    /// The speaker every arrival is relative to. Nil when no speaker was heard.
    public let referenceSpeaker: Speaker?
    public let speakers: [SoundCheckSpeakerAnalysis]
    /// True when the labels were anchored on both sync sweeps. False when a sync was not heard
    /// (a recording with no sync falls back to the speaker slots alone, which can slip by one slot when
    /// a speaker at either end is silent).
    public var anchoredOnSync: Bool = false
    /// The opening sync, then the closing one, in schedule order.
    public var syncs: [SoundCheckAnalysis.SyncAnalysis] = []
    /// How far the phone moved between the opening and the closing sync, centimetres. Nil unless
    /// both syncs were heard.
    public var phoneMovedCm: Double?
    /// Every heard speaker arrived and sounded the same (a soundbar, or a receiver sending the same
    /// sound to every speaker).
    public var sameSource: Bool = false
    /// The room's broadband RT60 from the closing sync's tail, cut at the noise floor + 5 dB.
    public var roomRt60Seconds: Double?
    /// The anchor, the recording sample the schedule was laid on: the start of the source audio plus the
    /// speakers' acoustic delay, give or take `SoundCheckAnalysis.maxArrivalSpreadMs` (every arrival is
    /// relative, so any such sample gives the same results). Hand it back to
    /// `analyze(recording:sequence:referenceSpeaker:latencySamples:)` to analyse more of the same take.
    /// Nil when nothing was heard.
    public var latencySamples: Int?

    /// The result for `speaker`, or nil when the layout has no such speaker.
    public func analysis(for speaker: Speaker) -> SoundCheckSpeakerAnalysis? {
        speakers.first { $0.speaker == speaker }
    }

    /// The phone moved at least `SoundCheckAnalysis.phoneMovedThresholdCm` between the syncs.
    public var phoneMoved: Bool {
        (phoneMovedCm ?? 0) >= SoundCheckAnalysis.phoneMovedThresholdCm
    }

    /// Heard speakers' distance difference to the reference, metres (negative = nearer). Missing speakers are left out.
    public var relativeDistancesM: [Speaker: Double] {
        var out: [Speaker: Double] = [:]
        for s in speakers {
            if let ms = s.arrivalMs { out[s.speaker] = ms / 1000 * SpeakerLayout.speedOfSound }
        }
        return out
    }

    /// Absolute distances given the reference speaker's distance (the room scan's, or the default
    /// the caller chose). A speaker whose result is not above zero metres is left out, never reported as 0.
    public func distancesM(referenceDistanceM: Double) -> [Speaker: Double] {
        guard referenceDistanceM.isFinite, referenceDistanceM > 0 else { return [:] }
        return relativeDistancesM
            .mapValues { referenceDistanceM + $0 }
            .filter { $0.value > 0 }
    }

    /// Per-speaker alignment delays through `SpeakerLayout.alignmentDelaysMs`.
    public func alignmentDelaysMs(referenceDistanceM: Double) -> [Speaker: Double] {
        SpeakerLayout.alignmentDelaysMs(distancesM: distancesM(referenceDistanceM: referenceDistanceM))
    }
}

public enum SoundCheckAnalysis {
    /// One sync sweep as heard.
    public struct SyncAnalysis: Equatable, Sendable {
        public let heard: Bool
        /// Peak over the noise-only start's median, dB.
        public let peakToNoiseDb: Double
        /// Peak over the 20 ms before its window, dB.
        public let onsetDb: Double
    }

    // MARK: Named defaults (checked on synthetic rooms only)

    /// Arrival differences between speakers up to 30 ms (about 10 m of path) are
    /// searched; the anchor's tolerance around each slot.
    public static let maxArrivalSpreadMs = 30.0
    /// Each slot's peak is searched ±60 ms around where the anchor puts it.
    public static let searchRadiusMs = 60.0
    /// A peak under 20 dB over the deconvolved noise median counts as not heard
    /// (a pure-noise peak sits about 15 to 17 dB over its own median).
    public static let heardThresholdDb = 20.0
    /// The onset test. A peak must also stand 20 dB over the median of the 20 ms
    /// just before its search window, where the previous speaker's echo tail sits.
    public static let onsetThresholdDb = 20.0
    /// The onset test's window, 20 ms.
    public static let onsetWindowMs = 20.0
    /// The subwoofer's onset window, 50 ms.
    public static let subOnsetWindowMs = 50.0
    /// First-arrival rule. The arrival is the earliest peak within 10 dB of the
    /// window's loudest, so a strong early reflection is not taken for the direct sound.
    public static let firstArrivalWithinDb = 10.0
    /// After the first sample over the first-arrival bar, its peak is looked for
    /// in the next 8 samples.
    public static let firstArrivalLookaheadSamples = 8
    /// Level = energy over ±12 samples (±0.25 ms at 48 kHz) around the peak; a
    /// single sample loses up to 1.6 dB when the delay falls between samples.
    public static let levelHalfWidthSamples = 12
    /// Confidence reaches 1 at 40 dB peak to noise.
    public static let fullConfidenceDb = 40.0
    /// The subwoofer is judged on its deconvolved low sweep under 200 Hz.
    public static let subBandHz = 200.0
    /// The subwoofer's level is its energy under `subBandHz` (and over the main
    /// sweep's start) over ±25 ms, against the other speakers' in the same band and window.
    public static let subLevelHalfWindowMs = 25.0
    /// The subwoofer's band is read through an RMS envelope smoothed under 100 Hz.
    public static let subEnvelopeHz = 100.0
    /// After the first point of the subwoofer's envelope over the first-arrival
    /// bar, its hump's top is looked for in the next 10 ms.
    public static let subFirstArrivalLookaheadMs = 10.0
    /// The subwoofer's arrival is the midpoint of the stretch of envelope
    /// within this fraction of the hump's peak. Its envelope has a very flat
    /// top, so a parabola through three near-equal samples, or picking between
    /// two near-equal peaks, can jump by samples on rounding noise. The
    /// midpoint of the top moves smoothly with the envelope.
    public static let subPeakTolerance = 1e-3
    /// The noise-only start ends before the first sweep's harmonics (up to the
    /// 5th: ln 6 sweep-rates) and 10 ms more.
    static let harmonicClearanceOrder = 6.0
    static let harmonicClearanceExtraSeconds = 0.010
    /// Smallest noise window, in samples, before the slot's own neighbourhood is used.
    static let minNoiseWindow = 1_024
    /// A decay is read from 5 ms before the arrival.
    static let decayPrerollSeconds = 0.005
    /// A speaker's own decay is read only from at least 0.5 s of clean window;
    /// otherwise it gets the room's, from the closing sync's tail.
    public static let minOwnDecaySeconds = 0.5
    /// A phone that moved 15 cm or more between the syncs is said to have moved.
    public static let phoneMovedThresholdCm = 15.0
    /// Movement is searched up to ±5 ms (about 1.7 m).
    public static let movementMaxLagMs = 5.0
    /// The syncs are compared over 40 ms from 5 ms before the opening sync's
    /// first arrival.
    static let movementWindowMs = 40.0
    static let movementLeadMs = 5.0
    /// 'Every speaker the same' needs at least 3 heard speakers (2.0 with equal
    /// arrivals is normal: a soundbar, or a receiver playing the same sound everywhere)...
    public static let sameSourceMinSpeakers = 3
    /// ...whose arrivals all lie within 0.1 ms...
    public static let sameSourceArrivalSpreadMs = 0.1
    /// ...and whose levels all lie within 0.5 dB.
    public static let sameSourceLevelSpreadDb = 0.5
    /// Centimetres in a metre (unit conversion).
    static let cmPerM = 100.0
    /// Milliseconds in a second (unit conversion).
    static let msPerSecond = 1000.0

    // MARK: Entry

    /// Analyses `recording` (mono, at `sequence.sampleRate`). The recording may start any time before
    /// the first sweep; its start does not need to line up with the playback's.
    public static func analyze(recording: [Float], sequence: SoundCheckSequence,
                               referenceSpeaker: Speaker? = nil) -> SoundCheckAnalysisResult {
        analyze(recording: recording, sequence: sequence, referenceSpeaker: referenceSpeaker, latencySamples: nil)
    }

    /// As `analyze(recording:sequence:referenceSpeaker:)`, with the anchor given, as an earlier analysis of
    /// the same take found it (`SoundCheckAnalysisResult.latencySamples`). Nil finds it.
    public static func analyze(recording: [Float], sequence: SoundCheckSequence,
                               referenceSpeaker: Speaker? = nil,
                               latencySamples: Int?) -> SoundCheckAnalysisResult {
        let reader = Reader(recording: recording, sequence: sequence)
        guard let reader else { return allMissing(sequence) }
        let anchor = latencySamples.map { (L: $0, onSync: reader.syncsHeard(at: $0)) } ?? reader.anchor()
        return reader.result(at: anchor.L, anchoredOnSync: anchor.onSync,
                             referenceSpeaker: referenceSpeaker ?? sequence.retestReference)
    }

    static func allMissing(_ sequence: SoundCheckSequence) -> SoundCheckAnalysisResult {
        SoundCheckAnalysisResult(referenceSpeaker: nil, speakers: sequence.slots.map {
            SoundCheckSpeakerAnalysis(speaker: $0.speaker, arrivalMs: nil, levelDb: nil,
                                      peakToNoiseDb: 0, confidence: 0, missing: true,
                                      rt60Seconds: nil, bandedDecay: nil,
                                      judgedInBand: $0.speaker == .lfe)
        })
    }

    // MARK: Reader

    /// One slot as found at an anchor.
    struct Found {
        var heard: Bool
        var peakIndex: Int
        /// Sub-sample position minus the slot's nominal index.
        var lag: Double
        var snrDb: Double
        var onsetDb: Double
        /// 10·log10 of the ±12-sample energy (main) or the calibrated band energy (sub).
        var levelDb: Double
    }

    /// The deconvolved recording and everything that depends only on it.
    struct Reader {
        let recording: [Float]
        let sequence: SoundCheckSequence
        let n: Int
        let sr: Double
        let conv: [Float]
        let env: [Float]
        let offsets: [Int]
        let radius: Int
        let clearance: Int

        init?(recording: [Float], sequence: SoundCheckSequence) {
            let n = sequence.sweep.count
            guard recording.count > n else { return nil }
            // One deconvolution of the whole recording (RoomDSP). Index p + n - 1 holds a sweep that started at p.
            let conv = RoomDSP.fftConvolve(recording, sequence.inverseFilter)
            guard !conv.isEmpty else { return nil }
            var env = [Float](repeating: 0, count: conv.count)
            vDSP_vabs(conv, 1, &env, 1, vDSP_Length(conv.count))
            self.recording = recording
            self.sequence = sequence
            self.n = n
            self.sr = sequence.sampleRate
            self.conv = conv
            self.env = env
            self.offsets = sequence.schedule.map { sequence.startSample(of: $0) }
            self.radius = max(1, Int((searchRadiusMs / msPerSecond * sequence.sampleRate).rounded()))
            let rate = sequence.sweepSeconds / log(sequence.endHz / sequence.startHz)
            self.clearance = Int(((rate * log(harmonicClearanceOrder)) + harmonicClearanceExtraSeconds)
                                 * sequence.sampleRate)
        }

        func nominal(_ k: Int, _ L: Int) -> Int { L + offsets[k] + n - 1 }

        /// The noise-only start of the deconvolved recording at anchor `L`: from the first full
        /// deconvolution to `margin` samples before the opening sync's window (by default its harmonics).
        /// Nil when shorter than `minNoiseWindow`.
        func preroll(_ L: Int, margin: Int? = nil) -> Range<Int>? {
            let lo = n - 1, hi = min(env.count, nominal(0, L) - (margin ?? clearance) - radius)
            return hi - lo >= minNoiseWindow ? lo..<hi : nil
        }

        /// The anchor: the alignment of the whole schedule (syncs and speakers) that hears most. A shift
        /// by one slot loses a whole sync, so when both syncs are heard there it is the true one. When they
        /// are not, the speaker slots alone decide, and the result says so.
        func anchor() -> (L: Int, onSync: Bool) {
            let tol = max(1, Int((maxArrivalSpreadMs / msPerSecond * sr).rounded()))
            let near = SoundCheckAnalysis.slidingMax(env, radius: tol)
            let kinds = sequence.schedule.map(\.kind)
            let all = best(near, slots: kinds.indices.filter { kinds[$0] != .sub })
            if syncsHeard(at: all) { return (all, true) }
            let speakers = kinds.indices.filter { kinds[$0] == .speaker }
            return (speakers.isEmpty ? all : best(near, slots: speakers), false)
        }

        /// First L that maximises Σ near[nominal(k, L)] over `slots`.
        private func best(_ near: [Float], slots: [Int]) -> Int {
            let count = recording.count
            var score = [Float](repeating: 0, count: count)
            for k in slots {
                let c = offsets[k] + n - 1
                let m = min(count, near.count - c)
                guard m > 0 else { continue }
                near.withUnsafeBufferPointer { nb in
                    score.withUnsafeMutableBufferPointer { sb in
                        vDSP_vadd(nb.baseAddress! + c, 1, sb.baseAddress!, 1, sb.baseAddress!, 1, vDSP_Length(m))
                    }
                }
            }
            var bestL = 0
            var bestScore: Float = -1
            for L in 0..<count where score[L] > bestScore { bestScore = score[L]; bestL = L }
            return bestL
        }

        func syncsHeard(at L: Int) -> Bool {
            let syncs = sequence.schedule.indices.filter { sequence.schedule[$0].kind == .sync }
            let pre = prerollNoise(L)
            return !syncs.isEmpty && syncs.allSatisfy { find(slot: $0, at: L, preroll: pre).heard }
        }

        typealias Noise = (median: Double, power: Double)

        /// Noise median and mean power of the noise-only start at `L` (see `preroll`), or nil.
        func prerollNoise(_ L: Int, margin: Int? = nil, signal: [Float]? = nil, magnitude: [Float]? = nil) -> Noise? {
            preroll(L, margin: margin).map { stats(signal ?? conv, magnitude ?? env, $0) }
        }

        /// Noise median and mean power for slot `k` at `L`: the noise-only start when there is one, else the
        /// slot's own neighbourhood (after the window, or before it when the recording ends first).
        func noise(slot k: Int, at L: Int, in signal: [Float], magnitude: [Float], preroll pre: Noise?) -> Noise {
            if let pre { return pre }
            let nom = nominal(k, L)
            var lo = nom + radius + 1
            var hi = min(magnitude.count, nom + sequence.slotPitchSamples)
            if hi - lo < minNoiseWindow {
                hi = max(0, nom - radius)
                lo = max(0, hi - sequence.slotPitchSamples)
            }
            guard hi - lo >= 1, lo >= 0, hi <= magnitude.count else { return (0, 0) }
            return stats(signal, magnitude, lo..<hi)
        }

        private func stats(_ signal: [Float], _ magnitude: [Float], _ r: Range<Int>) -> (median: Double, power: Double) {
            var power: Float = 0
            signal.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + r.lowerBound, 1, &power, vDSP_Length(r.count)) }
            return (SoundCheckAnalysis.median(magnitude[r]), Double(power))
        }

        /// A sync or speaker slot (main sweep) at anchor `L`.
        func find(slot k: Int, at L: Int, preroll pre: Noise?) -> Found {
            let nom = nominal(k, L)
            let lo = max(0, nom - radius), hi = min(env.count - 1, nom + radius)
            guard lo <= hi else {
                return Found(heard: false, peakIndex: nom, lag: 0, snrDb: 0, onsetDb: 0, levelDb: -300)
            }
            var pi = lo
            var pv: Float = 0
            for i in lo...hi where env[i] > pv { pv = env[i]; pi = i }
            // First arrival: the earliest peak within `firstArrivalWithinDb` of the loudest.
            let bar = pv * Float(pow(10, -firstArrivalWithinDb / 20))
            if let first = (lo...pi).first(where: { env[$0] >= bar }) {
                var j = first
                var v = env[first]
                for i in first...min(pi, first + firstArrivalLookaheadSamples) where env[i] > v { v = env[i]; j = i }
                pi = j
                pv = v
            }
            let noise = noise(slot: k, at: L, in: conv, magnitude: env, preroll: pre)
            let snr = SoundCheckAnalysis.db(Double(pv), over: noise.median)
            let onset = onsetDb(peak: Double(pv), windowStart: lo, magnitude: env, ms: onsetWindowMs)
            var e = 0.0
            for i in max(0, pi - levelHalfWidthSamples)...min(conv.count - 1, pi + levelHalfWidthSamples) {
                e += Double(conv[i]) * Double(conv[i])
            }
            return Found(heard: snr >= heardThresholdDb && onset >= onsetThresholdDb, peakIndex: pi,
                         lag: SoundCheckAnalysis.parabolic(env, pi) - Double(nom), snrDb: snr, onsetDb: onset,
                         levelDb: 10 * log10(max(e, 1e-30)))
        }

        func onsetDb(peak: Double, windowStart lo: Int, magnitude: [Float], ms: Double) -> Double {
            let hi = lo, from = max(0, hi - Int(ms / msPerSecond * sr))
            guard hi - from > 16 else { return SoundCheckAnalysis.unbounded }
            return SoundCheckAnalysis.db(peak, over: SoundCheckAnalysis.median(magnitude[from..<hi]))
        }

        // MARK: Result

        func result(at L: Int, anchoredOnSync: Bool, referenceSpeaker: Speaker?) -> SoundCheckAnalysisResult {
            let schedule = sequence.schedule
            let pre = prerollNoise(L)
            var found: [Int: Found] = [:]
            for k in schedule.indices where schedule[k].kind != .sub { found[k] = find(slot: k, at: L, preroll: pre) }
            let subBand = SubBand(reader: self, L: L)
            for k in schedule.indices where schedule[k].kind == .sub { found[k] = subBand?.find(slot: k) }

            let speakerIdx = schedule.indices.filter { schedule[$0].kind == .speaker }
            let subIdx = schedule.indices.filter { schedule[$0].kind == .sub }
            let syncIdx = schedule.indices.filter { schedule[$0].kind == .sync }
            func heard(_ k: Int) -> Bool { found[k]?.heard ?? false }

            // Reference: the asked one if heard, else the first heard speaker, else a heard subwoofer.
            let ref: Int? = {
                if let want = referenceSpeaker, let k = schedule.indices.first(where: { schedule[$0].speaker == want }),
                   heard(k) { return k }
                return speakerIdx.first(where: heard) ?? subIdx.first(where: heard)
            }()
            let syncs = syncIdx.map {
                SyncAnalysis(heard: heard($0), peakToNoiseDb: found[$0]?.snrDb ?? 0, onsetDb: found[$0]?.onsetDb ?? 0)
            }
            var out = SoundCheckAnalysis.allMissing(sequence)
            out.anchoredOnSync = anchoredOnSync
            out.syncs = syncs
            guard let ref, let refFound = found[ref] else { return out }

            // Levels: speakers against their mean; the subwoofer's band against theirs in the same band.
            let heardSpeakers = speakerIdx.filter(heard)
            let meanDb = heardSpeakers.isEmpty ? 0
                : heardSpeakers.map { found[$0]!.levelDb }.reduce(0, +) / Double(heardSpeakers.count)
            let speakersBandDb = subBand?.speakersBandDb(heardSpeakers.map { found[$0]!.peakIndex })

            // Decay: the room's from the closing sync's tail; each speaker's own when its window is long enough.
            let roomDecay = syncIdx.last.flatMap {
                heard($0) ? decay(from: found[$0]!.peakIndex, to: recording.count, L: L, slot: $0, preroll: pre) : nil
            }

            var speakers: [SoundCheckSpeakerAnalysis] = []
            for k in schedule.indices {
                guard let speaker = schedule[k].speaker else { continue }
                let isSub = schedule[k].kind == .sub
                guard let f = found[k], f.heard else {
                    var missing = SoundCheckSpeakerAnalysis(
                        speaker: speaker, arrivalMs: nil, levelDb: nil, peakToNoiseDb: found[k]?.snrDb ?? 0,
                        confidence: 0, missing: true, rt60Seconds: nil, bandedDecay: nil)
                    missing.onsetDb = found[k]?.onsetDb ?? 0
                    missing.judgedInBand = isSub
                    speakers.append(missing)
                    continue
                }
                let level: Double = isSub
                    ? f.levelDb - (speakersBandDb ?? f.levelDb)
                    : f.levelDb - meanDb
                var decayStats: (rt60: Double?, banded: BandedDecay?) = (roomDecay?.rt60, roomDecay?.banded)
                if !isSub {
                    let next = k + 1 < schedule.count ? nominal(k + 1, L) - radius - clearance : recording.count
                    if Double(next - f.peakIndex) / sr >= minOwnDecaySeconds,
                       let own = decay(from: f.peakIndex, to: next, L: L, slot: k, preroll: pre) {
                        decayStats = (own.rt60 ?? roomDecay?.rt60, own.banded ?? roomDecay?.banded)
                    }
                }
                var a = SoundCheckSpeakerAnalysis(
                    speaker: speaker,
                    arrivalMs: (f.lag - refFound.lag) / sr * msPerSecond,
                    levelDb: level,
                    peakToNoiseDb: f.snrDb,
                    confidence: min(1, max(0, f.snrDb / fullConfidenceDb)),
                    missing: false, rt60Seconds: decayStats.rt60, bandedDecay: decayStats.banded)
                a.onsetDb = f.onsetDb
                a.judgedInBand = isSub
                speakers.append(a)
            }
            var result = SoundCheckAnalysisResult(referenceSpeaker: schedule[ref].speaker, speakers: speakers)
            result.anchoredOnSync = anchoredOnSync
            result.syncs = syncs
            result.latencySamples = L
            result.roomRt60Seconds = roomDecay?.rt60
            if syncIdx.count >= 2, let a = found[syncIdx[0]], let b = found[syncIdx[syncIdx.count - 1]], a.heard, b.heard {
                result.phoneMovedCm = movementCm(first: a, firstSlot: syncIdx[0], last: syncIdx[syncIdx.count - 1], L: L)
            }
            result.sameSource = SoundCheckAnalysis.sameSource(result.speakers.filter { !$0.missing && !$0.judgedInBand })
            return result
        }

        /// The deconvolved response from 5 ms before `peak` up to `end`, cut at the noise floor + 5 dB,
        /// through RoomDSP's T20 and banded decay.
        func decay(from peak: Int, to end: Int, L: Int, slot k: Int, preroll pre: Noise?) -> (rt60: Double?, banded: BandedDecay?)? {
            let start = max(0, peak - Int(decayPrerollSeconds * sr))
            let stop = min(end, conv.count)
            guard stop - start > Int(minOwnDecaySeconds * sr / 2) else { return nil }
            let noise = noise(slot: k, at: L, in: conv, magnitude: env, preroll: pre)
            let ir = RoomDSP.truncatedAtNoiseFloor(Array(conv[start..<stop]), noisePowerPerSample: noise.power,
                                                   sampleRate: sr)
            return (RoomDSP.decayStats(impulseResponse: ir, sampleRate: sr)?.rt60,
                    RoomDSP.bandedDecay(impulseResponse: ir, sampleRate: sr))
        }

        /// How far the phone moved between the syncs: the lag that best lines up the closing sync's
        /// deconvolved cluster with the opening one's, in centimetres.
        func movementCm(first a: Found, firstSlot k0: Int, last k1: Int, L: Int) -> Double? {
            let lead = Int(movementLeadMs / msPerSecond * sr)
            let width = Int(movementWindowMs / msPerSecond * sr)
            let maxLag = Int(movementMaxLagMs / msPerSecond * sr)
            let from0 = a.peakIndex - lead
            let from1 = from0 - nominal(k0, L) + nominal(k1, L)
            guard from0 >= 0, from1 - maxLag >= 0, from1 + maxLag + width <= conv.count,
                  from0 + width <= conv.count else { return nil }
            var corr = [Double](repeating: 0, count: 2 * maxLag + 1)
            conv.withUnsafeBufferPointer { c in
                for t in -maxLag...maxLag {
                    var d: Float = 0
                    vDSP_dotpr(c.baseAddress! + from0, 1, c.baseAddress! + from1 + t, 1, &d, vDSP_Length(width))
                    corr[t + maxLag] = Double(d)
                }
            }
            var j = 0
            for i in corr.indices where corr[i] > corr[j] { j = i }
            var shift = Double(j - maxLag)
            if j > 0, j + 1 < corr.count {
                let den = corr[j - 1] - 2 * corr[j] + corr[j + 1]
                if den < 0 { shift += 0.5 * (corr[j - 1] - corr[j + 1]) / den }
            }
            return abs(shift) / sr * SpeakerLayout.speedOfSound * cmPerM
        }
    }

    // MARK: Subwoofer band

    /// The recording through the subwoofer's own inverse, judged under `subBandHz` with zero-phase
    /// Butterworth filters (RoomDSP's, run forward then backward so the band adds no delay).
    struct SubBand {
        let reader: Reader
        let L: Int
        let band: [Float]
        let mag: [Float]
        /// The speakers' and the subwoofer's sweeps through their own inverses differ in band energy; this
        /// brings the subwoofer's to the speakers' scale (dB).
        let calibrationDb: Double

        init?(reader: Reader, L: Int) {
            let seq = reader.sequence
            guard seq.schedule.contains(where: { $0.kind == .sub }) else { return nil }
            let sub = RoomDSP.fftConvolve(reader.recording, seq.subInverseFilter)
            guard !sub.isEmpty else { return nil }
            self.reader = reader
            self.L = L
            let band = SoundCheckAnalysis.zeroPhaseLowpass(sub, cutoff: subBandHz, sampleRate: reader.sr)
            self.band = band
            // A smooth envelope (RMS): the band's own impulse has side lobes about 8 dB under its peak and
            // 4 ms away, which a raw magnitude would take for a first arrival.
            var squared = [Float](repeating: 0, count: band.count)
            vDSP_vsq(band, 1, &squared, 1, vDSP_Length(band.count))
            let smooth = SoundCheckAnalysis.zeroPhaseLowpass(squared, cutoff: subEnvelopeHz, sampleRate: reader.sr)
            var floor: Float = 0
            var positive = [Float](repeating: 0, count: smooth.count)
            vDSP_vthr(smooth, 1, &floor, &positive, 1, vDSP_Length(smooth.count))   // the filter's ringing under 0
            var mag = [Float](repeating: 0, count: smooth.count)
            var count = Int32(smooth.count)
            vvsqrtf(&mag, positive, &count)
            self.mag = mag
            let n = seq.sweep.count
            let half = Int(subLevelHalfWindowMs / msPerSecond * reader.sr)
            let mainRef = SoundCheckAnalysis.bandEnergyDb(RoomDSP.fftConvolve(seq.sweep, seq.inverseFilter),
                                                          around: n - 1, half: half, sequence: seq)
            let subRef = SoundCheckAnalysis.bandEnergyDb(RoomDSP.fftConvolve(seq.subSweep, seq.subInverseFilter),
                                                         around: n - 1, half: half, sequence: seq)
            self.calibrationDb = mainRef - subRef
        }

        func find(slot k: Int) -> Found {
            let r = reader
            let nom = r.nominal(k, L)
            let lo = max(0, nom - r.radius), hi = min(mag.count - 1, nom + r.radius)
            guard lo <= hi else {
                return Found(heard: false, peakIndex: nom, lag: 0, snrDb: 0, onsetDb: 0, levelDb: -300)
            }
            var pi = lo
            var pv: Float = 0
            for i in lo...hi where mag[i] > pv { pv = mag[i]; pi = i }
            // First arrival in band: in a live room the low band's echo tail can outweigh the direct sound,
            // so the arrival is the earliest hump within `firstArrivalWithinDb` of the loudest.
            let bar = pv * Float(pow(10, -firstArrivalWithinDb / 20))
            if let first = (lo...pi).first(where: { mag[$0] >= bar }) {
                let lookahead = Int(subFirstArrivalLookaheadMs / msPerSecond * r.sr)
                var j = first
                var v = mag[first]
                for i in first...min(pi, first + lookahead) where mag[i] > v { v = mag[i]; j = i }
                pi = j
                pv = v
            }
            // The opening sync's main sweep smears through the low inverse up to a whole sweep before its
            // own window, so the subwoofer's noise-only start ends a sweep earlier.
            let pre = r.prerollNoise(L, margin: r.n, signal: band, magnitude: mag)
            let noise = r.noise(slot: k, at: L, in: band, magnitude: mag, preroll: pre)
            let snr = SoundCheckAnalysis.db(Double(pv), over: noise.median)
            let onset = r.onsetDb(peak: Double(pv), windowStart: lo, magnitude: mag, ms: subOnsetWindowMs)
            let half = Int(subLevelHalfWindowMs / msPerSecond * r.sr)
            let level = SoundCheckAnalysis.bandEnergyDb(band, around: pi, half: half, sequence: r.sequence,
                                                        lowpassed: true) + calibrationDb
            return Found(heard: snr >= heardThresholdDb && onset >= onsetThresholdDb, peakIndex: pi,
                         lag: SoundCheckAnalysis.subArrival(mag, peak: pi, within: lo, hi) - Double(nom),
                         snrDb: snr, onsetDb: onset, levelDb: level)
        }

        /// The heard speakers' mean energy in the same band and window, from the main deconvolution.
        func speakersBandDb(_ peaks: [Int]) -> Double? {
            guard !peaks.isEmpty else { return nil }
            let half = Int(subLevelHalfWindowMs / msPerSecond * reader.sr)
            let pad = 4 * half
            let levels = peaks.map { p -> Double in
                let lo = max(0, p - pad), hi = min(reader.conv.count, p + pad)
                let seg = SoundCheckAnalysis.zeroPhaseLowpass(Array(reader.conv[lo..<hi]), cutoff: subBandHz,
                                                              sampleRate: reader.sr)
                return SoundCheckAnalysis.bandEnergyDb(seg, around: p - lo, half: half, sequence: reader.sequence,
                                                       lowpassed: true)
            }
            return levels.reduce(0, +) / Double(levels.count)
        }
    }

    // MARK: Helpers

    /// A dB figure for "nothing under it": a peak over a zero floor.
    static let unbounded = 200.0

    /// The upper median (element count/2 of the sorted values), by vDSP's sort.
    static func median(_ x: ArraySlice<Float>) -> Double {
        guard !x.isEmpty else { return 0 }
        var w = Array(x)
        vDSP_vsort(&w, vDSP_Length(w.count), 1)
        return Double(w[w.count / 2])
    }

    static func db(_ peak: Double, over floor: Double) -> Double {
        (floor > 0 && peak > 0) ? 20 * log10(peak / floor) : (peak > 0 ? unbounded : 0)
    }

    /// Sub-sample peak position by a parabola through the peak and its neighbours.
    static func parabolic(_ x: [Float], _ i: Int) -> Double {
        guard i > 0, i + 1 < x.count else { return Double(i) }
        let a = Double(x[i - 1]), b = Double(x[i]), c = Double(x[i + 1])
        let den = a - 2 * b + c
        return den < 0 ? Double(i) + 0.5 * (a - c) / den : Double(i)
    }

    /// The subwoofer's arrival in samples: the midpoint of the stretch of its
    /// envelope that lies within `tolerance` of the peak at `i`, searching no
    /// further than `lo...hi`. The envelope's top is flat, so this moves with
    /// the envelope where a parabola through three near-equal samples does not.
    static func subArrival(_ x: [Float], peak i: Int, within lo: Int, _ hi: Int,
                           tolerance: Double = subPeakTolerance) -> Double {
        let peak = Double(x[i])
        guard peak > 0, lo <= i, i <= hi else { return Double(i) }
        let bar = peak * (1 - tolerance)
        var left = i, right = i
        while left > lo, Double(x[left - 1]) >= bar { left -= 1 }
        while right < hi, Double(x[right + 1]) >= bar { right += 1 }
        return Double(left + right) / 2
    }

    /// Butterworth low-pass run forward and backward: no delay, twice the slope.
    static func zeroPhaseLowpass(_ x: [Float], cutoff: Double, sampleRate: Double) -> [Float] {
        let once = RoomDSP.butterworthLowpass(x, cutoff: cutoff, sampleRate: sampleRate)
        return Array(RoomDSP.butterworthLowpass(Array(once.reversed()), cutoff: cutoff, sampleRate: sampleRate).reversed())
    }

    /// Butterworth high-pass run forward and backward.
    static func zeroPhaseHighpass(_ x: [Float], cutoff: Double, sampleRate: Double) -> [Float] {
        let once = RoomDSP.butterworthHighpass(x, cutoff: cutoff, sampleRate: sampleRate)
        return Array(RoomDSP.butterworthHighpass(Array(once.reversed()), cutoff: cutoff, sampleRate: sampleRate).reversed())
    }

    /// Energy (dB) of `x` over ±`half` around `center`, in the band from the main sweep's start to
    /// `subBandHz`. `lowpassed` says `x` is already under `subBandHz`.
    static func bandEnergyDb(_ x: [Float], around center: Int, half: Int, sequence: SoundCheckSequence,
                             lowpassed: Bool = false) -> Double {
        let pad = 4 * half
        let lo = max(0, center - pad), hi = min(x.count, center + pad + 1)
        guard hi > lo else { return -300 }
        var seg = Array(x[lo..<hi])
        if !lowpassed { seg = zeroPhaseLowpass(seg, cutoff: subBandHz, sampleRate: sequence.sampleRate) }
        seg = zeroPhaseHighpass(seg, cutoff: sequence.startHz, sampleRate: sequence.sampleRate)
        let c = center - lo
        var e = 0.0
        for i in max(0, c - half)...min(seg.count - 1, c + half) { e += Double(seg[i]) * Double(seg[i]) }
        return 10 * log10(max(e, 1e-30))
    }

    /// Every heard speaker arrived within `sameSourceArrivalSpreadMs` and sounded within
    /// `sameSourceLevelSpreadDb` of the others, and there are at least `sameSourceMinSpeakers` of them.
    static func sameSource(_ heard: [SoundCheckSpeakerAnalysis]) -> Bool {
        let arrivals = heard.compactMap(\.arrivalMs), levels = heard.compactMap(\.levelDb)
        guard heard.count >= sameSourceMinSpeakers, arrivals.count == heard.count, levels.count == heard.count,
              let aMin = arrivals.min(), let aMax = arrivals.max(), let lMin = levels.min(), let lMax = levels.max()
        else { return false }
        return aMax - aMin <= sameSourceArrivalSpreadMs && lMax - lMin <= sameSourceLevelSpreadDb
    }

    /// `out[i] = max(x[i - radius ... i + radius])` (the window clipped to `x`), by vDSP's sliding-window
    /// maximum over `x` padded at both ends.
    static func slidingMax(_ x: [Float], radius: Int) -> [Float] {
        guard !x.isEmpty else { return [] }
        let r = max(0, radius)
        let pad = [Float](repeating: -Float.greatestFiniteMagnitude, count: r)
        let padded = pad + x + pad
        var out = [Float](repeating: 0, count: x.count)
        vDSP_vswmax(padded, 1, &out, 1, vDSP_Length(x.count), vDSP_Length(2 * r + 1))
        return out
    }
}
