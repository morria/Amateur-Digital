//
//  TimelineDecoder.swift
//  AmateurDigitalCore
//
//  Decodes a stretch of keying timeline as a whole. Where the streaming
//  decoders adapt element by element — and so read the first few
//  characters of a transmission with a dit length and gap thresholds
//  they are still learning — this fits one dit length, one set of gap
//  clusters and one tone frequency to the entire window, then decodes
//  it with a beam that crosses character boundaries. It is a pure
//  function of the timeline: no audio, no state, so it can be replayed
//  and tuned offline.
//

import Foundation

public struct TimelineDecoder {

    /// Timing parameters fitted to a window of elements.
    public struct Fit: Equatable {
        public var ditSamples: Double
        public var dahSamples: Double
        public var ditCV: Double
        public var dahCV: Double
        /// Gap cluster centres in dits.
        public var intraGapDits: Double
        public var charGapDits: Double
        public var wordGapDits: Double
        public var frequency: Double
        public var elementCount: Int
        public var sampleRate: Double
        /// Whether the window has the two tight duration clusters ~3×
        /// apart that keyed CW has and noise does not. A revision is only
        /// trusted when this holds.
        public var isRhythmic: Bool

        public var dahDitRatio: Double { dahSamples / max(ditSamples, 1) }
        public var wpm: Double { MorseCodec.wpm(forDitDuration: ditSamples / sampleRate) }
    }

    /// Hypotheses kept per element.
    public var beamWidth = 24
    /// Log-space standard deviation of element durations around the
    /// fitted dit and dah.
    public var elementSigma = 0.25
    /// Log-space standard deviation of gaps around the fitted centres.
    public var gapSigma = 0.30
    /// A gap class is branched on when its log-likelihood is within this
    /// margin of the best class — the "may change" cases.
    public var branchMargin = 2.5
    /// Scale on the ham-text character prior (see BayesianCWDecoder).
    public var priorWeight = 0.35
    /// Largest per-cluster coefficient of variation still called rhythmic.
    public var maxClassCV = 0.32

    public let sampleRate: Double

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    // MARK: - Fit

    /// Fit timing to a window. `priorDitSamples` (the streaming
    /// decoder's current estimate) breaks the tie when the window holds
    /// only one duration cluster — a run of all dits or all dahs.
    public func fit(_ elements: [KeyingElement], priorDitSamples: Double? = nil) -> Fit? {
        let durations = elements.map(\.duration).filter { $0 > 0 }
        guard !durations.isEmpty else { return nil }
        let logs = durations.map { log($0) }

        var dits: [Double] = []
        var dahs: [Double] = []
        var rhythmic = false

        if durations.count >= 4,
           let (lo, hi) = Self.twoMeans(logs),
           hi - lo >= log(1.6) {
            for (d, l) in zip(durations, logs) {
                if abs(l - lo) <= abs(l - hi) { dits.append(d) } else { dahs.append(d) }
            }
            rhythmic = true
        } else if let prior = priorDitSamples, prior > 0 {
            for d in durations {
                if d < prior * 2.0 { dits.append(d) } else { dahs.append(d) }
            }
        } else {
            return nil
        }

        var ditMean = Self.mean(dits)
        var dahMean = Self.mean(dahs)
        if dits.isEmpty, let prior = priorDitSamples { ditMean = prior }
        if dahs.isEmpty { dahMean = ditMean * 3 }
        if dits.isEmpty, dahs.isEmpty { return nil }
        if dits.isEmpty { ditMean = dahMean / 3 }

        var ratio = dahMean / max(ditMean, 1)
        if ratio < 1.8 || ratio > 5.5 {
            // Not two proper clusters after all: fall back on the prior.
            guard let prior = priorDitSamples, prior > 0 else { return nil }
            dits = durations.filter { $0 < prior * 2.0 }
            dahs = durations.filter { $0 >= prior * 2.0 }
            ditMean = dits.isEmpty ? prior : Self.mean(dits)
            dahMean = dahs.isEmpty ? ditMean * 3 : Self.mean(dahs)
            ratio = dahMean / max(ditMean, 1)
            rhythmic = false
        }

        let ditCV = Self.cv(dits)
        let dahCV = Self.cv(dahs)
        rhythmic = rhythmic
            && dits.count >= 2 && dahs.count >= 2
            && ratio >= 2.0 && ratio <= 4.8
            && ditCV <= maxClassCV && dahCV <= maxClassCV

        // Gaps in dits. The intra cluster is pinned by the dit fit; the
        // rest split into character and word gaps by their own two-means
        // so a Farnsworth fist (10-dit character gaps) fits as well as a
        // compressed one.
        var gapDits: [Double] = []
        for i in 0..<(elements.count - 1) {
            let g = (elements[i + 1].start - elements[i].end) / ditMean
            if g > 0, g <= 40 { gapDits.append(g) }
        }
        let intra = gapDits.filter { $0 < 2.0 }
        let wide = gapDits.filter { $0 >= 2.0 }
        let intraCenter = intra.isEmpty ? 1.0 : min(max(Self.mean(intra), 0.2), 1.8)

        var charCenter = 3.0
        var wordCenter = 7.0
        if wide.count >= 2, let (lo, hi) = Self.twoMeans(wide.map { log($0) }), hi - lo >= log(1.6) {
            charCenter = exp(lo)
            wordCenter = exp(hi)
        } else if !wide.isEmpty {
            let c = Self.mean(wide)
            if c <= 6 {
                charCenter = c
                wordCenter = max(7, 2.5 * c)
            } else {
                wordCenter = c
            }
        }
        charCenter = min(max(charCenter, 1.8), 14)
        wordCenter = min(max(wordCenter, charCenter * 1.6), 60)

        let frequency = Self.median(elements.map(\.frequency))

        return Fit(ditSamples: ditMean, dahSamples: dahMean, ditCV: ditCV, dahCV: dahCV,
                   intraGapDits: intraCenter, charGapDits: charCenter, wordGapDits: wordCenter,
                   frequency: frequency, elementCount: elements.count, sampleRate: sampleRate,
                   isRhythmic: rhythmic)
    }

