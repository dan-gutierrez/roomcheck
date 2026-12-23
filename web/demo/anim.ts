// How far the sweep animation has got at a given time. Kept pure so the
// bounds can be checked without a browser.

export const SWEEP_EACH_MS = 420
export const SWEEP_GAP_MS = 90

export interface SweepStep {
  /** The leg being drawn, or -1 when the animation has finished. */
  index: number
  /** Progress along that leg, 0 to 1. */
  u: number
  done: boolean
}

/**
 * The step for `elapsedMs` since the animation started and `legs` speakers to
 * visit. A frame's timestamp can be a little earlier than the clock read when
 * the animation started, so time before zero counts as zero, never as a
 * negative index.
 */
export function sweepStep(
  elapsedMs: number,
  legs: number,
  eachMs = SWEEP_EACH_MS,
  gapMs = SWEEP_GAP_MS,
): SweepStep {
  if (!(legs > 0) || !(eachMs > 0) || !(gapMs >= 0)) return { index: -1, u: 1, done: true }
  const legMs = eachMs + gapMs
  const t = Math.max(0, elapsedMs)
  const index = Math.floor(t / legMs)
  if (!Number.isFinite(index) || index >= legs) return { index: -1, u: 1, done: true }
  return { index, u: Math.min(1, (t - index * legMs) / eachMs), done: false }
}
