// Reads one mono recording of a `SoundCheckSequence` and finds each speaker's
// arrival, level and whether it was heard.
//
// - The labels are anchored on the two all-channel sync sweeps: the one
//   alignment of the whole schedule that hears both syncs.
// - A speaker is heard only if its peak stands 20 dB over the noise-only start
//   and 20 dB over the 20 ms before its window (the onset test).
// - Its arrival is the earliest peak within 10 dB of the window's loudest,
//   refined to a fraction of a sample.
// - Its level is the energy over ±12 samples around that peak.
// - The subwoofer is judged in its own band, from its own low sweep.
// - The closing sync measures a phone that moved, and arrival and level
//   spreads near zero say every speaker played the same sound.

import { convolve } from './fft'
import { slidingMax, upperMedian, zeroPhaseHighpass, zeroPhaseLowpass } from './dsp'
import { SPEED_OF_SOUND, alignmentDelaysMs, type Speaker } from './speakers'
import { startSample, type SoundCheckSequence } from './sequence'

/** One speaker as measured. */
export interface SpeakerAnalysis {
  speaker: Speaker
  /** Arrival minus scheduled offset, relative to the reference speaker, ms. Null when missing. */
  arrivalMs: number | null
  /** Level in dB relative to the mean of the heard speakers (the subwoofer: its band against the
   * other speakers in the same band). Null when missing. */
  levelDb: number | null
  /** Impulse-response peak over the median of the deconvolved noise, dB. */
  peakToNoiseDb: number
  /** 0 to 1. */
  confidence: number
  missing: boolean
  /** Broadband T20 reverberation time in seconds, when it could be read. */
  rt60Seconds: number | null
  /** The peak over the median of the 20 ms before its search window (the onset test), dB. */
  onsetDb: number
  /** True for the subwoofer, which is judged in its own band from its own low sweep. */
  judgedInBand: boolean
}

/** One sync sweep as heard. */
export interface SyncAnalysis {
  heard: boolean
  /** Peak over the noise-only start's median, dB. */
  peakToNoiseDb: number
  /** Peak over the 20 ms before its window, dB. */
  onsetDb: number
}

/** The analysis of one recording. */
export interface AnalysisResult {
  /** The speaker every arrival is relative to. Null when no speaker was heard. */
  referenceSpeaker: Speaker | null
  speakers: SpeakerAnalysis[]
  /** True when the labels were anchored on both sync sweeps. */
  anchoredOnSync: boolean
  /** The opening sync, then the closing one, in schedule order. */
  syncs: SyncAnalysis[]
  /** How far the phone moved between the opening and the closing sync, centimetres. Null unless both were heard. */
  phoneMovedCm: number | null
  /** Every heard speaker arrived and sounded the same (a soundbar, or a receiver sending the same sound everywhere). */
  sameSource: boolean
  /** The room's broadband RT60 from the closing sync's tail, cut at the noise floor + 5 dB. */
  roomRt60Seconds: number | null
  /** The recording sample the schedule was laid on. */
  latencySamples: number | null
}

/** The result for `speaker`, or undefined when the layout has no such speaker. */
export function analysisFor(result: AnalysisResult, speaker: Speaker): SpeakerAnalysis | undefined {
  return result.speakers.find((s) => s.speaker === speaker)
}

/** The phone moved at least `phoneMovedThresholdCm` between the syncs. */
export function phoneMoved(result: AnalysisResult): boolean {
  return (result.phoneMovedCm ?? 0) >= PHONE_MOVED_THRESHOLD_CM
}

/** Heard speakers' distance difference to the reference, metres (negative = nearer). Missing speakers are left out. */
export function relativeDistancesM(result: AnalysisResult): Partial<Record<Speaker, number>> {
  const out: Partial<Record<Speaker, number>> = {}
  for (const s of result.speakers) {
    if (s.arrivalMs !== null) out[s.speaker] = (s.arrivalMs / 1000) * SPEED_OF_SOUND
  }
  return out
}

/**
 * Absolute distances given the reference speaker's distance. A speaker whose
 * result is not above zero metres is left out, never reported as 0.
 */
export function distancesM(result: AnalysisResult, referenceDistanceM: number): Partial<Record<Speaker, number>> {
  if (!Number.isFinite(referenceDistanceM) || referenceDistanceM <= 0) return {}
  const rel = relativeDistancesM(result)
  const out: Partial<Record<Speaker, number>> = {}
  for (const k of Object.keys(rel) as Speaker[]) {
    const v = referenceDistanceM + (rel[k] as number)
    if (v > 0) out[k] = v
  }
  return out
}

/** Per-speaker alignment delays in ms given the reference speaker's distance. */
export function alignmentDelays(result: AnalysisResult, referenceDistanceM: number): Partial<Record<Speaker, number>> {
  return alignmentDelaysMs(distancesM(result, referenceDistanceM))
}

