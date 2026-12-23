import Foundation
import Accelerate

// MARK: - Banded decay model

/// Frequency-banded reverberation times (seconds), measured from a room's
/// impulse response. Four coarse bands:
/// - `low`     : below 250 Hz
/// - `lowMid`  : 250 Hz – 1 kHz
/// - `highMid` : 1 kHz – 4 kHz
/// - `high`    : above 4 kHz
public struct BandedDecay: Equatable, Sendable {
    public var low: Double, lowMid: Double, highMid: Double, high: Double
    public init(low: Double, lowMid: Double, highMid: Double, high: Double) {
        self.low = low
        self.lowMid = lowMid
        self.highMid = highMid
        self.high = high
    }
    /// The single RT60 reported for the mids: the mean of the two mids.
    public var midMean: Double { (lowMid + highMid) / 2 }
}

// MARK: - Room DSP (pure functions)

/// Offline DSP for measured room acoustics: exponential (Farina) sine-sweep
/// generation, the analytically-derived inverse filter, FFT convolution /
/// deconvolution, impulse-response trimming, and banded decay-time analysis.
///
/// Everything operates on plain `[Float]` so it's unit-testable without any
/// audio hardware. Nothing here is realtime.
public enum RoomDSP {

    /// Band-split corner frequencies (Hz) for `bandedDecay`.
    public static let bandLowCutoff = 250.0
    public static let bandMidCutoff = 1_000.0
    public static let bandHighCutoff = 4_000.0

    // MARK: Sweep + inverse filter (Farina method)

