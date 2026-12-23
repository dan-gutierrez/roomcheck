// The stimulus a phone records: a lead-in, a sync sweep on every channel at
// once, one sweep per speaker in tone order (the subwoofer gets its own low
// sweep), a second sync sweep, then a tail of silence. Every sweep is an
// exponential sine sweep with an analytic inverse filter.

import type { Speaker, SpeakerLayout } from './speakers'
import { toneOrder } from './speakers'

/** The schedule and the sample buffers of one sound check. */
export interface SoundCheckSequence {
  layout: SpeakerLayout
  sampleRate: number
  sweepSeconds: number
  gapSeconds: number
  leadInSeconds: number
  tailSeconds: number
  startHz: number
  endHz: number
  subStartHz: number
  subEndHz: number
  rmsDBFS: number
  /** The whole schedule in play order: sync, the speakers (the subwoofer as a `sub` slot), sync. */
  schedule: SequenceSlot[]
  /** The speaker and subwoofer slots only, in play order. */
  slots: SequenceSlot[]
  /** The speaker whose sweep a re-test replays; null for a full sequence. */
  retestReference: Speaker | null
  /** The normalised main sweep every sync and speaker slot plays. */
  sweep: Float64Array
  /** Inverse filter of `sweep`. */
  inverseFilter: Float64Array
  /** The subwoofer's low sweep, 30 to 200 Hz, same length and RMS as `sweep`. */
  subSweep: Float64Array
  /** Inverse filter of `subSweep`. */
  subInverseFilter: Float64Array
  /** Length of every channel buffer: the closing sync plus the tail, in samples. */
  totalSamples: number
  /** Total length in seconds (`totalSamples / sampleRate`). */
  durationSeconds: number
}

export type SlotKind = 'sync' | 'speaker' | 'sub'

export interface SequenceSlot {
  kind: SlotKind
  speaker: Speaker | null
  /** Start of the slot, ms from the start of the buffers. */
  offsetMs: number
}

export type ProfileName = 'standard' | 'quick'

export const DEFAULT_SAMPLE_RATE = 48_000
export const DEFAULT_START_HZ = 60
export const DEFAULT_END_HZ = 16_000
export const SUB_START_HZ = 30
export const SUB_END_HZ = 200
export const DEFAULT_RMS_DBFS = -30
export const MAX_RMS_DBFS = -6

/** Timings of the two profiles. */
export function profileTimes(profile: ProfileName): {
  sweepSeconds: number
  gapSeconds: number
  leadInSeconds: number
  tailSeconds: number
} {
  return profile === 'standard'
    ? { sweepSeconds: 0.5, gapSeconds: 0.6, leadInSeconds: 0.25, tailSeconds: 0.6 }
    : { sweepSeconds: 0.25, gapSeconds: 0.1, leadInSeconds: 0, tailSeconds: 0.6 }
}

/** Gain per channel of a sync sweep: all channels together carry the power of one speaker's sweep. */
export function syncChannelGainDb(channels: number): number {
  return -10 * Math.log10(Math.max(1, channels))
}

/** Exponential (logarithmic) sine sweep from `f1` to `f2` Hz, equal energy per octave. */
export function exponentialSweep(
  sampleRate: number,
  duration: number,
  f1: number,
  f2: number,
  amplitude = 0.5,
  fadeSeconds = 0.01,
): Float64Array {
  if (!(sampleRate > 0 && duration > 0 && f1 > 0 && f2 > f1 && f2 < sampleRate / 2)) return new Float64Array(0)
  const n = Math.floor(duration * sampleRate)
  if (n <= 1) return new Float64Array(0)
  const L = duration / Math.log(f2 / f1)
  const out = new Float64Array(n)
  for (let i = 0; i < n; i++) {
    const t = i / sampleRate
    out[i] = Math.sin(2 * Math.PI * f1 * L * (Math.exp(t / L) - 1)) * amplitude
  }
  const fade = Math.min(Math.floor(fadeSeconds * sampleRate), Math.floor(n / 4))
  for (let i = 0; i < fade; i++) {
    const w = 0.5 - 0.5 * Math.cos((Math.PI * i) / fade)
    out[i] *= w
    out[n - 1 - i] *= w
  }
  return out
}

/**
 * Analytic inverse filter for an exponential sweep: the time-reversed sweep,
 * weighted by e^{+t/L} where t is the original sweep's time, normalised so
 * that `convolve(sweep, inverseFilter)` peaks at 1.0 at index `sweep.length - 1`.
 */