    // MARK: - Decode

    private struct Hypothesis {
        var text: [Character]
        var partial: [MorseElement]
        var score: Double
    }

    /// Decode a run of consecutive elements with a fit. Gaps between
    /// elements are read from the timeline; the gap before the first
    /// element and after the last are not part of the run.
    public func decode(_ elements: ArraySlice<KeyingElement>, fit: Fit) -> String {
        let run = Array(elements)
        guard !run.isEmpty else { return "" }

        let logDit = log(max(fit.ditSamples, 1))
        let logDah = log(max(fit.dahSamples, 1))
        let logIntra = log(fit.intraGapDits * fit.ditSamples)
        let logChar = log(fit.charGapDits * fit.ditSamples)
        let logWord = log(fit.wordGapDits * fit.ditSamples)

        func gaussian(_ x: Double, _ mu: Double, _ sigma: Double) -> Double {
            let z = (x - mu) / sigma
            return -0.5 * z * z
        }

        var beam = [Hypothesis(text: [], partial: [], score: 0)]

        for (i, element) in run.enumerated() {
            let logD = log(max(element.duration, 1))
            let ditLL = gaussian(logD, logDit, elementSigma)
            let dahLL = gaussian(logD, logDah, elementSigma)

            // Extend every hypothesis with both readings of the element.
            var extended: [Hypothesis] = []
            extended.reserveCapacity(beam.count * 2)
            for hyp in beam {
                for (el, ll) in [(MorseElement.dit, ditLL), (MorseElement.dah, dahLL)] {
                    var next = hyp
                    next.partial.append(el)
                    guard MorseCodec.isValidPrefix(next.partial) else { continue }
                    next.score += ll
                    extended.append(next)
                }
            }

            var stepped: [Hypothesis] = []
            if i == run.count - 1 {
                for hyp in extended {
                    if let closed = close(hyp, space: false) { stepped.append(closed) }
                }
            } else {
                let logG = log(max(run[i + 1].start - element.end, 1))
                // Shorter than the intra centre is still intra; longer than
                // the word centre is still a word gap.
                let intraLL = gaussian(max(logG, logIntra), logIntra, gapSigma)
                let charLL = gaussian(logG, logChar, gapSigma)
                let wordLL = gaussian(min(logG, logWord), logWord, gapSigma)
                let best = max(intraLL, charLL, wordLL)

                for hyp in extended {
                    if intraLL >= best - branchMargin {
                        var next = hyp
                        next.score += intraLL
                        stepped.append(next)
                    }
                    if charLL >= best - branchMargin, var closed = close(hyp, space: false) {
                        closed.score += charLL
                        stepped.append(closed)
                    }
                    if wordLL >= best - branchMargin, var closed = close(hyp, space: true) {
                        closed.score += wordLL
                        stepped.append(closed)
                    }
                }
            }

            // Merge duplicates, prune to the beam.
            var bestByKey: [String: Hypothesis] = [:]
            for hyp in stepped {
                let key = String(hyp.text) + "|" + hyp.partial.map { $0 == .dit ? "." : "-" }.joined()
                if let existing = bestByKey[key], existing.score >= hyp.score { continue }
                bestByKey[key] = hyp
            }
            beam = Array(bestByKey.values.sorted { $0.score > $1.score }.prefix(beamWidth))

            if beam.isEmpty {
                return greedyDecode(run, fit: fit)
            }
        }

        guard let winner = beam.first else { return greedyDecode(run, fit: fit) }
        return String(winner.text).trimmingCharacters(in: .whitespaces)
    }