// MARK: Named defaults (checked on synthetic rooms only)

export const MAX_ARRIVAL_SPREAD_MS = 30.0
export const SEARCH_RADIUS_MS = 60.0
export const HEARD_THRESHOLD_DB = 20.0
export const ONSET_THRESHOLD_DB = 20.0
export const ONSET_WINDOW_MS = 20.0
export const SUB_ONSET_WINDOW_MS = 50.0
export const FIRST_ARRIVAL_WITHIN_DB = 10.0
export const FIRST_ARRIVAL_LOOKAHEAD_SAMPLES = 8
export const LEVEL_HALF_WIDTH_SAMPLES = 12
export const FULL_CONFIDENCE_DB = 40.0
export const SUB_BAND_HZ = 200.0
export const SUB_LEVEL_HALF_WINDOW_MS = 25.0
export const SUB_ENVELOPE_HZ = 100.0
export const SUB_FIRST_ARRIVAL_LOOKAHEAD_MS = 10.0
/** Fraction of the peak within which the subwoofer's envelope counts as the top of its hump. */
export const SUB_PEAK_TOLERANCE = 1e-3
export const MIN_OWN_DECAY_SECONDS = 0.5
export const PHONE_MOVED_THRESHOLD_CM = 15.0
export const MOVEMENT_MAX_LAG_MS = 5.0
export const SAME_SOURCE_MIN_SPEAKERS = 3
export const SAME_SOURCE_ARRIVAL_SPREAD_MS = 0.1
export const SAME_SOURCE_LEVEL_SPREAD_DB = 0.5

const HARMONIC_CLEARANCE_ORDER = 6.0
const HARMONIC_CLEARANCE_EXTRA_SECONDS = 0.01
const MIN_NOISE_WINDOW = 1024
const DECAY_PREROLL_SECONDS = 0.005
const MOVEMENT_WINDOW_MS = 40.0
const MOVEMENT_LEAD_MS = 5.0
const CM_PER_M = 100.0
const MS_PER_SECOND = 1000.0
/** A dB figure for "nothing under it": a peak over a zero floor. */
const UNBOUNDED = 200.0

interface Found {
  heard: boolean
  peakIndex: number
  /** Sub-sample position minus the slot's nominal index. */
  lag: number
  snrDb: number
  onsetDb: number
  /** 10·log10 of the ±12-sample energy (main) or the calibrated band energy (sub). */
  levelDb: number
}

type Noise = { median: number; power: number }

/**
 * Analyses `recording` (mono, at `sequence.sampleRate`). The recording may
 * start any time before the first sweep; its start does not need to line up
 * with the playback's.
 */
export function analyze(recording: ArrayLike<number>, sequence: SoundCheckSequence, referenceSpeaker?: Speaker | null): AnalysisResult {
  return analyzeWithAnchor(recording, sequence, referenceSpeaker ?? sequence.retestReference ?? null, null)
}

/**
 * As `analyze`, with the anchor given, as an earlier analysis of the same
 * take found it (`AnalysisResult.latencySamples`). Null finds it.
 */
export function analyzeWithAnchor(
  recording: ArrayLike<number>,
  sequence: SoundCheckSequence,
  referenceSpeaker: Speaker | null,
  latencySamples: number | null,
): AnalysisResult {
  const reader = new Reader(recording, sequence)
  if (!reader.valid) return allMissing(sequence)
  let anchor: { L: number; onSync: boolean }
  if (latencySamples !== null) anchor = { L: latencySamples, onSync: reader.syncsHeard(latencySamples) }
  else anchor = reader.anchor()
  return reader.result(anchor.L, anchor.onSync, referenceSpeaker)
}

function allMissing(sequence: SoundCheckSequence): AnalysisResult {
  return {
    referenceSpeaker: null,
    speakers: sequence.slots.map((s) => ({
      speaker: s.speaker as Speaker,
      arrivalMs: null,
      levelDb: null,
      peakToNoiseDb: 0,
      confidence: 0,
      missing: true,
      rt60Seconds: null,
      onsetDb: 0,
      judgedInBand: s.speaker === 'LFE',
    })),
    anchoredOnSync: false,
    syncs: [],
    phoneMovedCm: null,
    sameSource: false,
    roomRt60Seconds: null,
    latencySamples: null,
  }
}

/** The deconvolved recording and everything that depends only on it. */
class Reader {
  readonly recording: ArrayLike<number>
  readonly sequence: SoundCheckSequence
  readonly n: number
  readonly sr: number
  readonly conv: Float64Array
  readonly env: Float64Array
  readonly offsets: number[]
  readonly radius: number
  readonly clearance: number

  /** False when the recording is too short to analyse. */
  readonly valid: boolean

