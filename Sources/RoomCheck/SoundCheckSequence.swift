import Foundation

// The stimulus a phone records: a lead-in, a sync sweep on every channel at
// once, one sweep per speaker in `SpeakerLayout.toneOrder` (the subwoofer gets
// its own low sweep), a second sync sweep on every channel, then a tail of
// silence. The analysis anchors its labels on the two syncs, and the closing
// one measures a phone that moved. A re-test plays the same frame for a subset
// of speakers with the reference speaker replayed. Every sweep is
// `RoomDSP.exponentialSweep`.

/// The schedule and the sample buffers of one sound check.
public struct SoundCheckSequence: Equatable, Sendable {
    // MARK: Profiles

    /// The two schedules. STANDARD is the default; QUICK is defined but has
    /// not been checked on real hardware.
    public enum Profile: String, Codable, CaseIterable, Sendable {
        case standard
        case quick

        /// Sweep length: STANDARD 0.5 s, QUICK 0.25 s.
        public var sweepSeconds: Double { self == .standard ? 0.5 : 0.25 }
        /// Silence between sweeps: STANDARD 0.6 s, QUICK 0.10 s (a 0.35 s pitch).
        public var gapSeconds: Double { self == .standard ? 0.6 : 0.10 }
        /// Silence before the first sync: STANDARD 0.25 s, QUICK none. The
        /// recording itself supplies the noise-only start.
        public var leadInSeconds: Double { self == .standard ? 0.25 : 0 }
        /// Silence after the closing sync, 0.6 s for both profiles. A shorter
        /// tail skews the reverberation time read from the closing sync.
        public var tailSeconds: Double { 0.6 }
        /// From one slot's start to the next.
        public var pitchSeconds: Double { sweepSeconds + gapSeconds }
    }

    /// What a slot plays.
    public enum SlotKind: String, Codable, CaseIterable, Sendable {
        /// The main sweep on every channel at once, before the speakers and after them.
        case sync
        /// The main sweep on one speaker's channel.
        case speaker
        /// The low sweep on the subwoofer's channel.
        case sub
    }

    /// One slot of the schedule. `speaker` is nil for a sync slot.
    public struct Slot: Equatable, Sendable {
        public let kind: SlotKind
        public let speaker: Speaker?
        /// Start of the slot, ms from the start of the buffers.
        public let offsetMs: Double

        public init(kind: SlotKind, speaker: Speaker?, offsetMs: Double) {
            self.kind = kind
            self.speaker = speaker
            self.offsetMs = offsetMs
        }
    }

    // MARK: Named defaults

    /// The profile a sequence gets when none is named.
    public static let defaultProfile = Profile.standard
    /// 48 kHz.
    public static let defaultSampleRate = 48_000.0
    /// STANDARD's sweep, 0.5 s.
    public static let defaultSweepSeconds = defaultProfile.sweepSeconds
    /// STANDARD's gap, 0.6 s of digital silence after each sweep.
    public static let defaultGapSeconds = defaultProfile.gapSeconds
    /// STANDARD's lead-in, 0.25 s of silence before the opening sync.
    public static let defaultLeadInSeconds = defaultProfile.leadInSeconds
    /// STANDARD's tail, 0.6 s of silence after the closing sync.
    public static let defaultTailSeconds = defaultProfile.tailSeconds
    /// Sweep from 60 Hz.
    public static let defaultStartHz = 60.0
    /// Sweep up to 16 kHz.
    public static let defaultEndHz = 16_000.0
    /// The subwoofer's low sweep starts at 30 Hz.
    public static let defaultSubStartHz = 30.0
    /// The subwoofer's low sweep ends at 200 Hz, the band the analysis judges
    /// it in.
    public static let defaultSubEndHz = 200.0
    /// -30 dBFS RMS.
    public static let defaultRmsDBFS = -30.0
    /// Highest RMS accepted, -6 dBFS, so a sine sweep (crest 3 dB) never clips.
    public static let maxRmsDBFS = -6.0

    /// Gain per channel of a sync sweep: all channels together carry the power
    /// of one speaker's sweep.
    public static func syncChannelGainDb(channels: Int) -> Double {
        -10 * log10(Double(max(1, channels)))
    }

    // MARK: Stored

    public let layout: SpeakerLayout
    public let sampleRate: Double
    public let sweepSeconds: Double
    public let gapSeconds: Double
    public let leadInSeconds: Double
    /// Silence after the closing sync.
    public let tailSeconds: Double
    public let startHz: Double
    public let endHz: Double
    /// The subwoofer's low sweep band.
    public let subStartHz: Double
    public let subEndHz: Double
    /// The RMS level actually used (the request, clamped to `maxRmsDBFS`).
    public let rmsDBFS: Double
    /// The whole schedule in play order: sync, the speakers (the subwoofer as a `.sub` slot), sync.
    public let schedule: [Slot]
    /// The speaker and subwoofer slots only, in play order. Offsets are ms from
    /// the start of the buffers, the same as `schedule`'s.
    public let slots: [SoundCheckSlot]
    /// The speaker whose sweep a re-test replays so its results line up with the first run; nil for a
    /// full sequence.
    public let retestReference: Speaker?
    /// The one normalised main sweep every sync and speaker slot plays.
    public let sweep: [Float]
    /// `RoomDSP.inverseFilter` of `sweep`.
    public let inverseFilter: [Float]
    /// The subwoofer's low sweep: as long as `sweep`, at the same RMS, `subStartHz` to `subEndHz`.
    public let subSweep: [Float]
    /// `RoomDSP.inverseFilter` of `subSweep`.
    public let subInverseFilter: [Float]