    /// Close the partial character; nil if it isn't a Morse character.
    private func close(_ hyp: Hypothesis, space: Bool) -> Hypothesis? {
        guard let char = MorseCodec.decode(hyp.partial) else { return nil }
        var next = hyp
        if let expansion = MorseCodec.prosignText(for: char) {
            next.text.append(contentsOf: expansion)
        } else {
            next.text.append(char)
        }
        if space { next.text.append(" ") }
        next.partial = []
        next.score += priorWeight * BayesianCWDecoder.characterLogPrior(char)
        return next
    }

    /// Threshold decode for when no beam hypothesis survives (a run with
    /// an unpronounceable stretch — the streaming decoders skip it too).
    private func greedyDecode(_ run: [KeyingElement], fit: Fit) -> String {
        let ditDahBoundary = (fit.ditSamples * fit.dahSamples).squareRoot()
        let charGap = (fit.intraGapDits * fit.charGapDits).squareRoot() * fit.ditSamples
        let wordGap = (fit.charGapDits * fit.wordGapDits).squareRoot() * fit.ditSamples
        var text: [Character] = []
        var partial: [MorseElement] = []
        func flush(space: Bool) {
            if let c = MorseCodec.decode(partial) {
                if let expansion = MorseCodec.prosignText(for: c) {
                    text.append(contentsOf: expansion)
                } else {
                    text.append(c)
                }
            }
            partial.removeAll()
            if space, text.last != " ", !text.isEmpty { text.append(" ") }
        }
        for (i, element) in run.enumerated() {
            partial.append(element.duration <= ditDahBoundary ? .dit : .dah)
            if i < run.count - 1 {
                let gap = run[i + 1].start - element.end
                if gap >= wordGap { flush(space: true) }
                else if gap >= charGap { flush(space: false) }
            }
        }
        flush(space: false)
        return String(text).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Statistics

    /// 1-D two-means in the given space, seeded at the quartiles.
    /// Returns (low centre, high centre) or nil when there are too few
    /// points.
    static func twoMeans(_ values: [Double]) -> (Double, Double)? {
        guard values.count >= 2 else { return nil }
        let sorted = values.sorted()
        var lo = sorted[sorted.count / 4]
        var hi = sorted[(sorted.count * 3) / 4]
        guard hi > lo else { return (lo, hi) }
        for _ in 0..<12 {
            var loSum = 0.0, loN = 0.0, hiSum = 0.0, hiN = 0.0
            for v in sorted {
                if abs(v - lo) <= abs(v - hi) { loSum += v; loN += 1 } else { hiSum += v; hiN += 1 }
            }
            guard loN > 0, hiN > 0 else { break }
            let newLo = loSum / loN
            let newHi = hiSum / hiN
            if abs(newLo - lo) < 1e-6, abs(newHi - hi) < 1e-6 { break }
            lo = newLo
            hi = newHi
        }
        return (lo, hi)
    }

    static func mean(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    static func cv(_ values: [Double]) -> Double {
        guard values.count >= 2 else { return 0 }
        let m = mean(values)
        guard m > 0 else { return .infinity }
        let variance = values.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(values.count)
        return variance.squareRoot() / m
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
