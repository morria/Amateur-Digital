//
//  RevisingCWDecoderTests.swift
//  AmateurDigitalCoreTests
//
//  The timeline decoder is a pure function of keying timing, so it is
//  tested on synthetic timelines; the revising wrapper is tested on
//  real modulated audio through each streaming decoder, checking that
//  its event protocol replays to the same text it reports.
//

import XCTest
@testable import AmateurDigitalCore

final class RevisingCWDecoderTests: XCTestCase {

    private let sampleRate = 48_000.0

    /// Build a keying timeline for `text` at `wpm`, with optional
    /// multiplicative jitter on every element and gap.
    private func timeline(_ text: String, wpm: Double, farnsworthWPM: Double? = nil,
                          jitter: Double = 0, seed: UInt64 = 1) -> [KeyingElement] {
        let dit = MorseCodec.ditDuration(forWPM: wpm) * sampleRate
        let gapDit = MorseCodec.ditDuration(forWPM: farnsworthWPM ?? wpm) * sampleRate
        var rng = seed
        func noise() -> Double {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let u = Double(rng >> 11) / Double(1 << 53)
            return 1 + jitter * (u * 2 - 1)
        }
        var elements: [KeyingElement] = []
        var t = 10_000.0
        for (w, word) in text.split(separator: " ").enumerated() {
            if w > 0 { t += 7 * gapDit * noise() }
            for (c, char) in word.enumerated() {
                if c > 0 { t += 3 * gapDit * noise() }
                guard let pattern = MorseCodec.encode(char) else { continue }
                for (e, element) in pattern.enumerated() {
                    if e > 0 { t += dit * noise() }
                    let length = (element == .dit ? dit : 3 * dit) * noise()
                    elements.append(KeyingElement(start: t, end: t + length, snr: 50, frequency: 700))
                    t += length
                }
            }
        }
        return elements
    }

    // MARK: - TimelineDecoder

    func testCleanTimelineDecodesExactly() {
        let decoder = TimelineDecoder(sampleRate: sampleRate)
        for wpm in [8.0, 15.0, 25.0, 40.0] {
            let text = "CQ CQ DE W1AW K"
            let tl = timeline(text, wpm: wpm)
            guard let fit = decoder.fit(tl) else { return XCTFail("no fit at \(wpm) WPM") }
            XCTAssertTrue(fit.isRhythmic)
            XCTAssertEqual(fit.wpm, wpm, accuracy: wpm * 0.05)
            XCTAssertEqual(decoder.decode(tl[...], fit: fit), text, "at \(wpm) WPM")
        }
    }

    func testJitteredTimelineDecodes() {
        let decoder = TimelineDecoder(sampleRate: sampleRate)
        let text = "UR RST 599 NAME BOB QTH BOSTON"
        let tl = timeline(text, wpm: 20, jitter: 0.25, seed: 7)
        guard let fit = decoder.fit(tl) else { return XCTFail("no fit") }
        XCTAssertTrue(fit.isRhythmic)
        XCTAssertEqual(decoder.decode(tl[...], fit: fit), text)
    }

    func testFarnsworthGapsFitAsCharacterGaps() {
        let decoder = TimelineDecoder(sampleRate: sampleRate)
        let text = "CQ CQ DE W1AW"
        let tl = timeline(text, wpm: 18, farnsworthWPM: 6)
        guard let fit = decoder.fit(tl) else { return XCTFail("no fit") }
        XCTAssertGreaterThan(fit.charGapDits, 6, "stretched character gaps are learned, not read as words")
        XCTAssertEqual(decoder.decode(tl[...], fit: fit), text)
    }

    func testSingleClusterFallsBackOnPrior() {
        let decoder = TimelineDecoder(sampleRate: sampleRate)
        let dit = MorseCodec.ditDuration(forWPM: 20) * sampleRate
        let tl = timeline("EEE", wpm: 20)
        XCTAssertNil(decoder.fit(tl), "all dits: nothing to fit without a prior")
        guard let fit = decoder.fit(tl, priorDitSamples: dit) else { return XCTFail("prior should rescue the fit") }
        XCTAssertFalse(fit.isRhythmic)
        XCTAssertEqual(decoder.decode(tl[...], fit: fit), "EEE")
    }

    func testProsignsExpand() {
        let decoder = TimelineDecoder(sampleRate: sampleRate)
        var tl = timeline("73", wpm: 20)
        // Append <SK> (...-.-) as one character after a character gap.
        let dit = MorseCodec.ditDuration(forWPM: 20) * sampleRate
        var t = tl.last!.end + 3 * dit
        for element in [MorseElement.dit, .dit, .dit, .dah, .dit, .dah] {
            let length = element == .dit ? dit : 3 * dit
            tl.append(KeyingElement(start: t, end: t + length, snr: 50, frequency: 700))
            t += length + dit
        }
        guard let fit = decoder.fit(tl) else { return XCTFail("no fit") }
        XCTAssertEqual(decoder.decode(tl[...], fit: fit), "73<SK>")
    }

