import XCTest
@testable import RoomCheck

final class SoundCheckSequenceTests: XCTestCase {
    private func make(_ layout: SpeakerLayout) throws -> SoundCheckSequence {
        try XCTUnwrap(SoundCheckSequence(layout: layout, sweepSeconds: 0.5, gapSeconds: 0.5, leadInSeconds: 0.25))
    }

    func testSlotsFollowToneOrderWithFixedOffsets() throws {
        for layout in [SpeakerLayout.stereo, .fiveOne, .sevenOne] {
            let seq = try make(layout)
            XCTAssertEqual(seq.slots.map(\.speaker), layout.toneOrder)
            // The opening sync takes the first slot after the lead-in.
            XCTAssertEqual(seq.slots.first?.offsetMs ?? -1, 250 + 1000, accuracy: 1e-9)
            let pitchMs = 1000.0
            for (a, b) in zip(seq.slots, seq.slots.dropFirst()) {
                XCTAssertEqual(b.offsetMs - a.offsetMs, pitchMs, accuracy: 1e-6)
            }
            for (a, b) in zip(seq.schedule, seq.schedule.dropFirst()) {
                XCTAssertEqual(b.offsetMs - a.offsetMs, pitchMs, accuracy: 1e-6)
            }
        }
    }

    /// Sync, every speaker in tone order (the subwoofer as a `.sub` slot), sync. `slots` holds the
    /// speaker and subwoofer slots of the schedule, offset for offset.
    func testScheduleIsSyncThenSpeakersThenSync() throws {
        for layout in [SpeakerLayout.stereo, .fiveOne, .sevenOne] {
            let seq = try XCTUnwrap(SoundCheckSequence(layout: layout))
            XCTAssertEqual(seq.schedule.map(\.kind),
                           [.sync] + layout.toneOrder.map { $0 == .lfe ? .sub : .speaker } + [.sync])
            XCTAssertEqual(seq.schedule.compactMap(\.speaker), layout.toneOrder)
            XCTAssertNil(seq.schedule.first?.speaker)
            XCTAssertNil(seq.schedule.last?.speaker)
            XCTAssertEqual(seq.syncSlots.count, 2)
            XCTAssertEqual(seq.slots, seq.schedule.compactMap { s in
                s.speaker.map { SoundCheckSlot(speaker: $0, offsetMs: s.offsetMs) }
            })
            XCTAssertNil(seq.retestReference)
        }
    }

    /// STANDARD is the default (0.5 s sweep, 0.6 s gap, 0.25 s lead-in, 0.6 s tail);
    /// QUICK is 0.25 s sweeps on a 0.35 s pitch. The seconds from the first sample to the end of the
    /// tail, for 2.0, 5.1 and 7.1.
    func testProfilesAndTheirSeconds() throws {
        XCTAssertEqual(SoundCheckSequence.defaultProfile, .standard)
        let std = SoundCheckSequence.Profile.standard, quick = SoundCheckSequence.Profile.quick
        XCTAssertEqual([std.sweepSeconds, std.gapSeconds, std.leadInSeconds, std.tailSeconds], [0.5, 0.6, 0.25, 0.6])
        XCTAssertEqual(quick.sweepSeconds, 0.25)
        XCTAssertEqual(quick.pitchSeconds, 0.35, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(SoundCheckSequence(layout: .fiveOne)),
                       try XCTUnwrap(SoundCheckSequence(layout: .fiveOne, profile: .standard)))
        XCTAssertEqual(SoundCheckSequence(layout: .fiveOne)?.profile, .standard)
        XCTAssertEqual(SoundCheckSequence(layout: .fiveOne, profile: .quick)?.profile, .quick)
        XCTAssertNil(try make(.stereo).profile)
        let want: [(SpeakerLayout, Double, Double)] = [(.stereo, 4.65, 1.90), (.fiveOne, 9.05, 3.30), (.sevenOne, 11.25, 4.00)]
        for (layout, standard, fast) in want {
            XCTAssertEqual(try XCTUnwrap(SoundCheckSequence(layout: layout)).durationSeconds, standard, accuracy: 1e-9)
            XCTAssertEqual(try XCTUnwrap(SoundCheckSequence(layout: layout, profile: .quick)).durationSeconds, fast,
                           accuracy: 1e-9)
        }
    }