  constructor(recording: ArrayLike<number>, sequence: SoundCheckSequence) {
    const n = sequence.sweep.length
    this.recording = recording
    this.sequence = sequence
    this.n = n
    this.sr = sequence.sampleRate
    this.conv = new Float64Array(0)
    this.env = new Float64Array(0)
    this.valid = false
    if (recording.length <= n) {
      this.offsets = []
      this.radius = 1
      this.clearance = 0
      return
    }
    // One deconvolution of the whole recording. Index p + n - 1 holds a sweep that started at p.
    const conv = convolve(recording, sequence.inverseFilter)
    const env = new Float64Array(conv.length)
    for (let i = 0; i < conv.length; i++) env[i] = Math.abs(conv[i])
    this.conv = conv
    this.env = env
    this.offsets = sequence.schedule.map((s) => startSample(sequence, s))
    this.radius = Math.max(1, Math.round((SEARCH_RADIUS_MS / MS_PER_SECOND) * sequence.sampleRate))
    const rate = sequence.sweepSeconds / Math.log(sequence.endHz / sequence.startHz)
    this.clearance = Math.trunc((rate * Math.log(HARMONIC_CLEARANCE_ORDER) + HARMONIC_CLEARANCE_EXTRA_SECONDS) * sequence.sampleRate)
    this.valid = conv.length > 0
  }

  nominal(k: number, L: number): number {
    return L + this.offsets[k] + this.n - 1
  }

  /**
   * The noise-only start of the deconvolved recording at anchor `L`: from the
   * first full deconvolution to `margin` samples before the opening sync's
   * window. Null when shorter than `MIN_NOISE_WINDOW`.
   */
  preroll(L: number, margin?: number): [number, number] | null {
    const lo = this.n - 1
    const hi = Math.min(this.env.length, this.nominal(0, L) - (margin ?? this.clearance) - this.radius)
    return hi - lo >= MIN_NOISE_WINDOW ? [lo, hi] : null
  }

  /**
   * The anchor: the alignment of the whole schedule (syncs and speakers) that
   * hears most. A shift by one slot loses a whole sync, so when both syncs are
   * heard there it is the true one. When they are not, the speaker slots alone
   * decide, and the result says so.
   */
  anchor(): { L: number; onSync: boolean } {
    const tol = Math.max(1, Math.round((MAX_ARRIVAL_SPREAD_MS / MS_PER_SECOND) * this.sr))
    const near = slidingMax(this.env, tol)
    const kinds = this.sequence.schedule.map((s) => s.kind)
    const allSlots = kinds.map((_, i) => i).filter((i) => kinds[i] !== 'sub')
    const all = this.best(near, allSlots)
    if (this.syncsHeard(all)) return { L: all, onSync: true }
    const speakers = kinds.map((_, i) => i).filter((i) => kinds[i] === 'speaker')
    return { L: speakers.length === 0 ? all : this.best(near, speakers), onSync: false }
  }

  /** First L that maximises the sum of near[nominal(k, L)] over `slots`. */
  private best(near: Float64Array, slots: number[]): number {
    const count = this.recording.length
    const score = new Float64Array(count)
    for (const k of slots) {
      const c = this.offsets[k] + this.n - 1
      const m = Math.min(count, near.length - c)
      if (m <= 0) continue
      for (let i = 0; i < m; i++) score[i] += near[c + i]
    }
    let bestL = 0
    let bestScore = -1
    for (let L = 0; L < count; L++) {
      if (score[L] > bestScore) {
        bestScore = score[L]
        bestL = L
      }
    }
    return bestL
  }

  syncsHeard(L: number): boolean {
    const syncs = this.sequence.schedule.map((s, i) => (s.kind === 'sync' ? i : -1)).filter((i) => i >= 0)
    const pre = this.prerollNoise(L)
    return syncs.length > 0 && syncs.every((k) => this.find(k, L, pre).heard)
  }

  /** Noise median and mean power of the noise-only start at `L`, or null. */
  prerollNoise(L: number, margin?: number, signal: ArrayLike<number> = this.conv, magnitude: ArrayLike<number> = this.env): Noise | null {
    const r = this.preroll(L, margin)
    return r ? this.stats(signal, magnitude, r[0], r[1]) : null
  }

  /**
   * Noise median and mean power for slot `k` at `L`: the noise-only start when
   * there is one, else the slot's own neighbourhood.
   */
  noise(k: number, L: number, signal: ArrayLike<number>, magnitude: ArrayLike<number>, pre: Noise | null): Noise {
    if (pre) return pre
    const nom = this.nominal(k, L)
    let lo = nom + this.radius + 1
    let hi = Math.min(magnitude.length, nom + slotPitchSafe(this.sequence))
    if (hi - lo < MIN_NOISE_WINDOW) {
      hi = Math.max(0, nom - this.radius)
      lo = Math.max(0, hi - slotPitchSafe(this.sequence))
    }
    if (!(hi - lo >= 1 && lo >= 0 && hi <= magnitude.length)) return { median: 0, power: 0 }
    return this.stats(signal, magnitude, lo, hi)
  }

