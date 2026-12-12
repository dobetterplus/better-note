import Foundation
import AVFoundation

/// One raw segment plus everything the BleedFilter worked out about it — written to
/// `segments.json` so a Meeting that filtered badly can be inspected after the fact.
struct SegmentDecision: Sendable {
    let speaker: String
    let start: TimeInterval      // aligned clock: seconds since Record was pressed
    let end: TimeInterval
    let text: String
    let micDb: Double?
    let systemDb: Double?
    let wordOverlap: Double
    let dropped: Bool
    let reason: String           // "text", "energy", or ""
}

/// Removes speaker "bleed": Chris records with open speakers, so his microphone hears the
/// far side of the call and the Mic stream ends up containing the Others' words a beat
/// later. Two independent rules — a segment is dropped if EITHER fires.
///
///  1. **Text**: the System stream is a clean digital copy, so Mic-stream text that repeats
///     what the System stream says at about the same moment is bleed, not Chris.
///  2. **Energy**: bleed is far quieter than Chris's own voice into his close mic.
enum BleedFilter {

    // MARK: - Text rule

    /// Seconds of slack around a Mic segment when looking for the same words on the System stream.
    static let window: TimeInterval = 4.0
    /// Fraction of a Mic segment's words that must also appear nearby on the System stream.
    static let threshold = 0.6
    /// Very short fragments ("yeah", "okay") are never treated as bleed.
    static let minimumWords = 3

    // MARK: - Energy rule
    //
    // Measured on the 45 s reference Meeting (2026-08-15 0900), Shure close mic + open speakers:
    //   Chris actually speaking .................. −22 … −28 dBFS RMS
    //   Far side leaking speaker → mic ........... −55 … −60 dBFS RMS
    // A ~30 dB gap, so an 18 dB drop below Chris's own typical level is a safe cut-off.
    // The rule only fires while the System stream is audibly playing, so a quiet aside on
    // an otherwise silent call is never mistaken for bleed.

    /// Chris's "typical speaking level" is the 80th percentile of the Mic segments he
    /// most likely said: the ones where the far side was quiet. On a call where Chris
    /// mostly listens, most Mic segments are bleed, and a percentile over all of them sat
    /// at bleed level and let every bleed line through as "Chris".
    static let referencePercentile = 0.8
    /// Used only when too few Mic segments happened over a quiet far side to go on: the
    /// loudest end of everything, which is still Chris's close mic on almost any call.
    static let fallbackReferencePercentile = 0.95
    /// How far below that reference a Mic segment has to sit before it looks like bleed.
    static let quietBelowReferenceDb: Double = 18
    /// The System stream counts as "audibly playing" above this level.
    static let systemActiveDb: Double = -50
    /// With fewer Mic segments than this there is no reliable reference — skip the energy rule.
    static let minimumMicSegmentsForEnergyRule = 2
    /// A Mic segment within this many dB of Chris's typical level is Chris, even if the
    /// words repeat the far side (mirroring). Real bleed sits ~30 dB below.
    static let mirrorToleranceDb: Double = 8

    struct Result {
        var kept: [TranscriptSegment]
        var decisions: [SegmentDecision]
        var droppedText: Int
        var droppedEnergy: Int
    }