    func testGapIsSilentAndAsLongAsRequested() throws {
        let seq = try make(.fiveOne)
        let ch = seq.renderChannels()
        let first = seq.startSample(of: seq.slots[0])
        let second = seq.startSample(of: seq.slots[1])
        XCTAssertEqual(second - first, seq.sweep.count + 24_000)
        let c = try XCTUnwrap(SpeakerLayout.fiveOne.speakers.firstIndex(of: .l))
        for i in (first + seq.sweep.count)..<second { XCTAssertEqual(ch[c][i], 0) }
    }

    func testEachSlotHasEnergyOnlyOnItsOwnChannel() throws {
        for layout in [SpeakerLayout.stereo, .fiveOne, .sevenOne] {
            let seq = try make(layout)
            for slot in seq.slots {
                let bufs = seq.renderSlot(slot.speaker)
                XCTAssertEqual(bufs.count, layout.channels)
                let own = try XCTUnwrap(layout.speakers.firstIndex(of: slot.speaker))
                for (c, buf) in bufs.enumerated() {
                    XCTAssertEqual(buf.count, seq.totalSamples)
                    if c == own {
                        XCTAssertTrue(buf.contains { $0 != 0 })
                    } else {
                        XCTAssertFalse(buf.contains { $0 != 0 }, "\(slot.speaker) leaked to channel \(c)")
                    }
                }
            }
            // The whole sequence: every channel carries its own slot's sweep and the two syncs, nothing else.
            let all = seq.renderChannels()
            let syncStarts = seq.syncSlots.map { seq.startSample(of: $0) }
            for (c, buf) in all.enumerated() {
                let own = seq.startSample(of: try XCTUnwrap(seq.slots.first { $0.speaker == layout.speakers[c] }))
                let sweeps = (syncStarts + [own]).sorted()
                for i in buf.indices where buf[i] != 0 {
                    XCTAssertTrue(sweeps.contains { i >= $0 && i < $0 + seq.sweep.count }, "channel \(c) sample \(i)")
                }
            }
        }
    }

    /// Each sync plays the main sweep on every channel at -10·log10(N) dB.
    func testSyncIsOnEveryChannelAtTheSplitLevel() throws {
        for layout in [SpeakerLayout.stereo, .fiveOne, .sevenOne] {
            let seq = try make(layout)
            let all = seq.renderChannels()
            let gain = Float(pow(10, -10 * log10(Double(layout.channels)) / 20))
            XCTAssertEqual(Double(gain), pow(10, SoundCheckSequence.syncChannelGainDb(channels: layout.channels) / 20),
                           accuracy: 1e-6)
            for sync in seq.syncSlots {
                let start = seq.startSample(of: sync)
                for buf in all {
                    for (i, v) in seq.sweep.enumerated() { XCTAssertEqual(buf[start + i], v * gain) }
                }
            }
        }
    }

