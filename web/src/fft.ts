// Radix-2 FFT and linear convolution, in double precision.
//
// The Swift version runs single-precision vDSP. The fixtures allow for the
// difference (see test/fixtures.test.ts).

/**
 * In-place radix-2 complex FFT of length `re.length` (a power of two).
 * Forward when `inverse` is false, inverse otherwise (unscaled).
 */
export function fft(re: Float64Array, im: Float64Array, inverse = false): void {
  const n = re.length
  if (n <= 1) return
  // Bit reversal.
  for (let i = 1, j = 0; i < n; i++) {
    let bit = n >> 1
    for (; j & bit; bit >>= 1) j ^= bit
    j ^= bit
    if (i < j) {
      const tr = re[i]
      re[i] = re[j]
      re[j] = tr
      const ti = im[i]
      im[i] = im[j]
      im[j] = ti
    }
  }
  const sign = inverse ? 1 : -1
  for (let len = 2; len <= n; len <<= 1) {
    const half = len >> 1
    const ang = (sign * 2 * Math.PI) / len
    const wr = Math.cos(ang)
    const wi = Math.sin(ang)
    for (let start = 0; start < n; start += len) {
      let cr = 1
      let ci = 0
      for (let k = 0; k < half; k++) {
        const a = start + k
        const b = a + half
        const xr = re[b] * cr - im[b] * ci
        const xi = re[b] * ci + im[b] * cr
        re[b] = re[a] - xr
        im[b] = im[a] - xi
        re[a] += xr
        im[a] += xi
        const ncr = cr * wr - ci * wi
        ci = cr * wi + ci * wr
        cr = ncr
      }
    }
  }
}

/** Smallest power of two not less than `n`. */
export function nextPow2(n: number): number {
  let size = 1
  while (size < n) size <<= 1
  return size
}

/**
 * Full linear convolution of two signals. Output length is `a.length + b.length - 1`.
 */
export function convolve(a: ArrayLike<number>, b: ArrayLike<number>): Float64Array {
  if (a.length === 0 || b.length === 0) return new Float64Array(0)
  const outCount = a.length + b.length - 1
  const size = Math.max(8, nextPow2(outCount))
  const ar = new Float64Array(size)
  const ai = new Float64Array(size)
  const br = new Float64Array(size)
  const bi = new Float64Array(size)
  for (let i = 0; i < a.length; i++) ar[i] = a[i]
  for (let i = 0; i < b.length; i++) br[i] = b[i]
  fft(ar, ai)
  fft(br, bi)
  for (let i = 0; i < size; i++) {
    const r = ar[i] * br[i] - ai[i] * bi[i]
    const im = ar[i] * bi[i] + ai[i] * br[i]
    ar[i] = r
    ai[i] = im
  }
  fft(ar, ai, true)
  const out = new Float64Array(outCount)
  for (let i = 0; i < outCount; i++) out[i] = ar[i] / size
  return out
}

/**
 * Same as `convolve`, returning only output samples `[from, to)`.
 * `source` is zero outside its own length. Reads only the source samples
 * those outputs depend on, so long recordings stay cheap to analyse in parts.
 */
export function convolveSlice(source: ArrayLike<number>, kernel: ArrayLike<number>, from: number, to: number): Float64Array {
  const m = kernel.length
  if (to <= from || m === 0) return new Float64Array(0)
  const segStart = from - (m - 1)
  const segLen = to - segStart
  const seg = new Float64Array(segLen)
  const lo = Math.max(segStart, 0)
  const hi = Math.min(to, source.length)
  for (let i = lo; i < hi; i++) seg[i - segStart] = source[i]
  const y = convolve(seg, kernel)
  const out = new Float64Array(to - from)
  const base = m - 1
  for (let i = 0; i < out.length && base + i < y.length; i++) out[i] = y[base + i]
  return out
}