  private stats(signal: ArrayLike<number>, magnitude: ArrayLike<number>, lo: number, hi: number): Noise {
    let power = 0
    for (let i = lo; i < hi; i++) power += signal[i] * signal[i]
    power /= hi - lo
    return { median: upperMedian(magnitude, lo, hi), power }
  }

  /** A sync or speaker slot (main sweep) at anchor `L`. */
  find(k: number, L: number, pre: Noise | null): Found {
    const nom = this.nominal(k, L)
    const lo = Math.max(0, nom - this.radius)
    const hi = Math.min(this.env.length - 1, nom + this.radius)
    if (lo > hi) return { heard: false, peakIndex: nom, lag: 0, snrDb: 0, onsetDb: 0, levelDb: -300 }
    let pi = lo
    let pv = 0
    for (let i = lo; i <= hi; i++) {
      if (this.env[i] > pv) {
        pv = this.env[i]
        pi = i
      }
    }
    // First arrival: the earliest peak within FIRST_ARRIVAL_WITHIN_DB of the loudest.
    const bar = pv * Math.pow(10, -FIRST_ARRIVAL_WITHIN_DB / 20)
    let first = -1
    for (let i = lo; i <= pi; i++) {
      if (this.env[i] >= bar) {
        first = i
        break
      }
    }
    if (first >= 0) {
      let j = first
      let v = this.env[first]
      const end = Math.min(pi, first + FIRST_ARRIVAL_LOOKAHEAD_SAMPLES)
      for (let i = first; i <= end; i++) {
        if (this.env[i] > v) {
          v = this.env[i]
          j = i
        }
      }
      pi = j
      pv = v
    }
    const noise = this.noise(k, L, this.conv, this.env, pre)
    const snr = db(pv, noise.median)
    const onset = this.onsetDb(pv, lo, this.env, ONSET_WINDOW_MS)
    let e = 0
    const a = Math.max(0, pi - LEVEL_HALF_WIDTH_SAMPLES)
    const b = Math.min(this.conv.length - 1, pi + LEVEL_HALF_WIDTH_SAMPLES)
    for (let i = a; i <= b; i++) e += this.conv[i] * this.conv[i]
    return {
      heard: snr >= HEARD_THRESHOLD_DB && onset >= ONSET_THRESHOLD_DB,
      peakIndex: pi,
      lag: parabolic(this.env, pi) - nom,
      snrDb: snr,
      onsetDb: onset,
      levelDb: 10 * Math.log10(Math.max(e, 1e-30)),
    }
  }

  onsetDb(peak: number, windowStart: number, magnitude: ArrayLike<number>, ms: number): number {
    const hi = windowStart
    const from = Math.max(0, hi - Math.trunc((ms / MS_PER_SECOND) * this.sr))
    if (hi - from <= 16) return UNBOUNDED
    return db(peak, upperMedian(magnitude, from, hi))
  }