    /// Exponential (logarithmic) sine sweep from `f1` to `f2` Hz.
    ///
    /// x(t) = sin( 2π·f1·L·(e^{t/L} − 1) ),  L = T / ln(f2/f1)
    ///
    /// Equal energy per octave, so the room's low end — where decay is long
    /// and hard to excite — gets as much energy as the top. Short raised-
    /// cosine fades at both ends suppress the on/off clicks; the fades are
    /// part of the sweep the inverse filter is normalized against, so the
    /// deconvolution stays consistent.
    public static func exponentialSweep(
        sampleRate: Double, duration: Double,
        f1: Double, f2: Double,
        amplitude: Float = 0.5, fadeSeconds: Double = 0.01
    ) -> [Float] {
        guard sampleRate > 0, duration > 0, f1 > 0, f2 > f1,
              f2 < sampleRate / 2 else { return [] }
        let n = Int(duration * sampleRate)
        guard n > 1 else { return [] }
        let L = duration / log(f2 / f1)
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * f1 * L * (exp(t / L) - 1)
            out[i] = Float(sin(phase)) * amplitude
        }
        // Raised-cosine fade at each end (click suppression only).
        let fade = min(Int(fadeSeconds * sampleRate), n / 4)
        if fade > 0 {
            for i in 0..<fade {
                let w = Float(0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade)))
                out[i] *= w
                out[n - 1 - i] *= w
            }
        }
        return out
    }

    /// Analytic inverse filter for an exponential sweep (Farina): the
    /// time-reversed sweep, weighted by e^{+t/L} where t is the ORIGINAL
    /// sweep's time. The sweep spends time ∝ 1/f at each frequency, so its
    /// energy falls 3 dB per octave; the weight rises with the instantaneous
    /// frequency and undoes that, so `sweep ⊛ inverse` is a flat,
    /// band-limited impulse. It is normalized so that
    /// `fftConvolve(sweep, inverseFilter)` peaks at exactly 1.0 at zero lag
    /// (sample index `sweep.count − 1`).
    ///
    /// Convolving a recorded room response with this filter collapses the
    /// sweep back into the room's impulse response; loudspeaker harmonic
    /// distortion lands at negative lag (before the direct-path peak) where
    /// the trim in `extractImpulseResponse` discards it — the whole point of
    /// the Farina method.
    public static func inverseFilter(
        forSweep sweep: [Float], sampleRate: Double, f1: Double, f2: Double
    ) -> [Float] {
        let n = sweep.count
        guard n > 1, sampleRate > 0, f1 > 0, f2 > f1 else { return [] }
        let duration = Double(n) / sampleRate
        let L = duration / log(f2 / f1)
        var inv = [Float](repeating: 0, count: n)
        var norm = 0.0
        for j in 0..<n {
            // e^{+t/L} scaled by f1/f2 (= e^{−T/L}) so the weight runs from
            // f1/f2 to 1 and never overflows Float; the scale drops out in
            // the normalization below.
            let env = exp((Double(j) / sampleRate - duration) / L)
            inv[n - 1 - j] = sweep[j] * Float(env)
            // Zero-lag of sweep ⊛ inv = Σ sweep[j]² · env[j]; normalizing by
            // it makes the recovered delta's peak exactly 1.
            norm += Double(sweep[j]) * Double(sweep[j]) * env
        }
        guard norm > .ulpOfOne else { return [] }
        var scale = Float(1.0 / norm)
        inv.withUnsafeMutableBufferPointer {
            vDSP_vsmul($0.baseAddress!, 1, &scale, $0.baseAddress!, 1,
                       vDSP_Length(n))
        }
        return inv
    }

    // MARK: FFT convolution (offline)

    /// Full linear convolution of two signals via one zero-padded FFT
    /// multiply. Output length is `a.count + b.count − 1`. Offline only —
    /// allocates freely.
    public static func fftConvolve(_ a: [Float], _ b: [Float]) -> [Float] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        let outCount = a.count + b.count - 1
        var n = 8
        while n < outCount { n <<= 1 }
        guard let fft = RealFFT(size: n) else { return [] }
        let half = n / 2
        let mem = UnsafeMutablePointer<Float>.allocate(capacity: half * 4)
        defer { mem.deallocate() }
        let aRe = mem, aIm = mem + half, bRe = mem + 2 * half, bIm = mem + 3 * half
        a.withUnsafeBufferPointer {
            fft.forward($0.baseAddress!, count: a.count, re: aRe, im: aIm)
        }
        b.withUnsafeBufferPointer {
            fft.forward($0.baseAddress!, count: b.count, re: bRe, im: bIm)
        }
        // vDSP's packed real-FFT format keeps DC in re[0] and Nyquist in
        // im[0]; both are purely real, so their products are computed apart
        // from the bulk complex multiply and patched back in.
        let dc = aRe[0] * bRe[0]
        let ny = aIm[0] * bIm[0]
        var sa = DSPSplitComplex(realp: aRe, imagp: aIm)
        var sb = DSPSplitComplex(realp: bRe, imagp: bIm)
        vDSP_zvmul(&sa, 1, &sb, 1, &sb, 1, vDSP_Length(half), 1)
        bRe[0] = dc
        bIm[0] = ny
        var out = [Float](repeating: 0, count: n)
        out.withUnsafeMutableBufferPointer {
            fft.inverse(re: bRe, im: bIm, into: $0.baseAddress!)
        }
        return Array(out[0..<outCount])
    }

    // MARK: Impulse-response extraction

    /// Deconvolves a sweep recording into the room's impulse response and
    /// tidies it for playback use:
    ///
    /// 1. `recording ⊛ inverseFilter` (offline FFT convolution).
    /// 2. Direct-path peak = the global magnitude maximum.
    /// 3. Contamination gate: the median magnitude over the window before
    ///    the peak must sit at least `minPeakToMedianRatio` (default 40 dB)
    ///    below the peak — music or talking during the sweep smears energy
    ///    across the whole deconvolved timeline and trips this. Median, not
    ///    RMS, so the sweep's own harmonic-distortion spikes (which Farina
    ///    parks at negative lag) don't count as "noise".
    /// 4. Trim: keep a `prerollSeconds` lead before the peak plus
    ///    `keepSeconds` after it; raised-cosine fade over the final
    ///    `fadeSeconds` so the tail never truncates audibly.
    /// 5. Normalize the peak to `peakDBFS` (default −12 dBFS).
    ///
    /// Returns nil when the recording is unusable (no clear direct path).
    public static func extractImpulseResponse(
        recording: [Float], inverseFilter: [Float], sampleRate: Double,
        keepSeconds: Double = 1.5, prerollSeconds: Double = 0.005,
        fadeSeconds: Double = 0.05, peakDBFS: Double = -12,
        minPeakToMedianRatio: Double = 100
    ) -> [Float]? {
        guard sampleRate > 0, !recording.isEmpty, !inverseFilter.isEmpty
        else { return nil }
        let full = fftConvolve(recording, inverseFilter)
        guard !full.isEmpty else { return nil }

        // Direct-path peak.
        var peakMag: Float = 0
        var peakIndexU: vDSP_Length = 0
        full.withUnsafeBufferPointer {
            vDSP_maxmgvi($0.baseAddress!, 1, &peakMag, &peakIndexU,
                         vDSP_Length(full.count))
        }
        let peakIndex = Int(peakIndexU)
        guard peakMag.isFinite, peakMag > 0 else { return nil }

        // Contamination gate (median of the pre-peak window).
        let preEnd = peakIndex - Int(0.1 * sampleRate)
        let preStart = max(0, peakIndex - Int(0.6 * sampleRate))
        if preEnd - preStart >= Int(0.2 * sampleRate) {
            var window = full[preStart..<preEnd].map { abs($0) }
            window.sort()
            let median = Double(window[window.count / 2])
            if median > 0, Double(peakMag) < median * minPeakToMedianRatio {
                return nil
            }
        }

        // Trim + fade + normalize.
        let start = max(0, peakIndex - Int(prerollSeconds * sampleRate))
        let count = min(Int(keepSeconds * sampleRate) + (peakIndex - start),
                        full.count - start)
        guard count >= Int(0.25 * sampleRate) else { return nil }
        var ir = Array(full[start..<(start + count)])
        let fade = min(Int(fadeSeconds * sampleRate), count / 4)
        if fade > 0 {
            for i in 0..<fade {
                let w = Float(0.5 + 0.5 * cos(Double.pi * Double(i + 1) / Double(fade)))
                ir[count - fade + i] *= w
            }
        }
        var scale = Float(pow(10, peakDBFS / 20)) / peakMag
        ir.withUnsafeMutableBufferPointer {
            vDSP_vsmul($0.baseAddress!, 1, &scale, $0.baseAddress!, 1,
                       vDSP_Length(count))
        }
        return ir
    }

    // MARK: Decay analysis (Schroeder + T20)

    /// Broadband decay statistics from an impulse response.
    public struct DecayStats: Equatable, Sendable {
        /// T20-extrapolated reverberation time, clamped 0.1...3.0 s.
        public let rt60: Double
        /// r² of the −5...−25 dB line fit (1 = perfectly exponential).
        public let r2: Double
        /// How far (dB, positive) the energy-decay curve has fallen three
        /// quarters of the way through the IR — a dynamic-range honesty
        /// check (≥ 35 dB means the −25 dB fit point had real headroom).
        public let rangeDB: Double
    }

    /// A decay tail is cut where it falls to the noise floor plus this many dB.
    /// Without the cut, the T20 fit read up to 2.7 s too long on synthetic rooms.
    public static let tailCutMarginDb = 5.0
    /// The tail is read in blocks of 10 ms.
    public static let tailCutBlockSeconds = 0.01
    /// The first 20 ms of the response are never cut (the direct sound and its
    /// early reflections are far above any floor).
    public static let tailCutHoldSeconds = 0.02

    /// `ir` cut at the first block (after `tailCutHoldSeconds`) whose mean power falls under
    /// `noisePowerPerSample` raised by `marginDb`, so a Schroeder integral never sums the noise floor.
    /// `noisePowerPerSample` is the mean square of the noise in the same domain as `ir` (for a deconvolved
    /// recording: its noise-only start through the same inverse filter). Unchanged when no block falls that
    /// low or the floor is not a positive number.
    public static func truncatedAtNoiseFloor(
        _ ir: [Float], noisePowerPerSample: Double, sampleRate: Double,
        marginDb: Double = tailCutMarginDb
    ) -> [Float] {
        guard sampleRate > 0, noisePowerPerSample.isFinite, noisePowerPerSample > 0 else { return ir }
        let block = max(1, Int((tailCutBlockSeconds * sampleRate).rounded()))
        let bar = noisePowerPerSample * pow(10, marginDb / 10)
        var b = Int((tailCutHoldSeconds * sampleRate).rounded())
        while b + block <= ir.count {
            var power: Float = 0
            ir.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + b, 1, &power, vDSP_Length(block)) }
            if Double(power) < bar { return Array(ir[0..<b]) }
            b += block
        }
        return ir
    }

    /// Schroeder backward integration + T20 line fit over the whole band.
    /// Returns nil when the IR never decays through −25 dB (too short, too
    /// noisy, or not a decay at all).
    public static func decayStats(
        impulseResponse: [Float], sampleRate: Double
    ) -> DecayStats? {
        guard sampleRate > 0 else { return nil }
        guard let dB = schroederDB(impulseResponse) else { return nil }
        guard let fit = t20Fit(schroederDB: dB, dt: 1 / sampleRate) else { return nil }
        let rangeDB = -dB[(dB.count * 3) / 4]
        return DecayStats(rt60: fit.rt60, r2: fit.r2, rangeDB: rangeDB)
    }

    /// Frequency-banded decay times from an impulse response: the IR is
    /// band-split with 4th-order Butterworth filters (cascaded biquads) at
    /// 250 Hz / 1 kHz / 4 kHz, and each band gets the same Schroeder + T20
    /// treatment as the broadband estimate.
    ///
    /// Degrades per band rather than all-or-nothing. A real, absorptive room
    /// can leave a single band, often the treble, without ever falling the
    /// 25 dB a T20 fit needs. A dead band falls back to the broadband
    /// `decayStats.rt60` (or, if the broadband fit itself fails, its nearest
    /// surviving neighbour band), so a full `BandedDecay` is still produced.
    /// Returns nil only when neither any band nor the broadband fit decays.
    public static func bandedDecay(
        impulseResponse ir: [Float], sampleRate: Double
    ) -> BandedDecay? {
        // The high band needs real content above 4 kHz to mean anything.
        guard sampleRate > 2.25 * bandHighCutoff, !ir.isEmpty else { return nil }
        let dt = 1 / sampleRate

        func bandRT(_ band: [Float]) -> Double? {
            guard let dB = schroederDB(band),
                  let fit = t20Fit(schroederDB: dB, dt: dt) else { return nil }
            return fit.rt60
        }

        let low = butterworthLowpass(ir, cutoff: bandLowCutoff, sampleRate: sampleRate)
        let lowMid = butterworthLowpass(
            butterworthHighpass(ir, cutoff: bandLowCutoff, sampleRate: sampleRate),
            cutoff: bandMidCutoff, sampleRate: sampleRate)
        let highMid = butterworthLowpass(
            butterworthHighpass(ir, cutoff: bandMidCutoff, sampleRate: sampleRate),
            cutoff: bandHighCutoff, sampleRate: sampleRate)
        let high = butterworthHighpass(ir, cutoff: bandHighCutoff, sampleRate: sampleRate)

        // Per-band fits; any of these may be nil for a dead band.
        let fits: [Double?] = [bandRT(low), bandRT(lowMid), bandRT(highMid), bandRT(high)]

        // Broadband anchor for dead bands. If even this fails, there is no
        // honest decay anywhere and the profile is meaningless.
        let broadband = decayStats(impulseResponse: ir, sampleRate: sampleRate)?.rt60
        guard broadband != nil || fits.contains(where: { $0 != nil }) else { return nil }

        // Fill a dead band from the broadband estimate, or (if that is also
        // missing) the closest band that did survive.
        func filled(_ i: Int) -> Double {
            if let v = fits[i] { return v }
            if let bb = broadband { return bb }
            var nearest: Double = 0
            var bestDist = Int.max
            for j in fits.indices where fits[j] != nil {
                let d = abs(j - i)
                if d < bestDist { bestDist = d; nearest = fits[j]! }
            }
            return nearest
        }

        return BandedDecay(low: filled(0), lowMid: filled(1),
                           highMid: filled(2), high: filled(3))
    }

    /// Schroeder energy-decay curve in dB: E(t) = Σ_{τ ≥ t} h²(τ), rendered
    /// as 10·log10(E(t)/E(0)). Monotonically non-increasing from 0 dB.
    /// Returns nil for silent input.
    public static func schroederDB(_ h: [Float]) -> [Double]? {
        guard !h.isEmpty else { return nil }
        var energy = [Double](repeating: 0, count: h.count)
        var acc = 0.0
        for i in stride(from: h.count - 1, through: 0, by: -1) {
            let s = Double(h[i])
            acc += s * s
            energy[i] = acc
        }
        guard acc > .ulpOfOne else { return nil }
        return energy.map { 10 * log10(max($0 / acc, 1e-12)) }
    }

    /// T20 line fit on a Schroeder curve: least squares over the −5...−25 dB
    /// segment, RT60 = 3 × the 20 dB fall time (60 / |slope|), clamped
    /// 0.1...3.0 s, fed by the energy-decay curve.
    static func t20Fit(
        schroederDB dB: [Double], dt: Double
    ) -> (rt60: Double, r2: Double)? {
        guard dt > 0, dB.count >= 16 else { return nil }
        guard let top = dB.firstIndex(where: { $0 <= -5 }) else { return nil }
        guard let bottom = (top..<dB.count).first(where: { dB[$0] <= -25 })
        else { return nil }
        let points = bottom - top + 1
        guard points >= 8 else { return nil }

        var sumX = 0.0, sumY = 0.0
        for i in top...bottom {
            sumX += Double(i - top) * dt
            sumY += dB[i]
        }
        let count = Double(points)
        let meanX = sumX / count
        let meanY = sumY / count
        var sxx = 0.0, sxy = 0.0, syy = 0.0
        for i in top...bottom {
            let dx = Double(i - top) * dt - meanX
            let dy = dB[i] - meanY
            sxx += dx * dx
            sxy += dx * dy
            syy += dy * dy
        }
        guard sxx > 0, syy > 0 else { return nil }
        let slope = sxy / sxx
        guard slope < 0 else { return nil }
        let r2 = (sxy * sxy) / (sxx * syy)
        return (rt60: min(max(60.0 / -slope, 0.1), 3.0), r2: r2)
    }

    // MARK: Butterworth band filters (cascaded RBJ biquads)

    /// 4th-order Butterworth low-pass: two cascaded biquads with the
    /// Butterworth Q pair (0.5412, 1.3066).
    public static func butterworthLowpass(
        _ x: [Float], cutoff: Double, sampleRate: Double
    ) -> [Float] {
        var y = Biquad.lowpass(cutoff: cutoff, sampleRate: sampleRate,
                               q: 0.54119610).apply(x)
        y = Biquad.lowpass(cutoff: cutoff, sampleRate: sampleRate,
                           q: 1.30656296).apply(y)
        return y
    }

    /// 4th-order Butterworth high-pass (same cascade).
    public static func butterworthHighpass(
        _ x: [Float], cutoff: Double, sampleRate: Double
    ) -> [Float] {
        var y = Biquad.highpass(cutoff: cutoff, sampleRate: sampleRate,
                                q: 0.54119610).apply(x)
        y = Biquad.highpass(cutoff: cutoff, sampleRate: sampleRate,
                            q: 1.30656296).apply(y)
        return y
    }

    /// One RBJ-cookbook biquad, run in Double (direct form II transposed)
    /// so long tails don't accumulate float error.
    struct Biquad {
        let b0, b1, b2, a1, a2: Double

        static func lowpass(cutoff: Double, sampleRate: Double, q: Double) -> Biquad {
            let w = 2 * Double.pi * min(cutoff, sampleRate * 0.49) / sampleRate
            let alpha = sin(w) / (2 * q)
            let cw = cos(w)
            let a0 = 1 + alpha
            return Biquad(b0: (1 - cw) / 2 / a0, b1: (1 - cw) / a0,
                          b2: (1 - cw) / 2 / a0,
                          a1: -2 * cw / a0, a2: (1 - alpha) / a0)
        }

        static func highpass(cutoff: Double, sampleRate: Double, q: Double) -> Biquad {
            let w = 2 * Double.pi * min(cutoff, sampleRate * 0.49) / sampleRate
            let alpha = sin(w) / (2 * q)
            let cw = cos(w)
            let a0 = 1 + alpha
            return Biquad(b0: (1 + cw) / 2 / a0, b1: -(1 + cw) / a0,
                          b2: (1 + cw) / 2 / a0,
                          a1: -2 * cw / a0, a2: (1 - alpha) / a0)
        }

        func apply(_ x: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: x.count)
            var z1 = 0.0, z2 = 0.0
            for i in 0..<x.count {
                let input = Double(x[i])
                let y = b0 * input + z1
                z1 = b1 * input - a1 * y + z2
                z2 = b2 * input - a2 * y
                out[i] = Float(y)
            }
            return out
        }
    }
}

