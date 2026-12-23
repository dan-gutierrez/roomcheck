// A small synthetic room for the demo: speakers and a phone on a floor plan
// drawn from above. Each speaker is a delay and a gain for the phone's
// position, plus a short decaying tail whose level follows the speaker's
// distance. The recording is made in the browser by convolving the sequence
// with those responses and adding noise.

import {
  SPEED_OF_SOUND,
  convolve,
  renderChannels,
  type SoundCheckSequence,
  type Speaker,
} from '../src/index'
import { ROOM, type Vec } from './labels'

export { ROOM }
export type { Vec }

/** Where each 5.1 speaker sits on the floor plan, metres from the top-left corner. */
export const HOME: Record<Speaker, Vec> = {
  L: { x: 0.55, y: 0.2 },
  C: { x: 2.5, y: 0.15 },
  R: { x: 4.45, y: 0.2 },
  LFE: { x: 1.35, y: 0.95 },
  Ls: { x: 0.35, y: 3.1 },
  Rs: { x: 4.65, y: 3.1 },
  Rls: { x: 0.35, y: 3.1 },
  Rrs: { x: 4.65, y: 3.1 },
}

export const FIVE_ONE_SPEAKERS: Speaker[] = ['L', 'C', 'R', 'LFE', 'Ls', 'Rs']

export interface RoomState {
  phone: Vec
  positions: Record<Speaker, Vec>
  /** Per-speaker level trim, dB; -Infinity means unplugged. */
  trims: Record<Speaker, number>
  rt60: number
  noiseDb: number
}

export function defaultRoom(): RoomState {
  return {
    phone: { x: 2.5, y: 2.55 },
    positions: { ...HOME },
    trims: { L: 0, C: 0, R: 0, LFE: 0, Ls: 0, Rs: 0, Rls: 0, Rrs: 0 },
    rt60: 0.45,
    noiseDb: 30,
  }
}

export function distanceM(a: Vec, b: Vec): number {
  return Math.hypot(a.x - b.x, a.y - b.y)
}

/** True arrival in ms relative to the phone, for each connected speaker. */
export function trueDistances(room: RoomState, speakers: Speaker[]): Partial<Record<Speaker, number>> {
  const out: Partial<Record<Speaker, number>> = {}
  for (const s of speakers) out[s] = distanceM(room.positions[s], room.phone)
  return out
}

function rng(seed: number) {
  let s = BigInt(seed | 1)
  const next = () => {
    s ^= (s << 13n) & 0xffffffffffffffffn
    s ^= s >> 7n
    s ^= (s << 17n) & 0xffffffffffffffffn
    return s
  }
  return {
    g: () => {
      const u1 = Math.max(Number(next() >> 11n) / 2 ** 53, 1e-12)
      const u2 = Number(next() >> 11n) / 2 ** 53
      return Math.sqrt(-2 * Math.log(u1)) * Math.cos(2 * Math.PI * u2)
    },
  }
}

/**
 * Synthesise the mono recording a phone at `room.phone` would make of `seq`.
 * Returns the samples and the true distance in metres of each speaker.
 */
export function synthesize(room: RoomState, seq: SoundCheckSequence, seed: number): {
  recording: Float64Array
  truthM: Partial<Record<Speaker, number>>
} {
  const sr = seq.sampleRate
  const channels = renderChannels(seq)
  const lead = Math.round(0.8 * sr)
  const total = lead + channels[0].length + Math.round(0.3 * sr)
  const out = new Float64Array(total)
  const r = rng(seed)
  // Each speaker's response: direct arrival at its distance, a few early
  // reflections, and a decaying random tail. The phone sums all channels.
  for (let ch = 0; ch < seq.layout.channels; ch++) {
    const sp = seq.layout.speakers[ch]
    const trimDb = room.trims[sp]
    if (!Number.isFinite(trimDb)) continue
    const d = distanceM(room.positions[sp], room.phone)
    const gain = Math.pow(10, trimDb / 20) / Math.max(d, 0.5)
    const delay = (d / SPEED_OF_SOUND) * sr
    const irLen = Math.round((0.12 + 0.9 * room.rt60) * sr)
    const ir = new Float64Array(irLen)
    // The direct sound at a fractional sample.
    const whole = Math.floor(delay)
    const frac = delay - whole
    for (let k = -8; k <= 9; k++) {
      const pos = whole + k
      if (pos < 0 || pos >= irLen) continue
      const x = k - frac
      const sinc = Math.abs(x) < 1e-12 ? 1 : Math.sin(Math.PI * x) / (Math.PI * x)
      ir[pos] += sinc * (0.5 + 0.5 * Math.cos((Math.PI * x) / 9))
    }
    // Three early reflections 4 to 18 ms later, quieter.
    for (let i = 0; i < 3; i++) {
      const at = whole + Math.round((0.004 + r.g() * 0.006 + i * 0.006) * sr)
      if (at > whole && at < irLen) ir[at] += (0.25 + 0.2 * r.g()) * (i % 2 ? -1 : 1)
    }
    // A diffuse tail, RT60 as set by the slider.
    const tailStart = whole + Math.round(0.012 * sr)
    for (let i = tailStart; i < irLen; i++) {
      const t = (i - tailStart) / sr
      ir[i] += r.g() * 0.12 * Math.pow(10, (-3 * t) / room.rt60)
    }
    // Convolve this channel's buffer with the speaker's response.
    const y = convolve(channels[ch], ir)
    for (let i = 0; i < y.length; i++) {
      const idx = lead + i
      if (idx >= total) break
      out[idx] += y[i] * gain
    }
  }
  // Noise under the sweep's RMS.
  let rms = 0
  for (let i = 0; i < seq.sweep.length; i++) rms += seq.sweep[i] * seq.sweep[i]
  rms = Math.sqrt(rms / seq.sweep.length)
  const sigma = rms / Math.pow(10, room.noiseDb / 20)
  for (let i = 0; i < total; i++) out[i] += r.g() * sigma
  // The truth for every speaker: an unplugged one has no true arrival of its own, but
  // its row still shows where it sits, so report every position.
  return { recording: out, truthM: trueDistances(room, FIVE_ONE_SPEAKERS) }
}