  result(L: number, anchoredOnSync: boolean, referenceSpeaker: Speaker | null): AnalysisResult {
    const schedule = this.sequence.schedule
    const pre = this.prerollNoise(L)
    const found: (Found | undefined)[] = schedule.map(() => undefined)
    for (let k = 0; k < schedule.length; k++) if (schedule[k].kind !== 'sub') found[k] = this.find(k, L, pre)
    const subBand = SubBand.create(this, L)
    for (let k = 0; k < schedule.length; k++) if (schedule[k].kind === 'sub') found[k] = subBand ? subBand.find(k) : undefined

    const speakerIdx = schedule.map((s, i) => (s.kind === 'speaker' ? i : -1)).filter((i) => i >= 0)
    const subIdx = schedule.map((s, i) => (s.kind === 'sub' ? i : -1)).filter((i) => i >= 0)
    const syncIdx = schedule.map((s, i) => (s.kind === 'sync' ? i : -1)).filter((i) => i >= 0)
    const heard = (k: number): boolean => found[k]?.heard ?? false

    // Reference: the asked one if heard, else the first heard speaker, else a heard subwoofer.
    let ref = -1
    if (referenceSpeaker) {
      const k = schedule.findIndex((s) => s.speaker === referenceSpeaker)
      if (k >= 0 && heard(k)) ref = k
    }
    if (ref < 0) ref = speakerIdx.find(heard) ?? subIdx.find(heard) ?? -1
    const syncs: SyncAnalysis[] = syncIdx.map((k) => ({
      heard: heard(k),
      peakToNoiseDb: found[k]?.snrDb ?? 0,
      onsetDb: found[k]?.onsetDb ?? 0,
    }))
    const out = allMissing(this.sequence)
    out.anchoredOnSync = anchoredOnSync
    out.syncs = syncs
    if (ref < 0 || !found[ref]) return out
    const refFound = found[ref] as Found

    // Levels: speakers against their mean; the subwoofer's band against theirs in the same band.
    const heardSpeakers = speakerIdx.filter(heard)
    const meanDb =
      heardSpeakers.length === 0
        ? 0
        : heardSpeakers.reduce((sum, k) => sum + (found[k] as Found).levelDb, 0) / heardSpeakers.length
    const speakersBandDb = subBand ? subBand.speakersBandDb(heardSpeakers.map((k) => (found[k] as Found).peakIndex)) : null

    // Decay: the room's from the closing sync's tail; each speaker's own when its window is long enough.
    const lastSync = syncIdx[syncIdx.length - 1]
    let roomRt60: number | null = null
    if (lastSync !== undefined && heard(lastSync)) {
      roomRt60 = this.decay((found[lastSync] as Found).peakIndex, this.recording.length, L, lastSync, pre)?.rt60 ?? null
    }

    const speakers: SpeakerAnalysis[] = []
    for (let k = 0; k < schedule.length; k++) {
      const speaker = schedule[k].speaker
      if (!speaker) continue
      const isSub = schedule[k].kind === 'sub'
      const f = found[k]
      if (!f || !f.heard) {
        speakers.push({
          speaker,
          arrivalMs: null,
          levelDb: null,
          peakToNoiseDb: f?.snrDb ?? 0,
          confidence: 0,
          missing: true,
          rt60Seconds: null,
          onsetDb: f?.onsetDb ?? 0,
          judgedInBand: isSub,
        })
        continue
      }
      const level = isSub ? f.levelDb - (speakersBandDb ?? f.levelDb) : f.levelDb - meanDb
      let rt60 = roomRt60
      if (!isSub) {
        const next = k + 1 < schedule.length ? this.nominal(k + 1, L) - this.radius - this.clearance : this.recording.length
        if ((next - f.peakIndex) / this.sr >= MIN_OWN_DECAY_SECONDS) {
          const own = this.decay(f.peakIndex, next, L, k, pre)
          if (own && own.rt60 !== null) rt60 = own.rt60
        }
      }
      speakers.push({
        speaker,
        arrivalMs: ((f.lag - refFound.lag) / this.sr) * MS_PER_SECOND,
        levelDb: level,
        peakToNoiseDb: f.snrDb,
        confidence: Math.min(1, Math.max(0, f.snrDb / FULL_CONFIDENCE_DB)),
        missing: false,
        rt60Seconds: rt60,
        onsetDb: f.onsetDb,
        judgedInBand: isSub,
      })
    }
    out.referenceSpeaker = schedule[ref].speaker
    out.speakers = speakers
    out.anchoredOnSync = anchoredOnSync
    out.syncs = syncs
    out.latencySamples = L
    out.roomRt60Seconds = roomRt60
    if (syncIdx.length >= 2) {
      const a = found[syncIdx[0]]
      const b = found[syncIdx[syncIdx.length - 1]]
      if (a && b && a.heard && b.heard) {
        out.phoneMovedCm = this.movementCm(a, syncIdx[0], syncIdx[syncIdx.length - 1], L)
      }
    }
    out.sameSource = sameSource(out.speakers.filter((s) => !s.missing && !s.judgedInBand))
    return out
  }

  /** The deconvolved response from 5 ms before `peak` up to `end`, cut at the noise floor + 5 dB. */
  decay(peak: number, end: number, L: number, slot: number, pre: Noise | null): { rt60: number | null } | null {
    const start = Math.max(0, peak - Math.trunc(DECAY_PREROLL_SECONDS * this.sr))
    const stop = Math.min(end, this.conv.length)
    if (!(stop - start > Math.trunc((MIN_OWN_DECAY_SECONDS * this.sr) / 2))) return null
    const noise = this.noise(slot, L, this.conv, this.env, pre)
    const ir = truncatedAtNoiseFloor(slice(this.conv, start, stop), noise.power, this.sr)
    return { rt60: decayStats(ir, this.sr)?.rt60 ?? null }
  }