    /// Times on `segments` are on the aligned clock (seconds since Record was pressed).
    /// The stream offsets are subtracted back out before reading the audio files.
    static func analyze(segments: [TranscriptSegment],
                        micFileURL: URL?,
                        systemFileURL: URL?,
                        micStartOffset: TimeInterval,
                        systemStartOffset: TimeInterval,
                        micSpeaker: String = NotetakerSettings.speakerName,
                        systemSpeaker: String = "Others") -> Result {

        let ordered = segments.sorted { $0.start < $1.start }
        let systemSegments = ordered.filter { $0.speaker == systemSpeaker }
        let micSegments = ordered.filter { $0.speaker == micSpeaker }

        // Levels for every Mic segment, on both streams, over the same wall-clock range.
        // Each file is opened once for the whole pass, not once per segment.
        let micFile = micFileURL.flatMap { try? AVAudioFile(forReading: $0) }
        let systemFile = systemFileURL.flatMap { try? AVAudioFile(forReading: $0) }
        var micDb: [Int: Double] = [:]
        var systemDb: [Int: Double] = [:]
        for (index, segment) in ordered.enumerated() where segment.speaker == micSpeaker {
            if let micFile {
                micDb[index] = AudioEnergy.rmsDb(file: micFile,
                                                 from: segment.start - micStartOffset,
                                                 to: segment.end - micStartOffset)
            }
            if let systemFile {
                systemDb[index] = AudioEnergy.rmsDb(file: systemFile,
                                                    from: segment.start - systemStartOffset,
                                                    to: segment.end - systemStartOffset)
            }
        }

        // Chris's typical speaking level, taken from the Mic segments where the far side
        // was quiet (so they can't be bleed). Too few of those: the loud end of them all.
        var chrisReference: Double?
        if micFile != nil, micSegments.count >= minimumMicSegmentsForEnergyRule {
            let quietFarSide = micDb.compactMap { index, level -> Double? in
                let theirs = systemDb[index] ?? AudioEnergy.floorDb
                return theirs <= systemActiveDb ? level : nil
            }
            if quietFarSide.count >= minimumMicSegmentsForEnergyRule {
                chrisReference = percentile(quietFarSide, referencePercentile)
            } else {
                chrisReference = percentile(Array(micDb.values), fallbackReferencePercentile)
            }
        }

        var decisions: [SegmentDecision] = []
        var kept: [TranscriptSegment] = []
        var droppedText = 0
        var droppedEnergy = 0

        for (index, segment) in ordered.enumerated() {
            guard segment.speaker == micSpeaker else {
                decisions.append(SegmentDecision(speaker: segment.speaker,
                                                 start: segment.start,
                                                 end: segment.end,
                                                 text: segment.text,
                                                 micDb: nil,
                                                 systemDb: nil,
                                                 wordOverlap: 0,
                                                 dropped: false,
                                                 reason: ""))
                kept.append(segment)
                continue
            }

            // Rule 1 — the same words on the System stream at about the same moment.
            let words = tokens(segment.text)
            var overlap = 0.0
            if words.count >= minimumWords {
                let nearby = systemSegments.filter {
                    $0.end >= segment.start - window && $0.start <= segment.end + window
                }
                if !nearby.isEmpty {
                    let bag = Set(nearby.flatMap { tokens($0.text) })
                    let hits = words.filter { bag.contains($0) }.count
                    overlap = Double(hits) / Double(words.count)
                }
            }
            // Chris often mirrors the other side ("you didn't take days off"). If the line is
            // at his normal close-mic loudness it is him, however similar the words — the
            // text rule may only fire when the line is also clearly quieter than he sounds.
            var soundsLikeChris = false
            if let chrisReference, let mine = micDb[index] {
                soundsLikeChris = mine >= chrisReference - mirrorToleranceDb
            }
            let textSaysBleed = overlap >= threshold && !soundsLikeChris

            // Rule 2 — far too quiet to be Chris, while the far side was audibly playing.
            var energySaysBleed = false
            if let chrisReference, let mine = micDb[index] {
                let theirs = systemDb[index] ?? AudioEnergy.floorDb
                // Far below Chris's own level, and either the far side was audibly playing
                // or the line is so faint (below the absolute floor) it can't be a close mic.
                // Only while the far side was audibly playing — a soft aside on a silent
                // call ("I'm waiting…") is Chris and must never be dropped.
                energySaysBleed = mine < chrisReference - quietBelowReferenceDb
                    && theirs > systemActiveDb
            }

            let reason = textSaysBleed ? "text" : (energySaysBleed ? "energy" : "")
            if textSaysBleed { droppedText += 1 }
            else if energySaysBleed { droppedEnergy += 1 }

            decisions.append(SegmentDecision(speaker: segment.speaker,
                                             start: segment.start,
                                             end: segment.end,
                                             text: segment.text,
                                             micDb: micDb[index],
                                             systemDb: systemDb[index],
                                             wordOverlap: overlap,
                                             dropped: !reason.isEmpty,
                                             reason: reason))
            if reason.isEmpty { kept.append(segment) }
        }

        return Result(kept: kept,
                      decisions: decisions,
                      droppedText: droppedText,
                      droppedEnergy: droppedEnergy)
    }

    /// The text rule on its own, for the live feed during a Meeting.
    ///
    /// The loudness rule cannot run live: it reads the finished audio files and needs a
    /// whole-Meeting sense of how loud Chris normally is. So `RollingTranscript` uses only
    /// this, and the finished Transcript still gets both rules through `analyze` after Stop.
    /// Same numbers, same tokens, no loudness — the only thing missing is the mirroring
    /// guard, so live will occasionally hand a line Chris repeated back to the other side.
    ///
    /// - Parameter nearbySystemText: every System-stream line within `window` seconds
    ///   either side of the Mic line being judged.
    static func textRuleFires(micText: String, nearbySystemText: [String]) -> Bool {
        let words = tokens(micText)
        guard words.count >= minimumWords, !nearbySystemText.isEmpty else { return false }
        let bag = Set(nearbySystemText.flatMap { tokens($0) })
        let hits = words.filter { bag.contains($0) }.count
        return Double(hits) / Double(words.count) >= threshold
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double? {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return nil }
        let position = Double(sorted.count - 1) * fraction
        return sorted[Int(position.rounded())]
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
