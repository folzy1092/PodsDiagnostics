import Foundation

// All analysis runs off the tap and off the UI. Input is PCM16 as stored in the WAV,
// decoded to signed full scale [-1, 1). No AGC, normalisation or noise removal.
enum PodsSignal {
    static func db(_ amplitude: Double) -> Double {
        guard amplitude.isFinite, amplitude > 0 else { return -120 }
        return max(-120, 20 * log10(amplitude))
    }
    static func fftLength(_ rate: Double, low: Bool = false) -> Int {
        let target = rate * (low ? 8192 : 2048) / 48000
        return 1 << Int(max(5, min(16, log2(max(32, target)).rounded())))
    }
    // Radix-2 FFT, periodic Hann, one-sided amplitude (DC/Nyquist not doubled).
    static func spectrum(_ samples: ArraySlice<Float>) -> [Double] {
        let n = samples.count
        guard n >= 2, n.nonzeroBitCount == 1 else { return [] }
        var real = [Double](repeating: 0, count: n), imag = real, j = 0
        for (i,s) in samples.enumerated() {
            real[j] = Double(s) * (0.5 - 0.5 * cos(2 * .pi * Double(i)/Double(n)))
            var bit = n >> 1
            while bit != 0 && (j & bit) != 0 { j ^= bit; bit >>= 1 }
            j ^= bit
        }
        var stride = 2
        while stride <= n {
            let half = stride / 2, theta = -2 * Double.pi / Double(stride)
            let cr = cos(theta), ci = sin(theta)
            for block in Swift.stride(from: 0, to: n, by: stride) {
                var wr = 1.0, wi = 0.0
                for a in block..<(block + half) {
                    let b = a + half
                    let tr = wr*real[b] - wi*imag[b], ti = wr*imag[b] + wi*real[b]
                    real[b] = real[a]-tr; imag[b] = imag[a]-ti
                    real[a] += tr; imag[a] += ti
                    let nr = wr*cr - wi*ci; wi = wr*ci + wi*cr; wr = nr
                }
            }
            stride <<= 1
        }
        return (0...n/2).map { bin in
            db(hypot(real[bin], imag[bin]) * ((bin == 0 || bin == n/2) ? 2 : 4) / Double(n))
        }
    }
    static func median(_ nums: [Double]) -> Double {
        let a = nums.sorted(), n = a.count
        return n == 0 ? 0 : (n % 2 == 1 ? a[n/2] : (a[n/2-1] + a[n/2])/2)
    }
    static func matches(peaks: [Double], marks: [AudioManualMark], duration: Double, hideNoise: Bool = true, gaps: [AudioSpan] = []) -> AudioMatches? {
        let noises = marks.filter { $0.kind == .noise }
        func clean(_ t: Double) -> Bool {
            !hideNoise || !noises.contains { t >= $0.start - 0.25 && t <= ($0.end ?? $0.start) + 0.25 }
        }
        let reported = marks.filter { $0.kind != .noise }
        guard !reported.isEmpty, duration.isFinite, duration > 5 else { return nil }
        func intersectsGap(_ start: Double, _ end: Double) -> Bool {
            gaps.contains { start < $0.end && end >= $0.start }
        }
        // Never treat missing samples as evidence against a manual observation.
        let human = reported.filter { mark in
            let end = mark.end ?? mark.start
            return mark.start >= 5 && mark.start < duration && end >= mark.start &&
                end <= duration && !intersectsGap(mark.start, end)
        }
        var found = Set<UUID>(), result = AudioMatches()
        result.excludedMarks = reported.count - human.count
        let touches = marks.flatMap { [$0.start] + ($0.incomplete ? [] : ($0.end.map { [$0] } ?? [])) }
        for peak in peaks where peak >= 5 && peak < duration && clean(peak) && !intersectsGap(peak, peak) {
            if touches.contains(where: { abs(peak - $0) <= 0.15 }) { result.nearTouch += 1 }
            let candidates = human.compactMap { mark -> (UUID, Double)? in
                let upper = mark.end ?? mark.start
                guard !intersectsGap(min(peak, mark.start), max(peak, upper)) else { return nil }
                let distance = max(0, max(mark.start - peak, peak - upper))
                return distance <= 0.5 ? (mark.id, distance) : nil
            }
            if let best = candidates.min(by: { $0.1 < $1.1 }) { found.insert(best.0) }
            else { result.outsidePeaks += 1 }
        }
        result.matchedMarks = found.count; result.unmatchedMarks = human.count - found.count
        return result
    }
}

