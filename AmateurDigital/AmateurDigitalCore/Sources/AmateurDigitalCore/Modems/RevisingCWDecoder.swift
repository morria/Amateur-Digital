//
//  RevisingCWDecoder.swift
//  AmateurDigitalCore
//
//  Provisional-then-revised CW output. Wraps any streaming decoder: its
//  characters go out immediately as provisional copy, while the keying
//  timeline behind them is retained. At word gaps, burst boundaries and
//  silences the retained timeline is re-decoded as a whole (one dit
//  length, one set of gap clusters, one frequency fitted to the entire
//  window — see TimelineDecoder) and any difference is issued as a
//  revision. Text older than a bounded horizon is finalized and never
//  touched again.
//
//  Output is organised in *segments*: runs of keying separated by a gap
//  of several dits, or by the caller marking a boundary. A revision
//  always replaces a whole segment's text, so a client keeps one string
//  per segment and never has to splice.
//

import Foundation

/// Text output of a revising decoder.
public enum CWTextEvent: Equatable {
    /// Provisional character appended to segment `segmentID` (a new id
    /// starts a new segment).
    case character(Character, segmentID: Int)
    /// The whole text of segment `segmentID` is now `text`.
    case revise(segmentID: Int, text: String)
    /// Segment `segmentID` will not change again.
    case finalize(segmentID: Int)
}

public final class RevisingCWDecoder {

    // MARK: - Configuration

    /// Set false to pass the streaming decoder through unrevised (the
    /// segment/finalize protocol still applies).
    public var revisionEnabled = true
    /// Silence after a segment's last copy before it is finalized.
    public var finalizeAfterSeconds = 6.0
    /// Closed segments further back than this are finalized regardless.
    public var revisableSegments = 2
    /// A gap this many dits long starts a new segment.
    public var burstGapDits = 8.0
    /// Elements retained for fitting.
    public var windowElements = 400
    /// A segment shorter than this is never revised.
    public var minRevisionElements = 6
    /// A revision that differs from the provisional text by more than
    /// this fraction of its length is distrusted (misalignment guard).
    public var maxRevisionDistance = 0.4
    /// The whole-window decoder and its tunables.
    public var timelineDecoder: TimelineDecoder

    // MARK: - Output

    public var onTextEvent: ((CWTextEvent) -> Void)?
    public var onSignalDetected: ((Bool, Double) -> Void)?

    public let base: CWStreamingDecoder

    // MARK: - State

    private struct Segment {
        let id: Int
        /// Absolute index of the first timeline element.
        var startIndex: Int
        /// Absolute index one past the last element; nil while open.
        var endIndex: Int?
        /// Characters as first emitted.
        var provisional: [Character] = []
        /// Text the listener currently holds.
        var text: String = ""
        /// Sample clock of the last provisional character.
        var coveredThrough: Int = 0
        var finalized = false
    }

    private var timeline: [KeyingElement] = []
    /// Absolute index of `timeline[0]`.
    private var timelineBase = 0
    /// Elements before this absolute index are dead: the signal was lost
    /// and nothing emitted claimed them.
    private var cutIndex = 0
    private var cutPending = false
    private var lastElement: KeyingElement?
    /// Absolute index of an element that began a new burst, not yet
    /// claimed by a segment.
    private var pendingBurstStart: Int?

    private var segments: [Segment] = []
    private var nextSegmentID = 0
    private var lastFit: TimelineDecoder.Fit?

    private var absoluteCount: Int { timelineBase + timeline.count }

    // MARK: - Init

    public init(base: CWStreamingDecoder, sampleRate: Double) {
        self.base = base
        self.timelineDecoder = TimelineDecoder(sampleRate: sampleRate)
        base.onKeyingElement = { [weak self] element in self?.record(element) }
        base.onCharacterEmitted = { [weak self] timed in self?.ingest(timed) }
        base.onSignalChanged = { [weak self] detected, frequency in
            guard let self else { return }
            if !detected { self.cutPending = true }
            self.onSignalDetected?(detected, frequency)
        }
    }

    // MARK: - Pass-through status

    public var estimatedWPM: Double { base.estimatedWPM }
    public var signalStrength: Float { base.signalStrength }
    public var toneFrequency: Double { base.toneFrequency }
    public var signalDetected: Bool { base.signalDetected }
    /// Speed and tone as fitted to the whole window, when a fit exists.
    public var fittedWPM: Double? { lastFit?.wpm }
    public var fittedFrequency: Double? { lastFit?.frequency }