export function inverseFilter(sweep: Float64Array, sampleRate: number, f1: number, f2: number): Float64Array {
  const n = sweep.length
  if (!(n > 1 && sampleRate > 0 && f1 > 0 && f2 > f1)) return new Float64Array(0)
  const duration = n / sampleRate
  const L = duration / Math.log(f2 / f1)
  const inv = new Float64Array(n)
  let norm = 0
  for (let j = 0; j < n; j++) {
    const env = Math.exp((j / sampleRate - duration) / L)
    inv[n - 1 - j] = sweep[j] * env
    norm += sweep[j] * sweep[j] * env
  }
  if (!(norm > Number.EPSILON)) return new Float64Array(0)
  const scale = 1 / norm
  for (let i = 0; i < n; i++) inv[i] *= scale
  return inv
}

function normalisedSweep(sampleRate: number, seconds: number, f1: number, f2: number, rmsDBFS: number): Float64Array | null {
  const raw = exponentialSweep(sampleRate, seconds, f1, f2, 1)
  if (raw.length <= 1) return null
  let sumSq = 0
  for (let i = 0; i < raw.length; i++) sumSq += raw[i] * raw[i]
  const rms = Math.sqrt(sumSq / raw.length)
  if (!(rms > 0)) return null
  const gain = Math.pow(10, rmsDBFS / 20) / rms
  for (let i = 0; i < raw.length; i++) raw[i] *= gain
  return raw
}

export interface SequenceOptions {
  sampleRate?: number
  sweepSeconds?: number
  gapSeconds?: number
  leadInSeconds?: number
  tailSeconds?: number
  startHz?: number
  endHz?: number
  rmsDBFS?: number
}

/** A full sequence for `layout` with the given profile, or null when the parameters cannot make a sweep. */
export function createSequence(layout: SpeakerLayout, profile: ProfileName = 'standard', options: SequenceOptions = {}): SoundCheckSequence | null {
  const t = profileTimes(profile)
  return buildSequence(layout, toneOrder(layout), null, {
    sampleRate: DEFAULT_SAMPLE_RATE,
    sweepSeconds: t.sweepSeconds,
    gapSeconds: t.gapSeconds,
    leadInSeconds: t.leadInSeconds,
    tailSeconds: t.tailSeconds,
    startHz: DEFAULT_START_HZ,
    endHz: DEFAULT_END_HZ,
    rmsDBFS: DEFAULT_RMS_DBFS,
    ...options,
  })
}

/**
 * A re-test: the syncs, then `reference` again, then only `speakers` (in tone
 * order), then the closing sync. Speakers the layout lacks are dropped; null
 * when none is left.
 */
export function createRetest(
  speakers: Speaker[],
  reference: Speaker,
  layout: SpeakerLayout,
  profile: ProfileName = 'standard',
  options: SequenceOptions = {},
): SoundCheckSequence | null {
  const asked = new Set(speakers.filter((s) => layout.speakers.includes(s)))
  if (asked.size === 0 || !layout.speakers.includes(reference)) return null
  const order = [reference, ...toneOrder(layout).filter((s) => asked.has(s) && s !== reference)]
  const t = profileTimes(profile)
  return buildSequence(layout, order, reference, {
    sampleRate: DEFAULT_SAMPLE_RATE,
    sweepSeconds: t.sweepSeconds,
    gapSeconds: t.gapSeconds,
    leadInSeconds: t.leadInSeconds,
    tailSeconds: t.tailSeconds,
    startHz: DEFAULT_START_HZ,
    endHz: DEFAULT_END_HZ,
    rmsDBFS: DEFAULT_RMS_DBFS,
    ...options,
  })
}

