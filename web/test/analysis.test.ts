// The analysis on a hand-built 5.1 room at 48 kHz: arrival within 1 sample
// (0.0209 ms), level within 0.5 dB, missing speakers reported as missing.

import { describe, expect, it } from 'vitest'
import {
  FIVE_ONE,
  STEREO,
  analyze,
  analysisFor,
  createRetest,
  createSequence,
  distancesM,
  exponentialSweep,
  inverseFilter,
  renderMono,
  subArrival,
  type Speaker,
} from '../src/index'

const SR = 48_000

function rng(seed: number) {
  let s = ((BigInt(seed) + 1n) * 0x9e3779b97f4a7c15n) & 0xffffffffffffffffn | 1n
  const next = () => {
    s ^= s << 13n
    s ^= s >> 7n
    s ^= s << 17n
    s &= 0xffffffffffffffffn
    return s
  }
  return {
    u: () => Number(next() >> 11n) / 2 ** 53,
    g: () => {
      const u1 = Math.max(Number(next() >> 11n) / 2 ** 53, 1e-12)
      const u2 = Number(next() >> 11n) / 2 ** 53
      return Math.sqrt(-2 * Math.log(u1)) * Math.cos(2 * Math.PI * u2)
    },
  }
}

function roomRecord(
  seq: NonNullable<ReturnType<typeof createSequence>>,
  paths: Partial<Record<Speaker, { delay: number; gain: number; ir?: Float64Array }>>,
  leadSeconds: number,
  snrDb: number,
  seed: number,
): Float64Array {
  const mono = renderMono(seq)
  const total = Math.round(leadSeconds * SR) + mono.length
  const lead = Math.round(leadSeconds * SR)
  const out = new Float64Array(total)
  for (const [sp, p] of Object.entries(paths) as [Speaker, { delay: number; gain: number; ir?: Float64Array }][]) {
    const ch = seq.layout.speakers.indexOf(sp)
    if (ch < 0 || !p) continue
    const start = seq.schedule.map((s) => ({ s, at: Math.round((s.offsetMs / 1000) * SR) }))
    for (const { s, at } of start) {
      let x: Float64Array | null = null
      if (s.kind === 'sync') {
        const gain = Math.pow(10, -10 * Math.log10(seq.layout.channels) / 20)
        x = seq.sweep.map((v) => v * gain)
      } else if (s.kind === 'speaker' && s.speaker === sp) x = seq.sweep
      else if (s.kind === 'sub' && s.speaker === sp) x = seq.subSweep
      if (!x) continue
      const d = Math.floor(p.delay)
      const frac = p.delay - d
      // A windowed-sinc fractional delay.
      for (let k = -32; k <= 33; k++) {
        const pos = d + k
        if (pos < 0) continue
        const xx = k - frac
        const sinc = Math.abs(xx) < 1e-12 ? 1 : Math.sin(Math.PI * xx) / (Math.PI * xx)
        const w = 0.5 + 0.5 * Math.cos((Math.PI * xx) / 33)
        const g = p.gain * sinc * w
        const base = lead + at + pos
        for (let i = 0; i < x.length; i++) if (base + i < total) out[base + i] += x[i] * g
      }
    }
  }
  const r = rng(seed)
  let sweepRms = 0
  for (let i = 0; i < seq.sweep.length; i++) sweepRms += seq.sweep[i] * seq.sweep[i]
  sweepRms = Math.sqrt(sweepRms / seq.sweep.length)
  const sigma = sweepRms / Math.pow(10, snrDb / 20)
  for (let i = 0; i < total; i++) out[i] += r.g() * sigma
  return out
}

