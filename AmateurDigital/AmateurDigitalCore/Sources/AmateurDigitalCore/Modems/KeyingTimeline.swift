//
//  KeyingTimeline.swift
//  AmateurDigitalCore
//
//  The raw material a revising decoder works from: every keyed element
//  the tone gate saw, with sample-accurate edges, kept after the greedy
//  decoder has already turned it into a character and moved on.
//

import Foundation

/// One keyed tone element as the gate measured it. Times are in the
/// decoder's block sample clock (`CWStreamingDecoder.sampleClock`), so
/// they can be compared with the timestamps on emitted characters.
public struct KeyingElement: Equatable {
    /// Fractional sample index where the tone started (quarter-block
    /// edge refinement applied).
    public var start: Double
    /// Fractional sample index where the tone ended.
    public var end: Double
    /// Signal-to-noise power ratio tracked at the time the element ended.
    public var snr: Double
    /// AFC-tracked tone frequency in Hz when the element ended.
    public var frequency: Double

    public init(start: Double, end: Double, snr: Double, frequency: Double) {
        self.start = start
        self.end = end
        self.snr = snr
        self.frequency = frequency
    }

    public var duration: Double { end - start }
}

/// A character produced by a streaming decoder, stamped with the sample
/// clock at the moment the decoder committed to it.
public struct TimedCharacter: Equatable {
    public var character: Character
    public var frequency: Double
    public var sample: Int

    public init(character: Character, frequency: Double, sample: Int) {
        self.character = character
        self.frequency = frequency
        self.sample = sample
    }
}

/// Uniform surface over the three CW decoders that a revising layer can
/// sit on top of: the character stream it already produces, plus the
/// keying timeline and a sample clock to align the two.
public protocol CWStreamingDecoder: AnyObject {
    func process(samples: [Float])
    /// Release copy still held (probation, merge window) — end of stream
    /// or channel closing.
    func flushPending()
    func resynchronize()
    func reset()

    var estimatedWPM: Double { get }
    var signalStrength: Float { get }
    var toneFrequency: Double { get }
    var signalDetected: Bool { get }
    /// Samples that have passed through the block pipeline so far.
    var sampleClock: Int { get }
    /// Block size in samples (the timing quantum).
    var blockSize: Int { get }

    /// Every character the decoder emits, in order, with its timestamp.
    var onCharacterEmitted: ((TimedCharacter) -> Void)? { get set }
    /// Signal detected / lost.
    var onSignalChanged: ((Bool, Double) -> Void)? { get set }
    /// Every keyed element the gate accepted, fired when the tone ends.
    var onKeyingElement: ((KeyingElement) -> Void)? { get set }
}
