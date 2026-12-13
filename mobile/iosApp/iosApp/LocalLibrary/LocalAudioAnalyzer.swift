import Accelerate
import AVFoundation
import Foundation
import SFBAudioEngine

enum LocalAudioAnalyzer {
    static let analysisVersion = 1

    struct RawResult: Equatable, Sendable {
        let rms: Double
        let spectralCentroid: Double
        let spectralFlux: Double
        let crest: Double
        let onsetVariance: Double
        let tempo: Double
        let energy: Double
        let danceability: Double
        let brightness: Double
        let loudnessLufs: Double?
        let truePeak: Double?
    }

    /// Analyzes up to 30 seconds of audio off the main actor using `SFBAudioEngine` and `Accelerate`.
    static func analyze(url: URL) -> RawResult? {
        let decoder: (any PCMDecoding)
        if let audioDecoder = try? AudioDecoder(url: url, detectContentType: true) {
            decoder = audioDecoder
        } else if let dsd = try? DSDDecoder(url: url, detectContentType: true),
                  let dsdPCM = try? DSDPCMDecoder(decoder: dsd) {
            decoder = dsdPCM
        } else {
            return nil
        }

        do {
            try decoder.open()
        } catch {
            return nil
        }
        defer { try? decoder.close() }

        let format = decoder.processingFormat
        let sampleRate = format.sampleRate
        guard sampleRate > 0 else { return nil }

        let totalFrames = decoder.length
        let maxAnalyzeFrames = Int64((sampleRate * 30).rounded())
        if totalFrames > Int64((sampleRate * 40).rounded()), decoder.supportsSeeking {
            let startFrame = Int64(Double(totalFrames) * 0.15)
            try? decoder.seek(to: min(startFrame, max(0, totalFrames - maxAnalyzeFrames)))
        }

        let channels = max(1, Int(format.channelCount))
        let bufferCapacity: AVAudioFrameCount = 4096
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: bufferCapacity) else {
            return nil
        }

        var monoSamples: [Float] = []
        let reservedFrames = totalFrames > 0 ? min(Int(totalFrames), Int(maxAnalyzeFrames)) : Int(sampleRate * 30)
        monoSamples.reserveCapacity(min(reservedFrames, 2_000_000))

        while Int64(monoSamples.count) < maxAnalyzeFrames {
            pcmBuffer.frameLength = 0
            do {
                try decoder.decode(into: pcmBuffer, length: bufferCapacity)
            } catch {
                break
            }
            let framesRead = Int(pcmBuffer.frameLength)
            if framesRead == 0 { break }
            appendMonoSamples(from: pcmBuffer, frameCount: framesRead, channelCount: channels, into: &monoSamples)
        }

