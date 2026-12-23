// Speaker names, the 2.0, 5.1 and 7.1 layouts, and the rules that apply to them.

/** A speaker in a multi-channel layout. */
export type Speaker = 'L' | 'R' | 'C' | 'LFE' | 'Ls' | 'Rs' | 'Rls' | 'Rrs'

/** Every speaker name, in layout order. */
export const ALL_SPEAKERS: readonly Speaker[] = ['L', 'R', 'C', 'LFE', 'Ls', 'Rs', 'Rls', 'Rrs']

/** A set of speakers in output-channel order. */
export interface SpeakerLayout {
  channels: number
  speakers: Speaker[]
}

export const STEREO: SpeakerLayout = { channels: 2, speakers: ['L', 'R'] }
export const FIVE_ONE: SpeakerLayout = { channels: 6, speakers: ['L', 'R', 'C', 'LFE', 'Ls', 'Rs'] }
export const SEVEN_ONE: SpeakerLayout = {
  channels: 8,
  speakers: ['L', 'R', 'C', 'LFE', 'Ls', 'Rs', 'Rls', 'Rrs'],
}

/**
 * The layout for a channel count: 8 or more gives 7.1, 6 or 7 gives 5.1,
 * anything else gives stereo.
 */
export function forChannelCount(count: number): SpeakerLayout {
  if (count >= 8) return SEVEN_ONE
  if (count === 6 || count === 7) return FIVE_ONE
  return STEREO
}

/**
 * The order the test tone visits speakers: front left, centre, front right,
 * then round the back (right side, rear right, rear left, left side), the
 * subwoofer last.
 */
export function toneOrder(layout: SpeakerLayout): Speaker[] {
  const walk: Speaker[] = ['L', 'C', 'R', 'Rs', 'Rrs', 'Rls', 'Ls', 'LFE']
  return walk.filter((s) => layout.speakers.includes(s))
}

/** Speed of sound in air at 20 C, metres per second. */
export const SPEED_OF_SOUND = 343.0

/** Milliseconds a sound takes to travel `metres`. */
export function delayMs(metres: number): number {
  return Number.isFinite(metres) && metres > 0 ? (metres / SPEED_OF_SOUND) * 1000 : 0
}

/**
 * Per-speaker delay in ms that lines every speaker up with the farthest one:
 * the nearer speakers wait. Speakers without a usable distance are left out.
 */
export function alignmentDelaysMs(distancesM: Partial<Record<Speaker, number>>): Partial<Record<Speaker, number>> {
  const out: Partial<Record<Speaker, number>> = {}
  let farthest = -Infinity
  for (const v of Object.values(distancesM)) {
    if (v !== undefined && Number.isFinite(v) && v > 0 && v > farthest) farthest = v
  }
  if (!Number.isFinite(farthest)) return out
  for (const [k, v] of Object.entries(distancesM) as [Speaker, number | undefined][]) {
    if (v !== undefined && Number.isFinite(v) && v > 0) out[k] = delayMs(farthest - v)
  }
  return out
}