function buildSequence(
  layout: SpeakerLayout,
  order: Speaker[],
  retestReference: Speaker | null,
  o: Required<SequenceOptions>,
): SoundCheckSequence | null {
  const { sampleRate, sweepSeconds, gapSeconds, leadInSeconds, tailSeconds, startHz, endHz } = o
  if (!(gapSeconds >= 0 && leadInSeconds >= 0 && tailSeconds >= 0 && Number.isFinite(o.rmsDBFS) && order.length > 0)) return null
  const used = Math.min(o.rmsDBFS, MAX_RMS_DBFS)
  const main = normalisedSweep(sampleRate, sweepSeconds, startHz, endHz, used)
  const low = normalisedSweep(sampleRate, sweepSeconds, SUB_START_HZ, SUB_END_HZ, used)
  if (!main || !low || low.length !== main.length) return null
  const inverse = inverseFilter(main, sampleRate, startHz, endHz)
  const subInverse = inverseFilter(low, sampleRate, SUB_START_HZ, SUB_END_HZ)
  if (inverse.length === 0 || subInverse.length === 0) return null
  const pitch = main.length / sampleRate + gapSeconds
  const kinds: [SlotKind, Speaker | null][] = [['sync', null], ...order.map((s): [SlotKind, Speaker] => [s === 'LFE' ? 'sub' : 'speaker', s]), ['sync', null]]
  const schedule: SequenceSlot[] = kinds.map(([kind, speaker], i) => ({
    kind,
    speaker,
    offsetMs: (leadInSeconds + i * pitch) * 1000,
  }))
  const slots = schedule.filter((s) => s.speaker !== null).map((s) => ({ kind: s.kind, speaker: s.speaker as Speaker, offsetMs: s.offsetMs }))
  const last = schedule[schedule.length - 1]
  const total = Math.round((last.offsetMs / 1000) * sampleRate) + main.length + Math.round(tailSeconds * sampleRate)
  return {
    layout: { channels: layout.channels, speakers: [...layout.speakers] },
    sampleRate,
    sweepSeconds,
    gapSeconds,
    leadInSeconds,
    tailSeconds,
    startHz,
    endHz,
    subStartHz: SUB_START_HZ,
    subEndHz: SUB_END_HZ,
    rmsDBFS: used,
    schedule,
    slots,
    retestReference,
    sweep: main,
    inverseFilter: inverse,
    subSweep: low,
    subInverseFilter: subInverse,
    totalSamples: total,
    durationSeconds: total / sampleRate,
  }
}

/** Start of a slot in samples. */
export function startSample(seq: SoundCheckSequence, slot: { offsetMs: number }): number {
  return Math.round((slot.offsetMs / 1000) * seq.sampleRate)
}

/** Samples from one slot's start to the next. */
export function slotPitchSamples(seq: SoundCheckSequence): number {
  return seq.sweep.length + Math.round(seq.gapSeconds * seq.sampleRate)
}

/** Length of every channel buffer: the closing sync plus the tail. */
export function totalSamples(seq: SoundCheckSequence): number {
  const last = seq.schedule[seq.schedule.length - 1]
  if (!last) return 0
  return startSample(seq, last) + seq.sweep.length + Math.round(seq.tailSeconds * seq.sampleRate)
}

/** The two sync slots: the opening one and the closing one. */
export function syncSlots(seq: SoundCheckSequence): SequenceSlot[] {
  return seq.schedule.filter((s) => s.kind === 'sync')
}

/**
 * The sequence as `layout.channels` buffers of `totalSamples`: each sync on
 * every channel at `syncChannelGainDb`, each speaker's sweep on its own
 * channel, everything else exactly zero.
 */
export function renderChannels(seq: SoundCheckSequence): Float64Array[] {
  return render(seq, seq.schedule)
}

/**
 * The mono mix a single speaker at the listening spot would hear from all
 * channels at once, for offline room simulation: the sum of `renderChannels`.
 */
export function renderMono(seq: SoundCheckSequence): Float64Array {
  const ch = renderChannels(seq)
  const out = new Float64Array(ch[0].length)
  for (const buf of ch) for (let i = 0; i < out.length; i++) out[i] += buf[i]
  return out
}

function render(seq: SoundCheckSequence, which: SequenceSlot[]): Float64Array[] {
  const total = totalSamples(seq)
  const out: Float64Array[] = Array.from({ length: seq.layout.channels }, () => new Float64Array(total))
  const syncGain = Math.pow(10, syncChannelGainDb(seq.layout.channels) / 20)
  for (const slot of which) {
    const start = startSample(seq, slot)
    if (slot.kind === 'sync') {
      for (const buf of out) {
        for (let i = 0; i < seq.sweep.length; i++) buf[start + i] = seq.sweep[i] * syncGain
      }
    } else {
      if (!slot.speaker) continue
      const ch = seq.layout.speakers.indexOf(slot.speaker)
      if (ch < 0 || ch >= out.length) continue
      const s = slot.kind === 'sub' ? seq.subSweep : seq.sweep
      for (let i = 0; i < s.length; i++) out[ch][start + i] = s[i]
    }
  }
  return out
}