  /**
   * How far the phone moved between the syncs: the lag that best lines up the
   * closing sync's deconvolved cluster with the opening one's, in centimetres.
   */
  movementCm(a: Found, k0: number, k1: number, L: number): number | null {
    const lead = Math.trunc((MOVEMENT_LEAD_MS / MS_PER_SECOND) * this.sr)
    const width = Math.trunc((MOVEMENT_WINDOW_MS / MS_PER_SECOND) * this.sr)
    const maxLag = Math.trunc((MOVEMENT_MAX_LAG_MS / MS_PER_SECOND) * this.sr)
    const from0 = a.peakIndex - lead
    const from1 = from0 - this.nominal(k0, L) + this.nominal(k1, L)
    if (!(from0 >= 0 && from1 - maxLag >= 0 && from1 + maxLag + width <= this.conv.length && from0 + width <= this.conv.length)) {
      return null
    }
    const corr = new Float64Array(2 * maxLag + 1)
    for (let t = -maxLag; t <= maxLag; t++) {
      let d = 0
      const o = from1 + t
      for (let i = 0; i < width; i++) d += this.conv[from0 + i] * this.conv[o + i]
      corr[t + maxLag] = d
    }
    let j = 0
    for (let i = 0; i < corr.length; i++) if (corr[i] > corr[j]) j = i
    let shift = j - maxLag
    if (j > 0 && j + 1 < corr.length) {
      const den = corr[j - 1] - 2 * corr[j] + corr[j + 1]
      if (den < 0) shift += (0.5 * (corr[j - 1] - corr[j + 1])) / den
    }
    return ((Math.abs(shift) / this.sr) * SPEED_OF_SOUND) * CM_PER_M
  }
}

/** The recording through the subwoofer's own inverse, judged under SUB_BAND_HZ with zero-phase filters. */
class SubBand {
  readonly reader: Reader
  readonly L: number
  readonly band: Float64Array
  readonly mag: Float64Array
  readonly calibrationDb: number

  static create(reader: Reader, L: number): SubBand | null {
    const seq = reader.sequence
    if (!seq.schedule.some((s) => s.kind === 'sub')) return null
    const sub = convolve(reader.recording, seq.subInverseFilter)
    if (sub.length === 0) return null
    const band = zeroPhaseLowpass(sub, SUB_BAND_HZ, reader.sr)
    // A smooth envelope (RMS): the band's own impulse has side lobes about 8 dB under its peak and
    // 4 ms away, which a raw magnitude would take for a first arrival.
    const squared = new Float64Array(band.length)
    for (let i = 0; i < band.length; i++) squared[i] = band[i] * band[i]
    const smooth = zeroPhaseLowpass(squared, SUB_ENVELOPE_HZ, reader.sr)
    const mag = new Float64Array(smooth.length)
    for (let i = 0; i < smooth.length; i++) mag[i] = Math.sqrt(Math.max(0, smooth[i]))
    const n = seq.sweep.length
    const half = Math.trunc((SUB_LEVEL_HALF_WINDOW_MS / MS_PER_SECOND) * reader.sr)
    const mainRef = bandEnergyDb(convolve(seq.sweep, seq.inverseFilter), n - 1, half, seq, false)
    const subRef = bandEnergyDb(convolve(seq.subSweep, seq.subInverseFilter), n - 1, half, seq, false)
    return new SubBand(reader, L, band, mag, mainRef - subRef)
  }

  private constructor(reader: Reader, L: number, band: Float64Array, mag: Float64Array, calibrationDb: number) {
    this.reader = reader
    this.L = L
    this.band = band
    this.mag = mag
    this.calibrationDb = calibrationDb
  }

  find(k: number): Found {
    const r = this.reader
    const mag = this.mag
    const nom = r.nominal(k, this.L)
    const lo = Math.max(0, nom - r.radius)
    const hi = Math.min(mag.length - 1, nom + r.radius)
    if (lo > hi) return { heard: false, peakIndex: nom, lag: 0, snrDb: 0, onsetDb: 0, levelDb: -300 }
    let pi = lo
    let pv = 0
    for (let i = lo; i <= hi; i++) {
      if (mag[i] > pv) {
        pv = mag[i]
        pi = i
      }
    }
    // First arrival in band: in a live room the low band's echo tail can outweigh the direct sound,
    // so the arrival is the earliest hump within FIRST_ARRIVAL_WITHIN_DB of the loudest.
    const bar = pv * Math.pow(10, -FIRST_ARRIVAL_WITHIN_DB / 20)
    let first = -1
    for (let i = lo; i <= pi; i++) {
      if (mag[i] >= bar) {
        first = i
        break
      }
    }
    if (first >= 0) {
      const lookahead = Math.trunc((SUB_FIRST_ARRIVAL_LOOKAHEAD_MS / MS_PER_SECOND) * r.sr)
      let j = first
      let v = mag[first]
      const end = Math.min(pi, first + lookahead)
      for (let i = first; i <= end; i++) {
        if (mag[i] > v) {
          v = mag[i]
          j = i
        }
      }
      pi = j
      pv = v
    }
    // The opening sync's main sweep smears through the low inverse up to a whole sweep before its
    // own window, so the subwoofer's noise-only start ends a sweep earlier.
    const pre = r.prerollNoise(this.L, r.n, this.band, mag)
    const noise = r.noise(k, this.L, this.band, mag, pre)
    const snr = db(pv, noise.median)
    const onset = r.onsetDb(pv, lo, mag, SUB_ONSET_WINDOW_MS)
    const half = Math.trunc((SUB_LEVEL_HALF_WINDOW_MS / MS_PER_SECOND) * r.sr)
    const level = bandEnergyDb(this.band, pi, half, r.sequence, true) + this.calibrationDb
    return {
      heard: snr >= HEARD_THRESHOLD_DB && onset >= ONSET_THRESHOLD_DB,
      peakIndex: pi,
      lag: subArrival(mag, pi, lo, hi) - nom,
      snrDb: snr,
      onsetDb: onset,
      levelDb: level,
    }
  }