    /// Keying the gate accepted since the last character was emitted —
    /// what the operator hears but hasn't been shown, because the
    /// streaming decoder is still holding it (emission probation) or
    /// threw it away (junk gate). Lets a client say "hearing keying, not
    /// clean CW yet" instead of nothing.
    public private(set) var elementsSinceLastCharacter = 0
    /// Sample clock at the end of the most recent element, if any.
    public private(set) var lastElementSample: Int?

    // MARK: - Processing

    public func process(samples: [Float]) {
        base.process(samples: samples)
        if cutPending {
            // Deferred past the base's callbacks: copy released by the
            // signal-lost flush still needs the elements before the cut.
            cutPending = false
            if segments.last?.endIndex != nil || segments.isEmpty {
                cutIndex = absoluteCount
            }
        }
        finalizeDue()
    }

    /// The caller considers copy so far a unit of its own (it committed
    /// a message): close the current segment now so no later revision
    /// straddles the boundary.
    public func markBoundary() {
        guard let i = openSegmentIndex else { return }
        closeSegment(at: i, endIndex: absoluteCount)
        revise(at: i)
    }

    /// Release held copy and settle everything: end of stream, or the
    /// app stopped listening / started transmitting. The open segment
    /// is decoded through its last element rather than its last emitted
    /// character: a character the streaming decoder was still waiting to
    /// flush (its gap never crossed the threshold) is on the timeline
    /// and would otherwise be lost. Elements past a burst gap that no
    /// character claimed are left out — they were never copy.
    public func flushPending() {
        base.flushPending()
        if let i = openSegmentIndex {
            closeSegment(at: i, endIndex: pendingBurstStart ?? absoluteCount)
            // Coverage moves to now, so the settle pass below (and any
            // later fit) keeps that last character.
            segments[i].coveredThrough = base.sampleClock
        }
        for i in segments.indices where !segments[i].finalized {
            revise(at: i)
            finalize(at: i)
        }
        pruneSegments()
    }

    public func resynchronize() {
        flushPending()
        base.resynchronize()
        cutIndex = absoluteCount
        lastElement = nil
        pendingBurstStart = nil
    }

    public func reset() {
        base.reset()
        timeline.removeAll()
        timelineBase = 0
        cutIndex = 0
        cutPending = false
        lastElement = nil
        pendingBurstStart = nil
        segments.removeAll()
        lastFit = nil
        elementsSinceLastCharacter = 0
        lastElementSample = nil
    }

    // MARK: - Timeline

    private var ditEstimateSamples: Double {
        if let fit = lastFit { return fit.ditSamples }
        let wpm = max(base.estimatedWPM, 5)
        return MorseCodec.ditDuration(forWPM: wpm) * timelineDecoder.sampleRate
    }

    private func record(_ element: KeyingElement) {
        let index = absoluteCount
        if let last = lastElement {
            if element.start - last.end >= burstGapDits * ditEstimateSamples {
                pendingBurstStart = index
            }
        } else {
            pendingBurstStart = index
        }
        lastElement = element
        elementsSinceLastCharacter += 1
        lastElementSample = Int(element.end)
        timeline.append(element)
        trimTimeline()
    }

    private func trimTimeline() {
        let keep = windowElements + 200
        guard timeline.count > keep else { return }
        // Never drop elements an unfinalized segment still needs.
        let needed = segments.filter { !$0.finalized }.map(\.startIndex).min() ?? absoluteCount
        let dropTo = min(needed, absoluteCount - windowElements)
        let drop = dropTo - timelineBase
        guard drop > 0 else { return }
        timeline.removeFirst(drop)
        timelineBase += drop
    }

    private func elements(from start: Int, to end: Int, endingBy sample: Int) -> ArraySlice<KeyingElement> {
        let lo = max(start, timelineBase) - timelineBase
        let hi = min(end, absoluteCount) - timelineBase
        guard lo < hi else { return [] }
        var slice = timeline[lo..<hi]
        while let last = slice.last, last.end > Double(sample) { slice.removeLast() }
        return slice
    }

    // MARK: - Characters

    private var openSegmentIndex: Int? {
        guard let last = segments.indices.last, segments[last].endIndex == nil else { return nil }
        return last
    }