// One instance per channel. Discontinuities reset overlap and baseline rather than
// inserting invented impulses at the edges of gaps. All retained representations
// are bounded by the 65-second capture limit and are never the complete input stream.
final class AudioChannelScanner {
    private let rate: Double, params: AudioDetectorParameters, fft: Int, lowFFT: Int, win: Int, hop: Int, short: Int
    private var data: [Float] = [], base = 0, end = 0
    private var nextLevel = 0, nextWave = 0, nextFFT = 0, nextLow = 0, nextShort = 0
    private var history: [Double] = [], previous: Float?, lastPeak = -Double.infinity, lastStrength = -Double.infinity
    private(set) var result = AudioChannelAnalysis()
    init(rate: Double, params: AudioDetectorParameters = .init()) {
        self.rate = rate; self.params = params; fft = PodsSignal.fftLength(rate); lowFFT = PodsSignal.fftLength(rate, low: true)
        win = max(2, Int((rate*0.020).rounded())); hop = max(1, Int((rate*0.010).rounded())); short = max(2, Int((rate*params.windowSeconds).rounded()))
    }
    func gap(to frame: Int) {
        data.removeAll(keepingCapacity: true); base = frame; end = frame
        nextLevel = frame; nextWave = frame; nextFFT = frame; nextLow = frame; nextShort = frame
        history.removeAll(keepingCapacity: true); previous = nil; lastPeak = -.infinity
    }
    private func view(_ start: Int, _ n: Int) -> ArraySlice<Float> { data[(start-base)..<(start-base+n)] }
    func feed(_ chunk: ArraySlice<Float>, at start: Int) {
        if start != end { gap(to: start) }
        data.append(contentsOf: chunk); end += chunk.count
        for v in chunk where v <= -1 || v >= Float(32767)/32768 { result.clippedSamples += 1 }
        while nextLevel + win <= end {
            var sum = 0.0, peak = 0.0
            for v in view(nextLevel, win) { let x = Double(v); sum += x*x; peak = max(peak, abs(x)) }
            result.levels.append(.init(time: Double(nextLevel)/rate, rms: PodsSignal.db(sqrt(sum/Double(win))), peak: PodsSignal.db(peak)))
            nextLevel += hop
        }
        let waveSize = max(1, Int(rate / 48))
        while nextWave + waveSize <= end {
            let v = view(nextWave, waveSize)
            result.wave.append(.init(time: Double(nextWave)/rate, low: Double(v.min() ?? 0), high: Double(v.max() ?? 0)))
            nextWave += waveSize
        }
        // Every STFT hop is analysed. Merge max energy into 100ms display columns.
        while nextFFT + fft <= end {
            let t = Double(nextFFT + fft/2)/rate, spec = PodsSignal.spectrum(view(nextFFT, fft))
            Self.addColumn(t, spec, to: &result.spectrum); nextFFT += fft/4
        }
        while nextLow + lowFFT <= end {
            let t = Double(nextLow + lowFFT/2)/rate, spec = PodsSignal.spectrum(view(nextLow, lowFFT))
            let bins = min(spec.count, Int(300*Double(lowFFT)/rate)+1)
            Self.addColumn(t, Array(spec.prefix(bins)), to: &result.lowSpectrum); nextLow += lowFFT/4
        }
        let baseline = max(1, Int(params.baselineSeconds * rate/Double(short)))
        // A rounded 8 ms window need not divide five seconds (e.g. 44.1 kHz).
        // End the last calibration window exactly at the first observation sample.
        let boundary = Int((5 * rate).rounded(.up))
        while nextShort < end {
            let count = nextShort < boundary ? min(short, boundary - nextShort) : short
            guard nextShort + count <= end else { break }
            var power = 0.0, impact = 0.0, impactIndex = 0
            for (i, sample) in view(nextShort, count).enumerated() {
                let delta = Double(sample - (previous ?? sample)); power += delta*delta
                if abs(delta) > impact { impact = abs(delta); impactIndex = i }; previous = sample
            }
            let energy = PodsSignal.db(sqrt(power/Double(count)))
            if history.count >= baseline, energy > params.floorDB {
                let mid = PodsSignal.median(history), mad = PodsSignal.median(history.map { abs($0 - mid) })
                if energy - mid > max(params.thresholdDB, params.madScale * mad) {
                    let time = Double(nextShort + impactIndex)/rate
                    result.peaks.append(time)
                    let newSegment = !lastPeak.isFinite || (lastPeak < 5 && time >= 5)
                    if newSegment || time - lastPeak >= params.mergeSeconds || result.candidates.isEmpty {
                        result.candidates.append(time); lastStrength = energy
                        if !newSegment, let last = result.groups.last, time - last.end <= params.groupSeconds {
                            result.groups[result.groups.count-1].end = time
                        } else { result.groups.append(.init(start: time, end: time)) }
                    } else {
                        if energy > lastStrength { result.candidates[result.candidates.count-1] = time; lastStrength = energy }
                        result.groups[result.groups.count-1].end = time
                    }
                    lastPeak = time
                }
            }
            if history.count >= baseline { history.removeFirst() }; history.append(energy); nextShort += count
        }
        let consumed = min(nextLevel, nextWave, nextFFT, nextLow, nextShort)
        if consumed > base { data.removeFirst(consumed-base); base = consumed }
    }
    private static func addColumn(_ t: Double, _ spec: [Double], to columns: inout [AudioSpectrumColumn]) {
        guard !spec.isEmpty else { return }
        let count = min(128, spec.count)
        var bins = [Float](repeating: -120, count: count)
        for (i,p) in spec.enumerated() {
            let j = min(count-1, Int((Double(i)*Double(count-1)/Double(max(1,spec.count-1))).rounded()))
            bins[j] = max(bins[j], Float(p))
        }
        if let prev = columns.last, Int(prev.time*10) == Int(t*10) {
            let i = columns.count-1
            columns[i] = .init(time: prev.time, db: zip(prev.db, bins).map(max))
        } else { columns.append(.init(time: t, db: bins)) }
    }
}