    // MARK: - RevisingCWDecoder on audio

    /// Replays the event stream the way a client would and returns the
    /// text it ends up holding, plus the provisional text as first seen.
    private final class EventReplay {
        var segments: [Int: String] = [:]
        var provisional: [Int: String] = [:]
        var finalized: Set<Int> = []
        var order: [Int] = []
        var revisions = 0

        func apply(_ event: CWTextEvent) {
            switch event {
            case .character(let c, let id):
                if segments[id] == nil { order.append(id); segments[id] = ""; provisional[id] = "" }
                segments[id]!.append(c)
                provisional[id]!.append(c)
                XCTAssertFalse(finalized.contains(id), "no characters after finalize")
            case .revise(let id, let text):
                XCTAssertNotNil(segments[id])
                XCTAssertFalse(finalized.contains(id), "no revision after finalize")
                segments[id] = text
                revisions += 1
            case .finalize(let id):
                finalized.insert(id)
            }
        }

        var text: String {
            order.map { segments[$0]!.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        }
        var provisionalText: String {
            order.map { provisional[$0]!.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        }
    }

    private func roundTrip(_ text: String, base: CWStreamingDecoder, wpm: Double = 20) -> (final: String, provisional: String, replay: EventReplay) {
        let config = CWConfiguration.standard.withWPM(wpm)
        var modulator = CWModulator(configuration: config)
        let samples = modulator.modulateTextWithEnvelope(text, preambleMs: 300, postambleMs: 500)
        let decoder = RevisingCWDecoder(base: base, sampleRate: config.sampleRate)
        let replay = EventReplay()
        decoder.onTextEvent = { replay.apply($0) }
        // App-sized buffers, so the finalize-on-silence path is exercised.
        var i = 0
        while i < samples.count {
            let end = min(i + 4096, samples.count)
            decoder.process(samples: Array(samples[i..<end]))
            i = end
        }
        decoder.flushPending()
        for id in replay.order {
            XCTAssertTrue(replay.finalized.contains(id), "every segment is finalized at flush")
        }
        return (replay.text, replay.provisionalText, replay)
    }

    func testRevisingWrapperRoundTripsEachBackend() {
        let text = "CQ CQ DE W1AW K"
        let config = CWConfiguration.standard.withWPM(20)
        let bases: [(String, CWStreamingDecoder)] = [
            ("classic", CWDemodulator(configuration: config)),
            ("bayesian", BayesianCWDecoder(configuration: config)),
            ("dual", DualCWDecoder(configuration: config)),
        ]
        for (name, base) in bases {
            let result = roundTrip(text, base: base)
            XCTAssertEqual(result.final, text, "\(name) final")
            XCTAssertEqual(result.provisional, text, "\(name) provisional")
        }
    }

    func testMultipleBurstsBecomeSeparateSegments() {
        let config = CWConfiguration.standard.withWPM(25)
        let base = DualCWDecoder(configuration: config)
        // Two transmissions separated by two seconds of silence.
        var modulator = CWModulator(configuration: config)
        let first = modulator.modulateTextWithEnvelope("CQ DE W1AW", preambleMs: 300, postambleMs: 2000)
        let second = modulator.modulateTextWithEnvelope("W1AW DE K1ABC", preambleMs: 0, postambleMs: 500)
        let decoder = RevisingCWDecoder(base: base, sampleRate: config.sampleRate)
        let replay = EventReplay()
        decoder.onTextEvent = { replay.apply($0) }
        let samples = first + second
        var i = 0
        while i < samples.count {
            let end = min(i + 4096, samples.count)
            decoder.process(samples: Array(samples[i..<end]))
            i = end
        }
        decoder.flushPending()
        XCTAssertEqual(replay.order.count, 2, "two bursts, two segments: \(replay.segments)")
        XCTAssertEqual(replay.text, "CQ DE W1AW W1AW DE K1ABC")
    }

    func testMarkBoundaryClosesTheSegment() {
        let config = CWConfiguration.standard.withWPM(20)
        let base = CWDemodulator(configuration: config)
        var modulator = CWModulator(configuration: config)
        // Long enough to clear emission probation (12 elements sustained
        // over 6) before the boundary; a bare "CQ CQ" is held until more
        // keying or the idle flush, by design.
        let samples = modulator.modulateTextWithEnvelope("CQ CQ DE W1AW", preambleMs: 300, postambleMs: 300)
        let decoder = RevisingCWDecoder(base: base, sampleRate: config.sampleRate)
        let replay = EventReplay()
        decoder.onTextEvent = { replay.apply($0) }
        decoder.process(samples: samples)
        decoder.markBoundary()
        let firstCount = replay.order.count
        decoder.process(samples: samples)
        decoder.flushPending()
        XCTAssertEqual(firstCount, 1)
        XCTAssertEqual(replay.order.count, 2, "copy after the boundary starts a new segment")
        XCTAssertEqual(replay.text, "CQ CQ DE W1AW CQ CQ DE W1AW")
    }
}
