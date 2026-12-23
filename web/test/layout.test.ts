// Checks the room plan drawing at phone (375 px) and desktop (1280 px)
// widths: labels stay inside the plan and do not overlap, and every drag and
// click target is at least 44 px across.

import { describe, expect, it } from 'vitest'
import { FIVE_ONE_SPEAKERS, defaultRoom } from '../demo/room'
import { measure, placeLabels, toPx, type LabelBox } from '../demo/labels'

// Container widths the plan gets inside the page padding at a 375 px and a
// 1280 px viewport.
for (const [viewport, width] of [
  [375, 325],
  [1280, 1010],
] as const) {
  describe(`room plan at ${viewport} px viewport`, () => {
    const g = measure(width)
    const room = defaultRoom()
    const items = [
      { key: 'phone', anchor: toPx(g, room.phone), text: { lines: ['2.5 m, 2.6 m'], state: 'ok' as const }, side: 'below' as const },
      ...FIVE_ONE_SPEAKERS.map((s) => ({
        key: s,
        anchor: toPx(g, room.positions[s]),
        text: { lines: [`${s} 1.23 m`, 'error -12 cm'], state: 'ok' as const },
        side: (s === 'L' || s === 'C' || s === 'R' ? 'above' : 'below') as 'above' | 'below',
      })),
    ]
    const boxes = placeLabels(g, items)

    it('keeps every label inside the plan', () => {
      for (const b of boxes) {
        expect(b.x - b.w / 2, `${b.key} left`).toBeGreaterThanOrEqual(0)
        expect(b.x + b.w / 2, `${b.key} right`).toBeLessThanOrEqual(g.width)
        expect(b.y - b.h / 2, `${b.key} top`).toBeGreaterThanOrEqual(0)
        expect(b.y + b.h / 2, `${b.key} bottom`).toBeLessThanOrEqual(g.height)
      }
    })

    it('keeps labels clear of the speakers and the phone', () => {
      for (const b of boxes) {
        for (const item of items) {
          const halfW = (g.cab + 4) / 2
          const halfH = (g.cab * 0.84 + 4) / 2
          const hits =
            Math.abs(b.x - item.anchor.x) < b.w / 2 + halfW && Math.abs(b.y - item.anchor.y) < b.h / 2 + halfH
          expect(hits, `${b.key} over ${item.key}`).toBe(false)
        }
      }
    })

    it('does not let two labels overlap', () => {
      const collisions: string[] = []
      for (let i = 0; i < boxes.length; i++) {
        for (let j = i + 1; j < boxes.length; j++) {
          const a = boxes[i] as LabelBox
          const b = boxes[j] as LabelBox
          if (Math.abs(a.x - b.x) * 2 < a.w + b.w && Math.abs(a.y - b.y) * 2 < a.h + b.h) {
            collisions.push(`${a.key}/${b.key}`)
          }
        }
      }
      expect(collisions).toEqual([])
    })

    it('gives every speaker and the phone a 44 px target', () => {
      expect(g.hit).toBeGreaterThanOrEqual(44)
    })
  })
}
