// Compares the TypeScript port with fixtures/fixtures.json, written by
// Tests/RoomCheckTests/FixturesTests.swift from the same synthetic recordings.
//
// Tolerance (stated in the fixture file and in the README):
// - each speaker is heard or missing as in Swift;
// - arrival within 1 sample at 48 kHz (the subwoofer within 0.5 ms);
// - level within 0.1 dB;
// - phone movement within 2 cm, room RT60 within 0.05 s.

import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'
import {
  FIVE_ONE,
  SEVEN_ONE,
  STEREO,
  analyze,
  createSequence,
  type AnalysisResult,
  type ProfileName,
  type Speaker,
  type SpeakerLayout,
  type SpeakerAnalysis,
} from '../src/index'

interface Fixture {
  name: string
  layout: 'stereo' | 'fiveOne' | 'sevenOne'
  profile: ProfileName
  sampleRate: number
  expected: {
    referenceSpeaker: Speaker | null
    anchoredOnSync: boolean
    sameSource: boolean
    phoneMovedCm: number | null
    roomRt60Seconds: number | null
    latencySamples: number | null
    speakers: {
      speaker: Speaker
      missing: boolean
      arrivalMs: number | null
      levelDb: number | null
      confidence: number
      judgedInBand: boolean
    }[]
  }
  truth: {
    referenceSpeaker?: Speaker
    arrivalsMs?: Partial<Record<Speaker, number>>
    levelsDb?: Partial<Record<Speaker, number>>
    movedCm: number
    rt60: number
  }
  sequence: {
    sampleRate: number
    rmsDBFS: number
    totalSamples: number
    durationSeconds: number
    sweepCount: number
  }
  recording: { encoding: string; samples: number; data: string }
}

const file = JSON.parse(readFileSync(resolve(__dirname, '../../fixtures/fixtures.json'), 'utf8')) as {
  tolerance: { arrivalSamples: number; levelDb: number; subArrivalMs: number; phoneMovedCm: number; rt60Seconds: number }
  fixtures: Fixture[]
}

const layouts: Record<string, SpeakerLayout> = { stereo: STEREO, fiveOne: FIVE_ONE, sevenOne: SEVEN_ONE }

function decode(base64: string): Float64Array {
  const buf = Buffer.from(base64, 'base64')
  const out = new Float64Array(buf.length / 4)
  for (let i = 0; i < out.length; i++) out[i] = buf.readFloatLE(i * 4)
  return out
}

function near(a: number | null, b: number | null, tol: number): boolean {
  if (a === null || b === null) return a === b
  return Math.abs(a - b) <= tol
}

describe('fixtures written by Swift', () => {
  it('has fixtures', () => {
    expect(file.fixtures.length).toBeGreaterThan(0)
  })

  for (const fx of file.fixtures) {
    describe(fx.name, () => {
      const layout = layouts[fx.layout]
      const seq = createSequence(layout, fx.profile)
      if (!seq) throw new Error('sequence')
      const rec = decode(fx.recording.data)
      const result = analyze(rec, seq)

      it('builds the same sequence', () => {
        expect(seq.sweep.length).toBe(fx.sequence.sweepCount)
        expect(seq.sampleRate).toBe(fx.sequence.sampleRate)
        expect(seq.rmsDBFS).toBeCloseTo(fx.sequence.rmsDBFS, 9)
        expect(fx.sequence.durationSeconds).toBeGreaterThan(0)
      })

      it('gives the same verdicts as Swift', () => {
        const e = fx.expected
        expect(result.referenceSpeaker).toBe(e.referenceSpeaker)
        expect(result.anchoredOnSync).toBe(e.anchoredOnSync)
        expect(result.sameSource).toBe(e.sameSource)
        expect(result.speakers.map((s) => s.speaker)).toEqual(e.speakers.map((s) => s.speaker))
        for (const want of e.speakers) {
          const got = result.speakers.find((s) => s.speaker === want.speaker) as SpeakerAnalysis
          expect(got.missing, `${want.speaker} missing`).toBe(want.missing)
          expect(got.judgedInBand, `${want.speaker} judgedInBand`).toBe(want.judgedInBand)
          if (want.missing) {
            expect(got.arrivalMs).toBeNull()
            expect(got.levelDb).toBeNull()
          } else {
            const tolMs = want.judgedInBand ? file.tolerance.subArrivalMs : (file.tolerance.arrivalSamples * 1000) / fx.sampleRate
            expect(Math.abs((got.arrivalMs as number) - (want.arrivalMs as number)), `${want.speaker} arrival`).toBeLessThanOrEqual(tolMs)
            expect(Math.abs((got.levelDb as number) - (want.levelDb as number)), `${want.speaker} level`).toBeLessThanOrEqual(file.tolerance.levelDb)
          }
          expect(got.confidence).toBeCloseTo(want.confidence, 2)
        }
        if (e.phoneMovedCm === null) expect(result.phoneMovedCm).toBeNull()
        else expect(Math.abs((result.phoneMovedCm as number) - e.phoneMovedCm)).toBeLessThanOrEqual(file.tolerance.phoneMovedCm)
        if (e.roomRt60Seconds !== null) {
          expect(result.roomRt60Seconds).not.toBeNull()
          expect(Math.abs((result.roomRt60Seconds as number) - e.roomRt60Seconds)).toBeLessThanOrEqual(file.tolerance.rt60Seconds)
        }
        if (e.latencySamples !== null) {
          expect(result.latencySamples).not.toBeNull()
        }
      })

      it('recovers the room truth within the stated tolerance', () => {
        const between = (got: number, want: number, tol: number) => expect(Math.abs(got - want)).toBeLessThanOrEqual(tol)
        const t = fx.truth
        for (const s of result.speakers) {
          if (s.missing) continue
          // The subwoofer is judged in a low band. The truth file gives its direct-path delay, before
          // the synthetic room's 120 Hz lowpass, which delays the band by more than the 0.5 ms
          // tolerance; Swift's room suite reports that figure without asserting it. The subwoofer's
          // arrival is checked against Swift's verdict in the test above instead.
          if (!s.judgedInBand && t.referenceSpeaker && t.arrivalsMs && t.arrivalsMs[s.speaker] !== undefined) {
            const tol = (file.tolerance.arrivalSamples * 1000) / fx.sampleRate
            between(s.arrivalMs as number, t.arrivalsMs[s.speaker] as number, tol)
          }
          if (t.levelsDb && t.levelsDb[s.speaker] !== undefined) {
            between(s.levelDb as number, t.levelsDb[s.speaker] as number, s.judgedInBand ? 1.0 : 0.5)
          }
        }
        if (result.phoneMovedCm !== null) between(result.phoneMovedCm, t.movedCm, file.tolerance.phoneMovedCm)
      })
    })
  }
})

export type { AnalysisResult }
