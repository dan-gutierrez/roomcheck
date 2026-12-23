// Filters and helpers shared by the analysis: RBJ biquads, zero-phase
// Butterworth filters, upper median and sliding maximum.

interface Biquad {
  b0: number
  b1: number
  b2: number
  a1: number
  a2: number
}

function lowpassBiquad(cutoff: number, sampleRate: number, q: number): Biquad {
  const w = (2 * Math.PI * Math.min(cutoff, sampleRate * 0.49)) / sampleRate
  const alpha = Math.sin(w) / (2 * q)
  const cw = Math.cos(w)
  const a0 = 1 + alpha
  return { b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0, b2: (1 - cw) / 2 / a0, a1: (-2 * cw) / a0, a2: (1 - alpha) / a0 }
}

function highpassBiquad(cutoff: number, sampleRate: number, q: number): Biquad {
  const w = (2 * Math.PI * Math.min(cutoff, sampleRate * 0.49)) / sampleRate
  const alpha = Math.sin(w) / (2 * q)
  const cw = Math.cos(w)
  const a0 = 1 + alpha
  return { b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0, b2: (1 + cw) / 2 / a0, a1: (-2 * cw) / a0, a2: (1 - alpha) / a0 }
}

function applyBiquad(x: ArrayLike<number>, f: Biquad): Float64Array {
  const out = new Float64Array(x.length)
  let z1 = 0
  let z2 = 0
  for (let i = 0; i < x.length; i++) {
    const input = x[i]
    const y = f.b0 * input + z1
    z1 = f.b1 * input - f.a1 * y + z2
    z2 = f.b2 * input - f.a2 * y
    out[i] = y
  }
  return out
}

/** 4th-order Butterworth low-pass (two cascaded biquads, Q 0.5412 and 1.3066). */
export function butterworthLowpass(x: ArrayLike<number>, cutoff: number, sampleRate: number): Float64Array {
  const once = applyBiquad(x, lowpassBiquad(cutoff, sampleRate, 0.5411961))
  return applyBiquad(once, lowpassBiquad(cutoff, sampleRate, 1.30656296))
}

/** 4th-order Butterworth high-pass (same cascade). */
export function butterworthHighpass(x: ArrayLike<number>, cutoff: number, sampleRate: number): Float64Array {
  const once = applyBiquad(x, highpassBiquad(cutoff, sampleRate, 0.5411961))
  return applyBiquad(once, highpassBiquad(cutoff, sampleRate, 1.30656296))
}

/** Butterworth low-pass run forward and backward: no delay, twice the slope. */
export function zeroPhaseLowpass(x: ArrayLike<number>, cutoff: number, sampleRate: number): Float64Array {
  const once = butterworthLowpass(x, cutoff, sampleRate)
  const back = butterworthLowpass(reverse(once), cutoff, sampleRate)
  return reverse(back)
}

/** Butterworth high-pass run forward and backward. */
export function zeroPhaseHighpass(x: ArrayLike<number>, cutoff: number, sampleRate: number): Float64Array {
  const once = butterworthHighpass(x, cutoff, sampleRate)
  const back = butterworthHighpass(reverse(once), cutoff, sampleRate)
  return reverse(back)
}

function reverse(x: ArrayLike<number>): Float64Array {
  const out = new Float64Array(x.length)
  for (let i = 0; i < x.length; i++) out[i] = x[x.length - 1 - i]
  return out
}

/** The upper median (element count/2 of the sorted values). Returns 0 for an empty range. */
export function upperMedian(x: ArrayLike<number>, from: number, to: number): number {
  const n = to - from
  if (n <= 0) return 0
  const w = new Float64Array(n)
  for (let i = 0; i < n; i++) w[i] = x[from + i]
  w.sort()
  return w[n >> 1]
}

/**
 * `out[i] = max(x[i - radius ... i + radius])` (the window clipped to `x`).
 * Monotonic deque, O(n).
 */
export function slidingMax(x: ArrayLike<number>, radius: number): Float64Array {
  const n = x.length
  const out = new Float64Array(n)
  if (n === 0) return out
  const r = Math.max(0, radius)
  const dq: number[] = []
  let head = 0
  let next = 0
  for (let i = 0; i < n; i++) {
    const hi = Math.min(n - 1, i + r)
    while (next <= hi) {
      while (dq.length > head && x[dq[dq.length - 1]] < x[next]) dq.pop()
      dq.push(next)
      next++
    }
    while (dq[head] < i - r) head++
    out[i] = x[dq[head]]
  }
  return out
}
