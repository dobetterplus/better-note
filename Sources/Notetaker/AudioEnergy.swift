import Foundation
import AVFoundation
import Darwin

/// Turns mach host times (what the audio callbacks hand us) into wall-clock `Date`s,
/// so the Mic stream and the System stream can be pinned to the same clock.
enum HostClock {

    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 1.0 / 1_000_000_000 }
        return (Double(info.numer) / Double(info.denom)) / 1_000_000_000
    }()

    /// A host-time reading converted to seconds.
    static func seconds(_ hostTime: UInt64) -> Double {
        Double(hostTime) * secondsPerTick
    }

    /// The wall-clock moment a host time refers to.
    /// (Read "now" on both clocks and subtract — accurate to well under a millisecond.)
    static func date(forHostTime hostTime: UInt64) -> Date {
        guard hostTime > 0 else { return Date() }
        let nowTicks = mach_absolute_time()
        let elapsed = seconds(nowTicks) - seconds(hostTime)
        return Date().addingTimeInterval(-elapsed)
    }
}

/// Measures how loud a slice of a recorded stream actually is.
///
/// Used by `BleedFilter`: Chris's own voice into his close mic is roughly 30 dB louder
/// than the far side leaking out of his speakers and back into that same mic, so the
/// level of a segment tells us who really said it.
enum AudioEnergy {

    /// Anything quieter than this (or missing entirely) reads as silence.
    static let floorDb: Double = -120

    /// Length of a recorded stream, in its own clock.
    static func duration(ofFileAt url: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }

    /// RMS level, in dBFS, of one time range of a file — **in that file's own clock**.
    /// Reads only the frames asked for. Channels are averaged together.
    /// A range that falls outside the file returns the floor.
    static func rmsDb(fileURL: URL, from: TimeInterval, to: TimeInterval) -> Double {
        guard let file = try? AVAudioFile(forReading: fileURL) else { return floorDb }
        return rmsDb(file: file, from: from, to: to)
    }

    /// The same, on a file that is already open (the bleed filter reads hundreds of
    /// slices from one file). Moves the file's read position.
    static func rmsDb(file: AVAudioFile, from: TimeInterval, to: TimeInterval) -> Double {
        let format = file.processingFormat
        let rate = format.sampleRate
        let totalFrames = file.length
        guard rate > 0, totalFrames > 0 else { return floorDb }

        var startFrame = AVAudioFramePosition((max(0, from) * rate).rounded())
        var endFrame = AVAudioFramePosition((max(0, to) * rate).rounded())
        startFrame = min(max(0, startFrame), totalFrames)
        endFrame = min(max(startFrame, endFrame), totalFrames)

        let wanted = AVAudioFrameCount(endFrame - startFrame)
        guard wanted > 0 else { return floorDb }

        let chunkSize: AVAudioFrameCount = 32_768
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: min(chunkSize, wanted)) else {
            return floorDb
        }

        file.framePosition = startFrame

        // Loudness is judged by the TYPICAL 200 ms slice (median), not the average: one loud
        // second of Chris at the edge of a faint bleed segment must not rescue the whole line.
        let windowFrames = max(1, Int(rate * 0.2))
        var windowDbs: [Double] = []
        var windowSum = 0.0
        var windowCount = 0
        var remaining = wanted

        while remaining > 0 {
            let want = min(AVAudioFrameCount(buffer.frameCapacity), remaining)
            do {
                try file.read(into: buffer, frameCount: want)
            } catch {
                break
            }
            let got = buffer.frameLength
            guard got > 0, let channels = buffer.floatChannelData else { break }

            // Interleaved buffers expose every channel through a single pointer.
            let planeCount = format.isInterleaved ? 1 : Int(format.channelCount)
            let samplesPerPlane = format.isInterleaved
                ? Int(got) * Int(format.channelCount)
                : Int(got)

            let channelCount = Int(format.channelCount)
            for frame in 0..<Int(got) {
                var frameEnergy = 0.0
                if format.isInterleaved {
                    let samples = channels[0]
                    for ch in 0..<channelCount {
                        let value = Double(samples[frame * channelCount + ch])
                        frameEnergy += value * value
                    }
                } else {
                    for plane in 0..<planeCount {
                        let value = Double(channels[plane][frame])
                        frameEnergy += value * value
                    }
                }
                windowSum += frameEnergy / Double(max(1, channelCount))
                windowCount += 1
                if windowCount >= windowFrames {
                    windowDbs.append(dbOf(meanSquare: windowSum / Double(windowCount)))
                    windowSum = 0; windowCount = 0
                }
            }
            _ = samplesPerPlane
            remaining -= got
        }
        // Keep a trailing partial window only if there was no full one.
        if windowDbs.isEmpty, windowCount > 0 {
            windowDbs.append(dbOf(meanSquare: windowSum / Double(windowCount)))
        }
        guard !windowDbs.isEmpty else { return floorDb }
        let sorted = windowDbs.sorted()
        return sorted[sorted.count / 2]
    }

    private static func dbOf(meanSquare: Double) -> Double {
        let rms = meanSquare.squareRoot()
        guard rms > 0 else { return floorDb }
        return max(floorDb, 20 * log10(rms))
    }
}