  /** The heard speakers' mean energy in the same band and window, from the main deconvolution. */
  speakersBandDb(peaks: number[]): number | null {
    if (peaks.length === 0) return null
    const half = Math.trunc((SUB_LEVEL_HALF_WINDOW_MS / MS_PER_SECOND) * this.reader.sr)
    const pad = 4 * half
    let sum = 0
    for (const p of peaks) {
      const lo = Math.max(0, p - pad)
      const hi = Math.min(this.reader.conv.length, p + pad)
      const seg = zeroPhaseLowpass(slice(this.reader.conv, lo, hi), SUB_BAND_HZ, this.reader.sr)
      sum += bandEnergyDb(seg, p - lo, half, this.reader.sequence, true)
    }
    return sum / peaks.length
  }
}

// MARK: Helpers

export function db(peak: number, floor: number): number {
  return floor > 0 && peak > 0 ? 20 * Math.log10(peak / floor) : peak > 0 ? UNBOUNDED : 0
}

/** A view of `x[lo..hi)` that works for any ArrayLike; typed arrays share memory, plain arrays are copied. */
function slice(x: ArrayLike<number>, lo: number, hi?: number): ArrayLike<number> {
  if (x instanceof Float64Array || x instanceof Float32Array || x instanceof Int32Array) return x.subarray(lo, hi)
  return Array.prototype.slice.call(x, lo, hi) as number[]
}

/** Sub-sample peak position by a parabola through the peak and its neighbours. */
export function parabolic(x: ArrayLike<number>, i: number): number {
  if (!(i > 0 && i + 1 < x.length)) return i
  const a = x[i - 1]
  const b = x[i]
  const c = x[i + 1]
  const den = a - 2 * b + c
  return den < 0 ? i + (0.5 * (a - c)) / den : i
}

/**
 * The subwoofer's arrival in samples: the midpoint of the stretch of its
 * envelope within `tolerance` of the peak at `i`, searching no further than
 * `lo...hi`. Its envelope has a very flat top, so this moves smoothly with the
 * envelope where a parabola through three near-equal samples does not.
 */
export function subArrival(x: ArrayLike<number>, peak: number, lo: number, hi: number, tolerance = SUB_PEAK_TOLERANCE): number {
  const top = x[peak]
  if (!(top > 0) || lo > peak || peak > hi) return peak
  const bar = top * (1 - tolerance)
  let left = peak
  let right = peak
  while (left > lo && x[left - 1] >= bar) left--
  while (right < hi && x[right + 1] >= bar) right++
  return (left + right) / 2
}

/** Energy (dB) of `x` over ±`half` around `center`, in the band from the main sweep's start to SUB_BAND_HZ. */
export function bandEnergyDb(x: ArrayLike<number>, center: number, half: number, sequence: SoundCheckSequence, lowpassed = false): number {
  const pad = 4 * half
  const lo = Math.max(0, center - pad)
  const hi = Math.min(x.length, center + pad + 1)
  if (hi <= lo) return -300
  let seg: ArrayLike<number> = lo === 0 && hi === x.length ? x : slice(x, lo, hi)
  if (!lowpassed) seg = zeroPhaseLowpass(seg, SUB_BAND_HZ, sequence.sampleRate)
  seg = zeroPhaseHighpass(seg, sequence.startHz, sequence.sampleRate)
  const c = center - lo
  let e = 0
  const a = Math.max(0, c - half)
  const b = Math.min(seg.length - 1, c + half)
  for (let i = a; i <= b; i++) e += seg[i] * seg[i]
  return 10 * Math.log10(Math.max(e, 1e-30))
}

/**
 * Every heard speaker arrived within SAME_SOURCE_ARRIVAL_SPREAD_MS and sounded
 * within SAME_SOURCE_LEVEL_SPREAD_DB of the others, and there are at least
 * SAME_SOURCE_MIN_SPEAKERS of them.
 */
export function sameSource(heard: SpeakerAnalysis[]): boolean {
  const arrivals = heard.map((s) => s.arrivalMs).filter((v): v is number => v !== null)
  const levels = heard.map((s) => s.levelDb).filter((v): v is number => v !== null)
  if (heard.length < SAME_SOURCE_MIN_SPEAKERS || arrivals.length !== heard.length || levels.length !== heard.length) return false
  return (
    Math.max(...arrivals) - Math.min(...arrivals) <= SAME_SOURCE_ARRIVAL_SPREAD_MS &&
    Math.max(...levels) - Math.min(...levels) <= SAME_SOURCE_LEVEL_SPREAD_DB
  )
}