describe('analysis', () => {
  it('recovers delays and gains from one noisy recording', () => {
    const seq = createSequence(FIVE_ONE)!
    const paths: Partial<Record<Speaker, { delay: number; gain: number }>> = {
      L: { delay: 480, gain: 1.0 },
      C: { delay: 400, gain: 0.8 },
      R: { delay: 523.25, gain: 0.5 },
      Rs: { delay: 1105, gain: 0.35 },
      Ls: { delay: 897.5, gain: 0.7 },
      LFE: { delay: 700, gain: 0.6 },
    }
    const rec = roomRecord(seq, paths, 0.2, 25, 7)
    const r = analyze(rec, seq)
    expect(r.referenceSpeaker).toBe('L')
    expect(r.anchoredOnSync).toBe(true)
    expect(r.sameSource).toBe(false)
    expect(r.phoneMovedCm).not.toBeNull()
    const refDelay = 480
    for (const sp of ['L', 'C', 'R', 'Rs', 'Ls'] as Speaker[]) {
      const a = analysisFor(r, sp)!
      expect(a.missing, sp).toBe(false)
      const want = ((paths[sp]!.delay - refDelay) / SR) * 1000
      expect(Math.abs((a.arrivalMs as number) - want), `${sp} arrival`).toBeLessThanOrEqual(1000 / SR)
    }
    const mains = ['L', 'C', 'R', 'Rs', 'Ls'] as Speaker[]
    const meanDb = mains.reduce((sum, sp) => sum + 20 * Math.log10(paths[sp]!.gain), 0) / mains.length
    for (const sp of mains) {
      const a = analysisFor(r, sp)!
      const want = 20 * Math.log10(paths[sp]!.gain) - meanDb
      expect(a.levelDb as number, sp).toBeCloseTo(want, 0)
    }
    expect(analysisFor(r, 'LFE')!.missing).toBe(false)
    expect(analysisFor(r, 'LFE')!.judgedInBand).toBe(true)
    const subWant = ((700 - refDelay) / SR) * 1000
    expect(Math.abs((analysisFor(r, 'LFE')!.arrivalMs as number) - subWant)).toBeLessThanOrEqual(0.5)
    const dist = distancesM(r, 3.0)
    expect(dist.L).toBeCloseTo(3.0, 9)
    expect(dist.Rs!).toBeCloseTo(3.0 + ((1105 - 480) / SR) * 343, 1)
  })

  it('reports a silent channel as missing, never zero', () => {
    const seq = createSequence(FIVE_ONE)!
    const paths: Partial<Record<Speaker, { delay: number; gain: number }>> = {
      L: { delay: 480, gain: 1.0 },
      C: { delay: 400, gain: 0.8 },
      R: { delay: 523, gain: 0.5 },
      Ls: { delay: 897, gain: 0.7 },
      LFE: { delay: 700, gain: 0.6 },
    }
    const rec = roomRecord(seq, paths, 0.2, 25, 11)
    const r = analyze(rec, seq)
    const rs = analysisFor(r, 'Rs')!
    expect(rs.missing).toBe(true)
    expect(rs.arrivalMs).toBeNull()
    expect(rs.levelDb).toBeNull()
    expect(distancesM(r, 3).Rs).toBeUndefined()
  })

  it('hears nothing in pure noise', () => {
    const seq = createSequence(FIVE_ONE)!
    const r = rng(3)
    const rec = new Float64Array(seq.sweep.length * 12).map(() => r.g() * 1e-3)
    const out = analyze(rec, seq)
    expect(out.referenceSpeaker).toBeNull()
    expect(out.speakers.every((s) => s.missing)).toBe(true)
    expect(analyze(new Float64Array(0), seq).speakers.every((s) => s.missing)).toBe(true)
  })

  it('builds the same schedule as the Swift package', () => {
    const seq = createSequence(FIVE_ONE)!
    expect(seq.schedule.map((s) => s.kind)).toEqual(['sync', 'speaker', 'speaker', 'speaker', 'speaker', 'speaker', 'sub', 'sync'])
    expect(seq.slots.map((s) => s.speaker)).toEqual(['L', 'C', 'R', 'Rs', 'Ls', 'LFE'])
    expect(seq.durationSeconds).toBeCloseTo(9.05, 9)
    const quick = createSequence(STEREO, 'quick')!
    expect(quick.durationSeconds).toBeCloseTo(1.9, 9)
    const re = createRetest(['Rs', 'LFE'], 'L', FIVE_ONE)!
    expect(re.slots.map((s) => s.speaker)).toEqual(['L', 'Rs', 'LFE'])
  })

  it('makes sweeps of the stated length and filters', () => {
    const sweep = exponentialSweep(SR, 0.5, 60, 16000, 1)
    expect(sweep.length).toBe(24_000)
    expect(inverseFilter(sweep, SR, 60, 16000).length).toBe(24_000)
  })

  it('keeps the subwoofer arrival stable under a tiny perturbation of its envelope', () => {
    const env = new Float64Array(4_000)
    for (let i = 0; i < env.length; i++) {
      const t = i / SR
      env[i] = (1 - Math.exp(-t / 0.004)) * Math.exp(-t / 0.03)
    }
    let peak = 0
    for (let i = 0; i < env.length; i++) if (env[i] > env[peak]) peak = i
    const base = subArrival(env, peak, 0, env.length - 1)
    const nudged = env.map((v) => v + 1e-6)
    const moved = subArrival(nudged, peak, 0, env.length - 1)
    expect((Math.abs(moved - base) / SR) * 1000).toBeLessThan(0.2)
  })
})