    /// The subwoofer's slot plays its own low sweep (30 to 200 Hz), as long as the main sweep and at
    /// the same RMS, on the LFE channel; it has no energy above its band.
    func testTheSubwooferPlaysItsLowSweep() throws {
        let seq = try make(.fiveOne)
        XCTAssertEqual(seq.subSweep.count, seq.sweep.count)
        XCTAssertEqual([seq.subStartHz, seq.subEndHz], [30, 200])
        func rmsDb(_ x: [Float]) -> Double { 10 * log10(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count)) }
        XCTAssertEqual(rmsDb(seq.subSweep), seq.rmsDBFS, accuracy: 0.01)
        let slot = try XCTUnwrap(seq.slots.first { $0.speaker == .lfe })
        let ch = try XCTUnwrap(SpeakerLayout.fiveOne.speakers.firstIndex(of: .lfe))
        let start = seq.startSample(of: slot)
        XCTAssertEqual(Array(seq.renderSlot(.lfe)[ch][start..<(start + seq.subSweep.count)]), seq.subSweep)
        let above = RoomDSP.butterworthHighpass(RoomDSP.butterworthHighpass(seq.subSweep, cutoff: 1_000, sampleRate: seq.sampleRate),
                                                cutoff: 1_000, sampleRate: seq.sampleRate)
        XCTAssertLessThan(rmsDb(above) - rmsDb(seq.subSweep), -40)
        XCTAssertEqual(RoomDSP.inverseFilter(forSweep: seq.subSweep, sampleRate: seq.sampleRate, f1: 30, f2: 200),
                       seq.subInverseFilter)
    }

    /// A re-test plays the syncs, the reference again, then only the asked speakers in tone order.
    func testARetestPlaysTheReferenceAndOnlyTheAskedSpeakers() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(retest: [.lfe, .rs, .rrs], reference: .l, layout: .fiveOne))
        XCTAssertEqual(seq.schedule.map(\.kind), [.sync, .speaker, .speaker, .sub, .sync])
        XCTAssertEqual(seq.slots.map(\.speaker), [.l, .rs, .lfe])
        XCTAssertEqual(seq.retestReference, .l)
        XCTAssertEqual(seq.profile, .standard)
        let all = seq.renderChannels()
        for (c, sp) in SpeakerLayout.fiveOne.speakers.enumerated() where ![Speaker.l, .rs, .lfe].contains(sp) {
            let syncs = seq.syncSlots.map { seq.startSample(of: $0) }
            for i in all[c].indices where all[c][i] != 0 {
                XCTAssertTrue(syncs.contains { i >= $0 && i < $0 + seq.sweep.count }, "\(sp.name) plays outside a sync")
            }
        }
        // The reference asked again is played once.
        XCTAssertEqual(SoundCheckSequence(retest: [.l, .c], reference: .l, layout: .fiveOne)?.slots.map(\.speaker), [.l, .c])
        XCTAssertNil(SoundCheckSequence(retest: [.rrs], reference: .l, layout: .fiveOne))
        XCTAssertNil(SoundCheckSequence(retest: [.c], reference: .rrs, layout: .fiveOne))
        XCTAssertNil(SoundCheckSequence(retest: [], reference: .l, layout: .fiveOne))
    }

    func testSweepIsNormalisedToRequestedRMS() throws {
        for db in [-30.0, -20.0, -40.0] {
            let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, sweepSeconds: 0.5, rmsDBFS: db))
            let ms = seq.sweep.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(seq.sweep.count)
            XCTAssertEqual(10 * log10(ms), db, accuracy: 0.01)
            XCTAssertLessThan(seq.sweep.map { abs($0) }.max() ?? 2, 1)
        }
    }

    func testRequestedLevelIsCappedSoItNeverClips() throws {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: .stereo, sweepSeconds: 0.5, rmsDBFS: 0))
        XCTAssertEqual(seq.rmsDBFS, SoundCheckSequence.maxRmsDBFS)
        XCTAssertLessThanOrEqual(seq.sweep.map { abs($0) }.max() ?? 2, 1)
        XCTAssertLessThanOrEqual(seq.subSweep.map { abs($0) }.max() ?? 2, 1)
    }

    func testUnusableParametersGiveNil() {
        XCTAssertNil(SoundCheckSequence(layout: .stereo, sweepSeconds: 0))
        XCTAssertNil(SoundCheckSequence(layout: .stereo, endHz: 30_000))
        XCTAssertNil(SoundCheckSequence(layout: .stereo, gapSeconds: -1))
        XCTAssertNil(SoundCheckSequence(layout: .stereo, tailSeconds: -1))
        XCTAssertTrue(SoundCheckSequence(layout: .stereo)!.renderSlot(.c).isEmpty)
    }
}