/** Broadband decay statistics (seconds) from an impulse response. */
export interface DecayStats {
  /** T20-extrapolated reverberation time, clamped 0.1 to 3.0 s. */
  rt60: number
  /** r² of the -5 to -25 dB line fit. */
  r2: number
  /** How far (dB, positive) the curve has fallen three quarters of the way through. */
  rangeDB: number
}

/** A decay tail is cut where it falls to the noise floor plus this many dB. */
export const TAIL_CUT_MARGIN_DB = 5.0
export const TAIL_CUT_BLOCK_SECONDS = 0.01
export const TAIL_CUT_HOLD_SECONDS = 0.02

/** `ir` cut at the first block (after TAIL_CUT_HOLD_SECONDS) whose mean power falls under the noise floor + margin. */
export function truncatedAtNoiseFloor(ir: ArrayLike<number>, noisePowerPerSample: number, sampleRate: number, marginDb = TAIL_CUT_MARGIN_DB): ArrayLike<number> {
  if (!(sampleRate > 0) || !Number.isFinite(noisePowerPerSample) || noisePowerPerSample <= 0) return ir
  const block = Math.max(1, Math.round(TAIL_CUT_BLOCK_SECONDS * sampleRate))
  const bar = noisePowerPerSample * Math.pow(10, marginDb / 10)
  let b = Math.round(TAIL_CUT_HOLD_SECONDS * sampleRate)
  while (b + block <= ir.length) {
    let power = 0
    for (let i = b; i < b + block; i++) power += ir[i] * ir[i]
    power /= block
    if (power < bar) return slice(ir, 0, b)
    b += block
  }
  return ir
}

/** Schroeder energy-decay curve in dB, from 0 dB downwards. Null for silent input. */
export function schroederDB(h: ArrayLike<number>): Float64Array | null {
  if (h.length === 0) return null
  const energy = new Float64Array(h.length)
  let acc = 0
  for (let i = h.length - 1; i >= 0; i--) {
    acc += h[i] * h[i]
    energy[i] = acc
  }
  if (!(acc > Number.EPSILON)) return null
  const out = new Float64Array(h.length)
  for (let i = 0; i < h.length; i++) out[i] = 10 * Math.log10(Math.max(energy[i] / acc, 1e-12))
  return out
}

/** T20 line fit on a Schroeder curve: least squares over -5 to -25 dB, RT60 clamped 0.1 to 3.0 s. */
export function t20Fit(dB: ArrayLike<number>, dt: number): { rt60: number; r2: number } | null {
  if (!(dt > 0) || dB.length < 16) return null
  let top = -1
  for (let i = 0; i < dB.length; i++) {
    if (dB[i] <= -5) {
      top = i
      break
    }
  }
  if (top < 0) return null
  let bottom = -1
  for (let i = top; i < dB.length; i++) {
    if (dB[i] <= -25) {
      bottom = i
      break
    }
  }
  if (bottom < 0) return null
  const points = bottom - top + 1
  if (points < 8) return null
  let sumX = 0
  let sumY = 0
  for (let i = top; i <= bottom; i++) {
    sumX += (i - top) * dt
    sumY += dB[i]
  }
  const meanX = sumX / points
  const meanY = sumY / points
  let sxx = 0
  let sxy = 0
  let syy = 0
  for (let i = top; i <= bottom; i++) {
    const dx = (i - top) * dt - meanX
    const dy = dB[i] - meanY
    sxx += dx * dx
    sxy += dx * dy
    syy += dy * dy
  }
  if (!(sxx > 0) || !(syy > 0)) return null
  const slope = sxy / sxx
  if (!(slope < 0)) return null
  const r2 = (sxy * sxy) / (sxx * syy)
  return { rt60: Math.min(Math.max(60.0 / -slope, 0.1), 3.0), r2 }
}

/** Broadband Schroeder + T20 decay statistics from an impulse response, or null. */
export function decayStats(impulseResponse: ArrayLike<number>, sampleRate: number): DecayStats | null {
  if (!(sampleRate > 0)) return null
  const curve = schroederDB(impulseResponse)
  if (!curve) return null
  const fit = t20Fit(curve, 1 / sampleRate)
  if (!fit) return null
  return { rt60: fit.rt60, r2: fit.r2, rangeDB: -curve[Math.floor((curve.length * 3) / 4)] }
}

function slotPitchSafe(sequence: SoundCheckSequence): number {
  return sequence.sweep.length + Math.round(sequence.gapSeconds * sequence.sampleRate)
}
