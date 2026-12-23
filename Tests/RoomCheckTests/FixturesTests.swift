import XCTest
@testable import RoomCheck

/// Writes the synthetic recordings that the TypeScript port in web/ must agree with.
/// The files live in fixtures/*.json: each holds the sequence's timing, the room's truth,
/// the recording as base64 little-endian 32-bit floats, and what this package's analysis
/// read from it. web/test/fixtures.test.ts reads them and compares within the stated
/// tolerance: arrival within 1 sample at 48 kHz (the subwoofer 0.5 ms), level within
/// 0.1 dB, the same missing speakers.
final class FixturesTests: XCTestCase {
    static let arrivalToleranceSamples = 1.0
    static let levelToleranceDb = 0.1
    static let subArrivalToleranceMs = 0.5
    static let phoneMovedToleranceCm = 2.0
    static let rt60ToleranceSeconds = 0.05

    private static func directory() -> URL {
        // Tests/RoomCheckTests/FixturesTests.swift -> the package root.
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures")
    }

    private static func base64(_ x: [Float]) -> String {
        var data = Data(capacity: x.count * 4)
        for v in x {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString()
    }

    private static func num(_ x: Double) -> Any {
        x.isFinite ? x : NSNull()
    }

    private static func layoutName(_ layout: SpeakerLayout) -> String {
        switch layout {
        case .stereo: return "stereo"
        case .fiveOne: return "fiveOne"
        default: return "sevenOne"
        }
    }

    struct Spec {
        var name: String
        var layout: SpeakerLayout
        var profile: SoundCheckSequence.Profile
        var rt60: Double
        var snr: Double
        var noise: SoundCheckSyntheticRoom.Noise
        var silent: Set<Speaker>
        var movedCm: Double
        var feed: SoundCheckSyntheticRoom.Feed
        var seed: UInt64
    }

    static let specs: [Spec] = [
        Spec(name: "stereo-standard-all-on", layout: .stereo, profile: .standard, rt60: 0.3, snr: 25,
             noise: .white, silent: [], movedCm: 0, feed: .discrete, seed: 11),
        Spec(name: "five-one-quick-phone-moved-30cm", layout: .fiveOne, profile: .quick, rt60: 0.6, snr: 25,
             noise: .white, silent: [], movedCm: 30, feed: .discrete, seed: 23),
        Spec(name: "five-one-quick-right-surround-silent", layout: .fiveOne, profile: .quick, rt60: 0.3, snr: 25,
             noise: .pink, silent: [.rs], movedCm: 0, feed: .discrete, seed: 37),
        Spec(name: "five-one-quick-one-box-same-source", layout: .fiveOne, profile: .quick, rt60: 0.6, snr: 25,
             noise: .white, silent: [], movedCm: 0, feed: .oneBox, seed: 41),
    ]

    private static func fixture(_ spec: Spec) throws -> [String: Any] {
        let seq = try XCTUnwrap(SoundCheckSequence(layout: spec.layout, profile: spec.profile))
        var rng = SoundCheckRoomRNG(spec.seed)
        let room = SoundCheckSyntheticRoom(layout: spec.layout, rt60: spec.rt60, rng: &rng,
                                           sampleRate: seq.sampleRate, silent: spec.silent)
        let lead = rng.u(0.3, 1.5)
        let closing = spec.movedCm > 0 ? room.moved(cm: spec.movedCm) : nil
        let rec = room.record(seq, leadSeconds: lead, snrDb: spec.snr, noise: spec.noise, rng: &rng, closing: closing,
                              feed: spec.feed)
        let r = SoundCheckAnalysis.analyze(recording: rec, sequence: seq)
        let leadSamples = Int(lead * seq.sampleRate)

        let slots: [[String: Any]] = seq.schedule.map { s in
            ["kind": s.kind.rawValue, "speaker": s.speaker?.name ?? NSNull(), "offsetMs": s.offsetMs]
        }
        var truth: [String: Any] = ["leadSamples": leadSamples, "rt60": spec.rt60, "movedCm": spec.movedCm]
        if let ref = r.referenceSpeaker, ref != .lfe, let refDelay = room.delays[ref] {
            var arrivals: [String: Any] = [:]
            var levels: [String: Any] = [:]
            switch spec.feed {
            case .oneBox:
                // One box plays every channel through the first speaker's path, so every speaker's
                // true arrival and level relative to the others are zero.
                let first = seq.layout.speakers[0]
                if (room.gains[first] ?? 0) > 0 {
                    for sp in seq.slots.map(\.speaker) {
                        arrivals[sp.name] = 0.0
                        if sp != .lfe { levels[sp.name] = 0.0 }
                    }
                }
            case .discrete, .everyChannelOnEverySpeaker:
                let presentMains = seq.slots.map(\.speaker).filter { $0 != .lfe && (room.gains[$0] ?? 0) > 0 }
                let meanDb = presentMains.map { 20 * log10(room.gains[$0]!) }.reduce(0, +) / Double(presentMains.count)
                for sp in seq.slots.map(\.speaker) where (room.gains[sp] ?? 0) > 0 {
                    arrivals[sp.name] = (room.delays[sp]! - refDelay) / seq.sampleRate * 1000
                    if sp != .lfe { levels[sp.name] = 20 * log10(room.gains[sp]!) - meanDb }
                }
            }
            truth["referenceSpeaker"] = ref.name
            truth["arrivalsMs"] = arrivals
            truth["levelsDb"] = levels
        }

        let speakers: [[String: Any]] = r.speakers.map { s in
            ["speaker": s.speaker.name, "missing": s.missing, "arrivalMs": num(s.arrivalMs ?? .nan),
             "levelDb": num(s.levelDb ?? .nan), "confidence": s.confidence, "judgedInBand": s.judgedInBand,
             "peakToNoiseDb": num(s.peakToNoiseDb), "onsetDb": num(s.onsetDb)]
        }
        return [
            "name": spec.name,
            "layout": layoutName(spec.layout),
            "profile": spec.profile.rawValue,
            "sampleRate": seq.sampleRate,
            "expected": [
                "referenceSpeaker": r.referenceSpeaker?.name ?? NSNull(),
                "anchoredOnSync": r.anchoredOnSync,
                "sameSource": r.sameSource,
                "phoneMovedCm": num(r.phoneMovedCm ?? .nan),
                "roomRt60Seconds": num(r.roomRt60Seconds ?? .nan),
                "latencySamples": r.latencySamples ?? NSNull(),
                "syncs": r.syncs.map { ["heard": $0.heard] },
                "speakers": speakers,
            ],
            "truth": truth,
            "sequence": [
                "sampleRate": seq.sampleRate,
                "rmsDBFS": seq.rmsDBFS,
                "totalSamples": seq.totalSamples,
                "durationSeconds": seq.durationSeconds,
                "sweepCount": seq.sweep.count,
                "schedule": slots,
            ],
            "recording": ["encoding": "float32le-base64", "samples": rec.count, "data": base64(rec)],
        ]
    }

    func testWriteFixtures() throws {
        let dir = Self.directory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var list: [[String: Any]] = []
        for spec in Self.specs { list.append(try Self.fixture(spec)) }
        let root: [String: Any] = [
            "about": "Written by Tests/RoomCheckTests/FixturesTests.swift. Read by web/test/fixtures.test.ts.",
            "tolerance": [
                "arrivalSamples": Self.arrivalToleranceSamples,
                "levelDb": Self.levelToleranceDb,
                "subArrivalMs": Self.subArrivalToleranceMs,
                "phoneMovedCm": Self.phoneMovedToleranceCm,
                "rt60Seconds": Self.rt60ToleranceSeconds,
            ],
            "fixtures": list,
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        try data.write(to: dir.appendingPathComponent("fixtures.json"), options: .atomic)
        XCTAssertEqual(list.count, Self.specs.count)
    }
}