        guard !monoSamples.isEmpty else { return nil }
        return computeFeatures(from: monoSamples, sampleRate: sampleRate)
    }

    static func computeFeatures(from samples: [Float], sampleRate: Double) -> RawResult {
        let count = samples.count
        var rmsValue: Float = 0
        vDSP_rmsqv(samples, 1, &rmsValue, vDSP_Length(count))
        var peakValue: Float = 0
        vDSP_maxmgv(samples, 1, &peakValue, vDSP_Length(count))

        let rms = Double(rmsValue)
        let peak = Double(peakValue)
        let crest = rms > 1e-6 ? peak / rms : 1.0
        let loudnessLufs = rms > 1e-6 ? max(-70, 20.0 * log10(rms) - 0.691) : nil
        let truePeak = peak > 1e-6 ? max(-70, 20.0 * log10(peak)) : nil

        let spectral = extractSpectralAndRhythmFeatures(samples: samples, sampleRate: sampleRate)
        let baseline = baselineMoodScores(
            rms: rms,
            centroid: spectral.centroid,
            flux: spectral.flux,
            crest: crest,
            onsetVariance: spectral.onsetVariance,
            tempo: spectral.tempo
        )

        return RawResult(
            rms: rms,
            spectralCentroid: spectral.centroid,
            spectralFlux: spectral.flux,
            crest: crest,
            onsetVariance: spectral.onsetVariance,
            tempo: spectral.tempo,
            energy: baseline.energy,
            danceability: baseline.danceability,
            brightness: baseline.brightness,
            loudnessLufs: loudnessLufs,
            truePeak: truePeak
        )
    }

    static func recomputeMoodScores(
        for rows: [(trackID: String, features: RawResult)]
    ) -> [String: (energy: Double, danceability: Double, brightness: Double)] {
        guard !rows.isEmpty else { return [:] }
        if rows.count == 1, let single = rows.first {
            let b = baselineMoodScores(
                rms: single.features.rms,
                centroid: single.features.spectralCentroid,
                flux: single.features.spectralFlux,
                crest: single.features.crest,
                onsetVariance: single.features.onsetVariance,
                tempo: single.features.tempo
            )
            return [single.trackID: b]
        }

        let blendWeight = min(1.0, Double(rows.count - 1) / 5.0)
        let percentiles = computePercentiles(rows.map(\.features))

        var output: [String: (Double, Double, Double)] = [:]
        output.reserveCapacity(rows.count)
        for row in rows {
            let f = row.features
            let base = baselineMoodScores(
                rms: f.rms, centroid: f.spectralCentroid, flux: f.spectralFlux,
                crest: f.crest, onsetVariance: f.onsetVariance, tempo: f.tempo
            )
            let pEnergy = 0.32 * normalize(f.rms, percentiles["rms"])
                + 0.23 * normalize(f.spectralCentroid, percentiles["centroid"])
                + 0.17 * normalize(f.spectralFlux, percentiles["flux"])
                + 0.18 * normalize(min(f.tempo, 180), percentiles["tempo"])
                + 0.10 * (1 - normalize(f.crest, percentiles["crest"]))
            let tScore = tempoDanceScore(f.tempo)
            let pDance = 0.45 * tScore
                + 0.30 * (1 - normalize(f.onsetVariance, percentiles["onsetVariance"]))
                + 0.15 * (1 - normalize(f.crest, percentiles["crest"]))
                + 0.10 * normalize(f.spectralFlux, percentiles["flux"])
            let pBright = normalize(f.spectralCentroid, percentiles["centroid"])

            let energy = clamp01(lerp(base.energy, pEnergy, t: blendWeight))
            let danceability = clamp01(lerp(base.danceability, pDance, t: blendWeight))
            let brightness = clamp01(lerp(base.brightness, pBright, t: blendWeight))
            output[row.trackID] = (energy, danceability, brightness)
        }
        return output
    }

    // MARK: - Private DSP

    private static func appendMonoSamples(
        from buffer: AVAudioPCMBuffer,
        frameCount: Int,
        channelCount: Int,
        into output: inout [Float]
    ) {
        if let floatChannels = buffer.floatChannelData {
            if channelCount == 1 {
                output.append(contentsOf: UnsafeBufferPointer(start: floatChannels[0], count: frameCount))
            } else if buffer.format.isInterleaved {
                let stride = buffer.stride
                let samples = floatChannels[0]
                for frame in 0..<frameCount {
                    var sum: Float = 0
                    let base = frame * stride
                    for ch in 0..<channelCount {
                        sum += samples[base + ch]
                    }
                    output.append(sum / Float(channelCount))
                }
            } else {
                var mono = [Float](repeating: 0, count: frameCount)
                var factor = 1.0 / Float(channelCount)
                for channel in 0..<channelCount {
                    vDSP_vsma(floatChannels[channel], 1, &factor, mono, 1, &mono, 1, vDSP_Length(frameCount))
                }
                output.append(contentsOf: mono)
            }
            return
        }

        if let int16Channels = buffer.int16ChannelData {
            let scale = 1.0 / (32768.0 * Double(channelCount))
            for frame in 0..<frameCount {
                var sum = 0.0
                for channel in 0..<channelCount {
                    sum += Double(int16Channels[channel][frame])
                }
                output.append(Float(sum * scale))
            }
        }
    }

    private static func extractSpectralAndRhythmFeatures(
        samples: [Float],
        sampleRate: Double
    ) -> (centroid: Double, flux: Double, tempo: Double, onsetVariance: Double) {
        let fftSize = 2048
        let hopSize = 1024
        guard samples.count >= fftSize else {
            return (centroid: 1_500, flux: 0.1, tempo: 120, onsetVariance: 0.3)
        }

        let log2n = vDSP_Length(11) // 2^11 == 2048
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return (centroid: 1_500, flux: 0.1, tempo: 120, onsetVariance: 0.3)
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        let halfBins = fftSize / 2
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        var windowed = [Float](repeating: 0, count: fftSize)
        var realPart = [Float](repeating: 0, count: halfBins)
        var imagPart = [Float](repeating: 0, count: halfBins)
        var magnitudes = [Float](repeating: 0, count: halfBins)
        var prevMagnitudes = [Float](repeating: 0, count: halfBins)

        var binFrequencies = [Float](repeating: 0, count: halfBins)
        let freqStep = Float(sampleRate) / Float(fftSize)
        for bin in 0..<halfBins {
            binFrequencies[bin] = Float(bin) * freqStep
        }

        var centroidSum = 0.0
        var centroidFrames = 0
        var fluxCurve: [Double] = []
        let maxFrameStart = samples.count - fftSize
        fluxCurve.reserveCapacity(maxFrameStart / hopSize + 1)

        var frameStart = 0
        var hasPrevious = false
        while frameStart <= maxFrameStart {
            samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                vDSP_vmul(base.advanced(by: frameStart), 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
            }

            realPart.withUnsafeMutableBufferPointer { realBuf in
                imagPart.withUnsafeMutableBufferPointer { imagBuf in
                    var splitComplex = DSPSplitComplex(realp: realBuf.baseAddress!, imagp: imagBuf.baseAddress!)
                    windowed.withUnsafeBufferPointer { winBuf in
                        winBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfBins) { complexPtr in
                            vDSP_ctoz(complexPtr, 2, &splitComplex, 1, vDSP_Length(halfBins))
                        }
                    }
                    vDSP_fft_zrip(fftSetup, &splitComplex, 1, log2n, FFTDirection(FFT_FORWARD))
                    splitComplex.imagp[0] = 0
                    vDSP_zvabs(&splitComplex, 1, &magnitudes, 1, vDSP_Length(halfBins))
                }
            }

            var magSum: Float = 0
            vDSP_sve(magnitudes, 1, &magSum, vDSP_Length(halfBins))

            if magSum > 1e-4 {
                var weightedSum: Float = 0
                vDSP_dotpr(magnitudes, 1, binFrequencies, 1, &weightedSum, vDSP_Length(halfBins))
                centroidSum += Double(weightedSum / magSum)
                centroidFrames += 1
            }

            if hasPrevious {
                var positiveFlux = 0.0
                for bin in 0..<halfBins {
                    let diff = magnitudes[bin] - prevMagnitudes[bin]
                    if diff > 0 { positiveFlux += Double(diff) }
                }
                let normalizedFlux = magSum > 1e-4 ? positiveFlux / Double(magSum) : 0
                fluxCurve.append(normalizedFlux)
            }

            prevMagnitudes = magnitudes
            hasPrevious = true
            frameStart += hopSize
        }

        let avgCentroid = centroidFrames > 0 ? centroidSum / Double(centroidFrames) : 1_500
        let avgFlux = fluxCurve.isEmpty ? 0.1 : (fluxCurve.reduce(0, +) / Double(fluxCurve.count))
        let rhythm = estimateTempoAndVariance(onsetCurve: fluxCurve, hopRateHz: sampleRate / Double(hopSize))
        return (centroid: avgCentroid, flux: avgFlux, tempo: rhythm.tempo, onsetVariance: rhythm.onsetVariance)
    }

    private static func estimateTempoAndVariance(
        onsetCurve: [Double],
        hopRateHz: Double
    ) -> (tempo: Double, onsetVariance: Double) {
        guard onsetCurve.count > 16, hopRateHz > 0 else {
            return (120.0, 0.35)
        }
        let mean = onsetCurve.reduce(0, +) / Double(onsetCurve.count)
        let centered = onsetCurve.map { max(0, $0 - mean) }
        let totalEnergy = centered.reduce(0) { $0 + $1 * $1 }
        guard totalEnergy > 1e-6 else {
            return (120.0, 0.35)
        }

        let minLag = max(1, Int((hopRateHz * 60.0 / 180.0).rounded()))
        let maxLag = min(onsetCurve.count / 2, Int((hopRateHz * 60.0 / 60.0).rounded()))
        guard maxLag > minLag else {
            return (120.0, 0.35)
        }

        var bestLag = (minLag + maxLag) / 2
        var bestCorrelation = -1.0
        var sumCorrelation = 0.0
        var lagCount = 0

        for lag in minLag...maxLag {
            var corr = 0.0
            for idx in 0..<(centered.count - lag) {
                corr += centered[idx] * centered[idx + lag]
            }
            let normalized = corr / totalEnergy
            sumCorrelation += normalized
            lagCount += 1
            if normalized > bestCorrelation {
                bestCorrelation = normalized
                bestLag = lag
            }
        }

        var bpm = (hopRateHz * 60.0) / Double(bestLag)
        while bpm < 75 { bpm *= 2 }
        while bpm > 175 { bpm /= 2 }
        bpm = min(max(bpm, 60.0), 180.0)

        let avgCorr = lagCount > 0 ? sumCorrelation / Double(lagCount) : 0
        let clarity = bestCorrelation > 1e-4 ? min(1.0, max(0.0, (bestCorrelation - avgCorr) / bestCorrelation)) : 0.3
        let onsetVariance = min(1.0, max(0.0, 1.0 - clarity))
        return (bpm, onsetVariance)
    }

    private static func baselineMoodScores(
        rms: Double,
        centroid: Double,
        flux: Double,
        crest: Double,
        onsetVariance: Double,
        tempo: Double
    ) -> (energy: Double, danceability: Double, brightness: Double) {
        let rmsNorm = sigmoidRatio(rms, center: 0.14, spread: 0.08)
        let brightNorm = sigmoidRatio(centroid, center: 2_000, spread: 1_000)
        let fluxNorm = sigmoidRatio(flux, center: 0.25, spread: 0.14)
        let tempoNorm = clamp01((min(tempo, 180) - 60) / 120)
        let crestNorm = sigmoidRatio(crest, center: 4.5, spread: 2.0)

        let energy = clamp01(0.32 * rmsNorm + 0.23 * brightNorm + 0.17 * fluxNorm + 0.18 * tempoNorm + 0.10 * (1 - crestNorm))
        let tScore = tempoDanceScore(tempo)
        let danceability = clamp01(0.45 * tScore + 0.30 * (1 - clamp01(onsetVariance)) + 0.15 * (1 - crestNorm) + 0.10 * fluxNorm)
        return (energy, danceability, clamp01(brightNorm))
    }

    private struct Percentile {
        let p1, p5, p50, p95, p99: Double
    }

    private static func computePercentiles(_ rows: [RawResult]) -> [String: Percentile] {
        func percentileSet(_ values: [Double]) -> Percentile? {
            let sorted = values.filter(\.isFinite).sorted()
            guard !sorted.isEmpty else { return nil }
            func pick(_ p: Double) -> Double {
                let rank = p * Double(sorted.count - 1)
                let low = Int(rank)
                let high = min(low + 1, sorted.count - 1)
                return sorted[low] + (rank - Double(low)) * (sorted[high] - sorted[low])
            }
            return Percentile(p1: pick(0.01), p5: pick(0.05), p50: pick(0.5), p95: pick(0.95), p99: pick(0.99))
        }
        var map: [String: Percentile] = [:]
        if let p = percentileSet(rows.map(\.rms)) { map["rms"] = p }
        if let p = percentileSet(rows.map(\.spectralCentroid)) { map["centroid"] = p }
        if let p = percentileSet(rows.map(\.spectralFlux)) { map["flux"] = p }
        if let p = percentileSet(rows.map(\.crest)) { map["crest"] = p }
        if let p = percentileSet(rows.map(\.onsetVariance)) { map["onsetVariance"] = p }
        if let p = percentileSet(rows.map { min($0.tempo, 180) }) { map["tempo"] = p }
        return map
    }

    private static func normalize(_ value: Double, _ percentile: Percentile?) -> Double {
        guard let percentile else { return 0.5 }
        let spread = (percentile.p95 - percentile.p5) / 2
        guard spread > 1e-9 else { return 0.5 }
        let clamped = min(max(value, percentile.p1), percentile.p99)
        return 1 / (1 + exp(-2.5 * (clamped - percentile.p50) / spread))
    }

    private static func sigmoidRatio(_ value: Double, center: Double, spread: Double) -> Double {
        guard spread > 0 else { return 0.5 }
        return 1 / (1 + exp(-2.0 * (value - center) / spread))
    }

    private static func tempoDanceScore(_ tempo: Double) -> Double {
        switch tempo {
        case ...60, 180...: return 0
        case ...115: return (tempo - 60) / 55
        default: return (180 - tempo) / 65
        }
    }

    private static func lerp(_ a: Double, _ b: Double, t: Double) -> Double {
        a + (b - a) * t
    }

    private static func clamp01(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }
}
