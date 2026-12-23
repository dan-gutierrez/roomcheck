import Foundation

/// A speaker in a multi-channel layout.
public enum Speaker: String, CaseIterable, Equatable, Hashable, Sendable {
    case l = "L", r = "R", c = "C", lfe = "LFE"
    case ls = "Ls", rs = "Rs", rls = "Rls", rrs = "Rrs"

    public var name: String { rawValue }
}

/// The speakers of a 2.0, 5.1 or 7.1 layout, and the calibration rules that
/// apply to them. The channel order is the order of the matching multichannel
/// layout: L, R, C, LFE, Ls, Rs (and Rls, Rrs for 7.1).
public struct SpeakerLayout: Equatable, Sendable {
    public let channels: Int
    /// Speakers in output-channel order.
    public let speakers: [Speaker]

    public static let stereo = SpeakerLayout(channels: 2, speakers: [.l, .r])
    public static let fiveOne = SpeakerLayout(channels: 6, speakers: [.l, .r, .c, .lfe, .ls, .rs])
    public static let sevenOne = SpeakerLayout(
        channels: 8, speakers: [.l, .r, .c, .lfe, .ls, .rs, .rls, .rrs])

    /// The layout for a negotiated channel count: 8 or more gives 7.1, 6 or 7
    /// gives 5.1, anything else gives stereo.
    public static func forChannelCount(_ count: Int) -> SpeakerLayout {
        switch count {
        case 8...: return .sevenOne
        case 6, 7: return .fiveOne
        default: return .stereo
        }
    }

    /// Speaker names in output-channel order.
    public var names: [String] { speakers.map(\.name) }
    /// True when the layout has side surround speakers.
    public var hasSurround: Bool { speakers.contains { $0 == .ls || $0 == .rs } }

    // MARK: Test tone order

    /// The order the test tone visits speakers: front left, centre, front
    /// right, then round the back (right side, rear right, rear left, left
    /// side), the subwoofer last. Stereo is L then R and nothing else.
    public var toneOrder: [Speaker] {
        let walk: [Speaker] = [.l, .c, .r, .rs, .rrs, .rls, .ls, .lfe]
        return walk.filter { speakers.contains($0) }
    }

    /// The speaker after `current` in the tone order, wrapping at the end.
    public func nextTone(after current: Speaker) -> Speaker? {
        let order = toneOrder
        guard let i = order.firstIndex(of: current) else { return order.first }
        return order[(i + 1) % order.count]
    }

    /// The speaker before `current` in the tone order, wrapping at the start.
    public func previousTone(before current: Speaker) -> Speaker? {
        let order = toneOrder
        guard let i = order.firstIndex(of: current) else { return order.last }
        return order[(i + order.count - 1) % order.count]
    }

    // MARK: Level trim

    /// The range a level trim may take, dB.
    public static let trimRangeDb: ClosedRange<Double> = -24...24
    /// Step size of a level trim, dB.
    public static let trimStepDb = 0.5

    /// `db` clamped to the range and snapped to the nearest step.
    public static func clampedTrim(_ db: Double) -> Double {
        guard db.isFinite else { return 0 }
        let snapped = (db / trimStepDb).rounded() * trimStepDb
        return min(max(snapped, trimRangeDb.lowerBound), trimRangeDb.upperBound)
    }

    /// One step up or down from `db`, clamped.
    public static func steppedTrim(_ db: Double, up: Bool) -> Double {
        clampedTrim(clampedTrim(db) + (up ? trimStepDb : -trimStepDb))
    }

    // MARK: Distance and delay

    /// Speed of sound in air at 20 C, metres per second.
    public static let speedOfSound = 343.0
    /// Longest distance treated as valid, metres.
    public static let maxDistanceM = 30.0

    /// Milliseconds a sound takes to travel `metres`.
    public static func delayMs(forMetres metres: Double) -> Double {
        guard metres.isFinite, metres > 0 else { return 0 }
        return metres / speedOfSound * 1000
    }

    /// Per-speaker delay in ms that lines every speaker up with the farthest
    /// one: the nearer speakers wait. Speakers without a usable distance are
    /// left out.
    public static func alignmentDelaysMs(distancesM: [Speaker: Double]) -> [Speaker: Double] {
        let valid = distancesM.filter { $0.value.isFinite && $0.value > 0 }
        guard let farthest = valid.values.max() else { return [:] }
        return valid.mapValues { delayMs(forMetres: farthest - $0) }
    }
}