    // MARK: Init

    /// A full sequence for `layout` with the given profile.
    public init?(layout: SpeakerLayout, profile: Profile,
                 sampleRate: Double = SoundCheckSequence.defaultSampleRate,
                 rmsDBFS: Double = SoundCheckSequence.defaultRmsDBFS) {
        self.init(layout: layout, sampleRate: sampleRate, sweepSeconds: profile.sweepSeconds,
                  gapSeconds: profile.gapSeconds, leadInSeconds: profile.leadInSeconds,
                  tailSeconds: profile.tailSeconds, rmsDBFS: rmsDBFS)
    }

    /// A re-test: the syncs, then `reference` again, then only `speakers` (in tone order), then the closing
    /// sync. Speakers the layout lacks are dropped; nil when none is left.
    public init?(retest speakers: [Speaker], reference: Speaker, layout: SpeakerLayout,
                 profile: Profile = SoundCheckSequence.defaultProfile,
                 sampleRate: Double = SoundCheckSequence.defaultSampleRate,
                 rmsDBFS: Double = SoundCheckSequence.defaultRmsDBFS) {
        let asked = Set(speakers).intersection(layout.speakers)
        guard !asked.isEmpty, layout.speakers.contains(reference) else { return nil }
        let order = [reference] + layout.toneOrder.filter { asked.contains($0) && $0 != reference }
        self.init(layout: layout, order: order, retestReference: reference, sampleRate: sampleRate,
                  sweepSeconds: profile.sweepSeconds, gapSeconds: profile.gapSeconds,
                  leadInSeconds: profile.leadInSeconds, tailSeconds: profile.tailSeconds,
                  startHz: Self.defaultStartHz, endHz: Self.defaultEndHz, rmsDBFS: rmsDBFS)
    }

    /// Nil when the parameters cannot make a sweep (rate, duration or band).
    public init?(layout: SpeakerLayout,
                 sampleRate: Double = SoundCheckSequence.defaultSampleRate,
                 sweepSeconds: Double = SoundCheckSequence.defaultSweepSeconds,
                 gapSeconds: Double = SoundCheckSequence.defaultGapSeconds,
                 leadInSeconds: Double = SoundCheckSequence.defaultLeadInSeconds,
                 tailSeconds: Double = SoundCheckSequence.defaultTailSeconds,
                 startHz: Double = SoundCheckSequence.defaultStartHz,
                 endHz: Double = SoundCheckSequence.defaultEndHz,
                 rmsDBFS: Double = SoundCheckSequence.defaultRmsDBFS) {
        self.init(layout: layout, order: layout.toneOrder, retestReference: nil, sampleRate: sampleRate,
                  sweepSeconds: sweepSeconds, gapSeconds: gapSeconds, leadInSeconds: leadInSeconds,
                  tailSeconds: tailSeconds, startHz: startHz, endHz: endHz, rmsDBFS: rmsDBFS)
    }

    private init?(layout: SpeakerLayout, order: [Speaker], retestReference: Speaker?, sampleRate: Double,
                  sweepSeconds: Double, gapSeconds: Double, leadInSeconds: Double, tailSeconds: Double,
                  startHz: Double, endHz: Double, rmsDBFS: Double) {
        guard gapSeconds >= 0, leadInSeconds >= 0, tailSeconds >= 0, rmsDBFS.isFinite,
              !order.isEmpty else { return nil }
        let used = min(rmsDBFS, Self.maxRmsDBFS)
        guard let main = Self.normalisedSweep(sampleRate: sampleRate, seconds: sweepSeconds,
                                              f1: startHz, f2: endHz, rmsDBFS: used),
              let low = Self.normalisedSweep(sampleRate: sampleRate, seconds: sweepSeconds,
                                             f1: Self.defaultSubStartHz, f2: Self.defaultSubEndHz,
                                             rmsDBFS: used),
              low.count == main.count else { return nil }
        let inverse = RoomDSP.inverseFilter(forSweep: main, sampleRate: sampleRate, f1: startHz, f2: endHz)
        let subInverse = RoomDSP.inverseFilter(forSweep: low, sampleRate: sampleRate,
                                               f1: Self.defaultSubStartHz, f2: Self.defaultSubEndHz)
        guard !inverse.isEmpty, !subInverse.isEmpty else { return nil }

        self.layout = layout
        self.sampleRate = sampleRate
        self.sweepSeconds = sweepSeconds
        self.gapSeconds = gapSeconds
        self.leadInSeconds = leadInSeconds
        self.tailSeconds = tailSeconds
        self.startHz = startHz
        self.endHz = endHz
        self.subStartHz = Self.defaultSubStartHz
        self.subEndHz = Self.defaultSubEndHz
        self.rmsDBFS = used
        self.retestReference = retestReference
        self.sweep = main
        self.inverseFilter = inverse
        self.subSweep = low
        self.subInverseFilter = subInverse
        let pitch = Double(main.count) / sampleRate + gapSeconds
        let kinds: [(SlotKind, Speaker?)] = [(.sync, nil)]
            + order.map { ($0 == .lfe ? .sub : .speaker, $0) }
            + [(.sync, nil)]
        let schedule = kinds.enumerated().map { i, k in
            Slot(kind: k.0, speaker: k.1, offsetMs: (leadInSeconds + Double(i) * pitch) * 1000)
        }
        self.schedule = schedule
        self.slots = schedule.compactMap { slot in
            slot.speaker.map { SoundCheckSlot(speaker: $0, offsetMs: slot.offsetMs) }
        }
    }

