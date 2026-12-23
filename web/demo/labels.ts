// Geometry and readable label placement for the room plan. Pure functions so
// the layout can be checked at phone and desktop widths without a browser.

export interface Vec {
  x: number
  y: number
}

export const ROOM = { width: 5.0, depth: 4.2 }

export interface Geometry {
  width: number
  height: number
  pad: number
  pxPerM: number
  left: number
  top: number
  cab: number
  hit: number
  font: number
  labelH: number
}

export interface LabelText {
  lines: string[]
  state: 'ok' | 'far' | 'missing' | 'waiting'
}

export interface LabelBox {
  key: string
  text: LabelText
  x: number
  y: number
  w: number
  h: number
}

/** Geometry of the plan for a container `width` in CSS pixels. */
export function measure(width: number): Geometry {
  const w = Math.max(280, width)
  const pad = Math.max(24, Math.round(w * 0.05))
  const pxPerM = Math.min((w - 2 * pad) / ROOM.width, 128)
  const left = (w - ROOM.width * pxPerM) / 2
  const top = pad + 28
  const height = top + ROOM.depth * pxPerM + pad
  const cab = Math.min(52, Math.max(36, Math.round(w * 0.052)))
  const hit = Math.max(48, cab + 10)
  const font = w < 520 ? 12 : 13
  return { width: w, height, pad, pxPerM, left, top, cab, hit, font, labelH: font * 2 + 8 }
}

/** A room position in plan pixels. */
export function toPx(g: Geometry, p: Vec): Vec {
  return { x: g.left + p.x * g.pxPerM, y: g.top + p.y * g.pxPerM }
}

/** The position as a fraction of the room, clamped a little inside the walls. */
export function clampRoom(p: Vec): Vec {
  return { x: Math.min(ROOM.width - 0.12, Math.max(0.12, p.x)), y: Math.min(ROOM.depth - 0.12, Math.max(0.12, p.y)) }
}

function boxSize(g: Geometry, text: LabelText): { w: number; h: number } {
  const longest = Math.max(...text.lines.map((line) => line.length))
  return { w: Math.ceil(longest * g.font * 0.63 + g.font * 1.4), h: g.labelH }
}

function overlaps(a: LabelBox, b: LabelBox, margin: number): boolean {
  return (
    Math.abs(a.x - b.x) * 2 < a.w + b.w + margin * 2 &&
    Math.abs(a.y - b.y) * 2 < a.h + b.h + margin * 2
  )
}

/**
 * Places one label per anchor, preferring the side named in `side`, and moves
 * a label to another side or further out when it would overlap one already
 * placed. Every box stays inside the plan.
 */
export function placeLabels(
  g: Geometry,
  items: { key: string; anchor: Vec; text: LabelText; side: 'above' | 'below' }[],
): LabelBox[] {
  const placed: LabelBox[] = []
  const gap = 6
  const margin = 4
  const step = 4
  // Nodes are solid: a label should not sit over a speaker or the phone.
  const nodes: LabelBox[] = items.map((item) => ({
    key: item.key,
    text: { lines: [], state: 'ok' },
    x: item.anchor.x,
    y: item.anchor.y,
    w: g.cab + 4,
    h: g.cab * 0.84 + 4,
  }))
  const hits = (box: LabelBox): number =>
    placed.filter((p) => overlaps(p, box, 3)).length + nodes.filter((n) => overlaps(n, box, 2)).length
  for (const item of items) {
    const { w, h } = boxSize(g, item.text)
    const first = item.side === 'above' ? -1 : 1
    const near = g.cab / 2 + gap + h / 2
    // The preferred spot, then the nearest free spot on a small grid.
    const wantX = Math.min(g.width - w / 2 - margin, Math.max(w / 2 + margin, item.anchor.x))
    const wantY = Math.min(g.height - h / 2 - margin, Math.max(h / 2 + margin, item.anchor.y + first * near))
    const preferred: LabelBox = { key: item.key, text: item.text, x: wantX, y: wantY, w, h }
    let best = preferred
    let bestHits = hits(preferred)
    if (bestHits > 0) {
      const minX = w / 2 + margin
      const maxX = Math.max(minX, g.width - w / 2 - margin)
      const minY = h / 2 + margin
      const maxY = Math.max(minY, g.height - h / 2 - margin)
      let bestCost = Infinity
      for (let y = minY; y <= maxY; y += step / 2) {
        for (let x = minX; x <= maxX; x += step) {
          // A spot on the preferred side, close to the anchor, is cheaper.
          const onSide = (y - item.anchor.y) * first >= 0 ? 0 : 1.5
          const cost = Math.hypot(x - wantX, y - wantY) + Math.hypot(x - item.anchor.x, y - item.anchor.y) * 0.25 + onSide * 20
          if (cost >= bestCost) continue
          const box: LabelBox = { key: item.key, text: item.text, x, y, w, h }
          const n = hits(box)
          if (n === 0) {
            best = box
            bestCost = cost
            bestHits = 0
          } else if (bestHits > 0 && n < bestHits) {
            best = box
            bestHits = n
          }
        }
      }
      if (bestHits > 0) {
        // No free spot: keep the preferred spot rather than a far one.
        best = preferred
      }
    }
    placed.push(best)
  }
  return placed
}
