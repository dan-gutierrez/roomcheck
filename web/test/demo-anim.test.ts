// Checks the sweep animation's step function never points past its list of
// speakers. A frame timestamp earlier than the start time once produced a
// negative index and the page threw on load reading `.from` of undefined.

import { describe, expect, it } from 'vitest'
import { SWEEP_EACH_MS, SWEEP_GAP_MS, sweepStep } from '../demo/anim'

describe('sweep animation step', () => {
  const legs = 6

  it('stays on the first speaker when a frame arrives before the start time', () => {
    for (const elapsed of [-1000, -16.7, -0.001, 0]) {
      const step = sweepStep(elapsed, legs)
      expect(step.done, `elapsed ${elapsed}`).toBe(false)
      expect(step.index, `elapsed ${elapsed}`).toBe(0)
      expect(step.u, `elapsed ${elapsed}`).toBe(0)
    }
  })

  it('never names a speaker outside the list', () => {
    for (let t = -2000; t < 20000; t += 7) {
      const step = sweepStep(t, legs)
      if (step.done) {
        expect(step.index).toBe(-1)
        continue
      }
      expect(step.index, `elapsed ${t}`).toBeGreaterThanOrEqual(0)
      expect(step.index, `elapsed ${t}`).toBeLessThan(legs)
      expect(step.u, `elapsed ${t}`).toBeGreaterThanOrEqual(0)
      expect(step.u, `elapsed ${t}`).toBeLessThanOrEqual(1)
    }
  })

  it('runs each leg once and then finishes', () => {
    const legMs = SWEEP_EACH_MS + SWEEP_GAP_MS
    for (let i = 0; i < legs; i++) {
      const step = sweepStep(i * legMs + SWEEP_EACH_MS / 2, legs)
      expect(step.done).toBe(false)
      expect(step.index).toBe(i)
      expect(step.u).toBeCloseTo(0.5, 6)
    }
    expect(sweepStep(legs * legMs - 1, legs).done).toBe(false)
    expect(sweepStep(legs * legMs, legs).done).toBe(true)
    expect(sweepStep(1e9, legs).done).toBe(true)
  })

  it('finishes at once when there is nothing to visit', () => {
    expect(sweepStep(10, 0).done).toBe(true)
    expect(sweepStep(Number.NaN, legs).done).toBe(true)
  })
})
