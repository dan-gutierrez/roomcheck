// Checks the demo's default room runs through synthesis and analysis and the
// found distances land near the true ones, so the page never opens on a
// failed or empty result.

import { describe, expect, it } from 'vitest'
import { FIVE_ONE, analyze, analysisFor, createSequence, distancesM } from '../src/index'
import { FIVE_ONE_SPEAKERS, defaultRoom, synthesize } from '../demo/room'

describe('demo room', () => {
  it('finds every speaker in the default room within tolerance', () => {
    const seq = createSequence(FIVE_ONE, 'standard')!
    const room = defaultRoom()
    const { recording, truthM } = synthesize(room, seq, 12345)
    const result = analyze(recording, seq, 'L')
    expect(result.referenceSpeaker).toBe('L')
    const found = distancesM(result, truthM.L!)
    for (const s of FIVE_ONE_SPEAKERS) {
      const a = analysisFor(result, s)!
      expect(a.missing, `${s} heard`).toBe(false)
      // The subwoofer is read in a low band, where the room's response delays the
      // envelope a little; 0.5 ms is the stated tolerance for it.
      const toleranceM = s === 'LFE' ? 0.5e-3 * 343 : 0.1
      expect(Math.abs((found[s] as number) - (truthM[s] as number)), `${s} distance`).toBeLessThanOrEqual(toleranceM)
    }
  })

  it('reports an unplugged speaker as not heard', () => {
    const seq = createSequence(FIVE_ONE, 'standard')!
    const room = defaultRoom()
    room.trims.Rs = -Infinity
    const { recording, truthM } = synthesize(room, seq, 12345)
    const result = analyze(recording, seq, 'L')
    expect(analysisFor(result, 'Rs')!.missing).toBe(true)
    expect(distancesM(result, truthM.L!).Rs).toBeUndefined()
  })
})