// MARK: - Real FFT wrapper

/// Thin wrapper over vDSP's packed real FFT (`vDSP_fft_zrip`), sized once.
/// Forward produces the packed split-complex spectrum (DC in re[0], Nyquist
/// in im[0], both real). `inverse` bakes in the 1/(4·size) scale that makes
/// forward(a) × forward(b) → inverse(...) an exact linear convolution.
final class RealFFT {
    let size: Int
    let half: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let padded: UnsafeMutablePointer<Float>

    init?(size: Int) {
        guard size >= 8, size & (size - 1) == 0 else { return nil }
        self.size = size
        self.half = size / 2
        self.log2n = vDSP_Length(size.trailingZeroBitCount)
        guard let s = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return nil
        }
        self.setup = s
        self.padded = .allocate(capacity: size)
        padded.initialize(repeating: 0, count: size)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        padded.deallocate()
    }

    /// Forward FFT of `count` real samples (zero-padded to `size`).
    func forward(_ input: UnsafePointer<Float>, count: Int,
                 re: UnsafeMutablePointer<Float>,
                 im: UnsafeMutablePointer<Float>) {
        let n = min(max(count, 0), size)
        padded.update(from: input, count: n)
        if n < size { vDSP_vclr(padded + n, 1, vDSP_Length(size - n)) }
        var split = DSPSplitComplex(realp: re, imagp: im)
        padded.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    /// Inverse FFT into `output` (`size` samples). Destroys the spectrum.
    /// Scale note: vDSP's forward zrip is 2× the mathematical DFT and its
    /// unnormalized inverse contributes another n×, so a product of two
    /// forwards needs 1/(4n) here to land on the true convolution.
    func inverse(re: UnsafeMutablePointer<Float>,
                 im: UnsafeMutablePointer<Float>,
                 into output: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
        output.withMemoryRebound(to: DSPComplex.self, capacity: half) {
            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half))
        }
        var scale = Float(1) / (4 * Float(size))
        vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(size))
    }
}
