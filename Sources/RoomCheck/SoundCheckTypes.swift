import Foundation

/// One speaker's slot in the stimulus sequence: when its sweep starts, in
/// milliseconds from the start of the sequence.
public struct SoundCheckSlot: Equatable, Sendable {
    public var speaker: Speaker
    public var offsetMs: Double
    public init(speaker: Speaker, offsetMs: Double) {
        self.speaker = speaker
        self.offsetMs = offsetMs
    }
}

/// What the analysis measured for one speaker from the one recording.
public struct SoundCheckSpeakerResult: Equatable, Sendable {
    public var speaker: Speaker
    /// Arrival in ms relative to the reference speaker (0 for the reference).
    /// Nil when the speaker was not heard.
    public var arrivalMs: Double?
    /// Level in dB relative to the mean of the heard speakers.
    public var levelDb: Double?
    /// 0 to 1; how sure the analysis is.
    public var confidence: Double
    /// True when the speaker could not be found in the recording.
    public var missing: Bool
    /// Reverberation time in seconds, when it could be read.
    public var rt60Seconds: Double?

    public init(speaker: Speaker, arrivalMs: Double?, levelDb: Double?, confidence: Double,
                missing: Bool, rt60Seconds: Double? = nil) {
        self.speaker = speaker
        self.arrivalMs = arrivalMs
        self.levelDb = levelDb
        self.confidence = confidence
        self.missing = missing
        self.rt60Seconds = rt60Seconds
    }
}