    /// A sweep scaled to `rmsDBFS` RMS; nil when RoomDSP cannot make it.
    private static func normalisedSweep(sampleRate: Double, seconds: Double, f1: Double, f2: Double,
                                        rmsDBFS: Double) -> [Float]? {
        var raw = RoomDSP.exponentialSweep(sampleRate: sampleRate, duration: seconds, f1: f1, f2: f2, amplitude: 1)
        guard raw.count > 1 else { return nil }
        let sumSq = raw.reduce(0.0) { $0 + Double($1) * Double($1) }
        let rms = (sumSq / Double(raw.count)).squareRoot()
        guard rms > 0 else { return nil }
        let gain = Float(pow(10, rmsDBFS / 20) / rms)
        for i in raw.indices { raw[i] *= gain }
        return raw
    }

    // MARK: Timing

    /// The profile whose timings this sequence uses, or nil for custom timings.
    public var profile: Profile? {
        Profile.allCases.first {
            $0.sweepSeconds == sweepSeconds && $0.gapSeconds == gapSeconds
                && $0.leadInSeconds == leadInSeconds && $0.tailSeconds == tailSeconds
        }
    }

    /// Samples from one slot's start to the next.
    public var slotPitchSamples: Int { sweep.count + Int((gapSeconds * sampleRate).rounded()) }

    /// Start of a slot in samples.
    public func startSample(of slot: SoundCheckSlot) -> Int {
        Int((slot.offsetMs / 1000 * sampleRate).rounded())
    }

    /// Start of a schedule slot in samples.
    public func startSample(of slot: Slot) -> Int {
        Int((slot.offsetMs / 1000 * sampleRate).rounded())
    }

    /// Length of every channel buffer: the closing sync plus the tail.
    public var totalSamples: Int {
        guard let last = schedule.last else { return 0 }
        return startSample(of: last) + sweep.count + Int((tailSeconds * sampleRate).rounded())
    }

    /// Total length in seconds.
    public var durationSeconds: Double { Double(totalSamples) / sampleRate }

    /// The two sync slots: the opening one and the closing one.
    public var syncSlots: [Slot] { schedule.filter { $0.kind == .sync } }

    // MARK: Rendering

    /// The sequence as `layout.channels` buffers of `totalSamples`: each sync on every channel at
    /// `syncChannelGainDb`, each speaker's sweep on its own channel (the subwoofer's low sweep on its
    /// channel), everything else exactly zero.
    public func renderChannels() -> [[Float]] {
        render(schedule)
    }

    /// Only one speaker's slot (its own sweep, the low one for the subwoofer), still full length, every
    /// other channel and time exactly zero. Empty when the sequence has no such speaker.
    public func renderSlot(_ speaker: Speaker) -> [[Float]] {
        let mine = schedule.filter { $0.speaker == speaker }
        guard !mine.isEmpty else { return [] }
        return render(mine)
    }

    private func render(_ which: [Slot]) -> [[Float]] {
        var out = [[Float]](repeating: [Float](repeating: 0, count: totalSamples), count: layout.channels)
        let syncGain = Float(pow(10, Self.syncChannelGainDb(channels: layout.channels) / 20))
        for slot in which {
            let start = startSample(of: slot)
            switch slot.kind {
            case .sync:
                for ch in out.indices {
                    for (i, v) in sweep.enumerated() { out[ch][start + i] = v * syncGain }
                }
            case .speaker, .sub:
                guard let speaker = slot.speaker, let ch = layout.speakers.firstIndex(of: speaker),
                      ch < out.count else { continue }
                let s = slot.kind == .sub ? subSweep : sweep
                for (i, v) in s.enumerated() { out[ch][start + i] = v }
            }
        }
        return out
    }
}