    private func ingest(_ timed: TimedCharacter) {
        elementsSinceLastCharacter = 0
        // A burst boundary the copy has moved past splits the segment —
        // unless this is the first copy of a new segment, in which case
        // the segment simply starts there (or earlier, to take in
        // elements whose characters were held in probation).
        if let burst = pendingBurstStart,
           burst >= timelineBase, burst < absoluteCount,
           timeline[burst - timelineBase].start < Double(timed.sample) {
            pendingBurstStart = nil
            if let i = openSegmentIndex, !segments[i].provisional.isEmpty {
                closeSegment(at: i, endIndex: burst)
                revise(at: i)
                openSegment(startIndex: burst)
            }
        }

        if openSegmentIndex == nil {
            if timed.character == " " { return }
            let previousEnd = segments.last?.endIndex ?? 0
            openSegment(startIndex: max(previousEnd, cutIndex))
        }
        guard let i = openSegmentIndex else { return }

        if timed.character == " " {
            guard !segments[i].provisional.isEmpty, segments[i].provisional.last != " " else { return }
            // Word gap: the copy before it is complete — revise it now.
            segments[i].coveredThrough = timed.sample
            revise(at: i, through: timed.sample)
        }
        segments[i].provisional.append(timed.character)
        segments[i].text.append(timed.character)
        segments[i].coveredThrough = timed.sample
        onTextEvent?(.character(timed.character, segmentID: segments[i].id))
    }

    private func openSegment(startIndex: Int) {
        segments.append(Segment(id: nextSegmentID, startIndex: startIndex))
        nextSegmentID += 1
        pruneSegments()
    }

    private func closeSegment(at i: Int, endIndex: Int) {
        guard segments[i].endIndex == nil else { return }
        segments[i].endIndex = max(endIndex, segments[i].startIndex)
        while segments[i].text.last == " " { segments[i].text.removeLast() }
    }

    // MARK: - Revision

    private func revise(at i: Int, through sample: Int? = nil) {
        guard revisionEnabled, !segments[i].finalized else { return }
        let seg = segments[i]
        guard !seg.provisional.isEmpty else { return }
        let through = sample ?? seg.coveredThrough
        let run = elements(from: seg.startIndex, to: seg.endIndex ?? absoluteCount, endingBy: through)
        guard run.count >= minRevisionElements else { return }

        // Fit on as much live history as the ring holds, junk excluded.
        let fitStart = max(cutIndex, run.endIndex + timelineBase - windowElements)
        let window = Array(elements(from: fitStart, to: run.endIndex + timelineBase, endingBy: through))
        guard let fit = timelineDecoder.fit(window, priorDitSamples: ditEstimateSamples),
              fit.isRhythmic else { return }
        lastFit = fit

        let revised = timelineDecoder.decode(run, fit: fit)
        guard !revised.isEmpty else { return }

        let current = segments[i].text.trimmingCharacters(in: .whitespaces)
        guard revised != current else { return }
        let distance = Self.levenshtein(Array(revised), Array(current))
        guard Double(distance) <= maxRevisionDistance * Double(max(revised.count, current.count)) else { return }

        segments[i].text = revised
        onTextEvent?(.revise(segmentID: seg.id, text: revised))
    }

    private func finalize(at i: Int) {
        guard !segments[i].finalized else { return }
        segments[i].finalized = true
        onTextEvent?(.finalize(segmentID: segments[i].id))
    }

    private func finalizeDue() {
        let now = base.sampleClock
        let horizon = Int(finalizeAfterSeconds * timelineDecoder.sampleRate)
        var changed = false
        for i in segments.indices where !segments[i].finalized {
            let seg = segments[i]
            if seg.endIndex == nil {
                // Open segment gone quiet: settle it.
                guard !seg.provisional.isEmpty, now - seg.coveredThrough > horizon else { continue }
                closeSegment(at: i, endIndex: absoluteCount)
                revise(at: i)
                finalize(at: i)
                changed = true
            } else {
                let behind = segments.count - 1 - i
                if behind >= revisableSegments || now - seg.coveredThrough > horizon {
                    revise(at: i)
                    finalize(at: i)
                    changed = true
                }
            }
        }
        if changed { pruneSegments() }
    }

    private func pruneSegments() {
        // Keep the last few finalized segments only for element bookkeeping.
        while segments.count > revisableSegments + 4, segments.first?.finalized == true {
            segments.removeFirst()
        }
    }

    static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }
}
