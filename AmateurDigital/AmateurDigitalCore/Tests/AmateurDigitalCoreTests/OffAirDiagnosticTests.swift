import XCTest
@testable import AmateurDigitalCore

/// Temporary field diagnostic: what does the gate hear, and why does
/// probation hold it, on a real off-air recording.
final class OffAirDiagnosticTests: XCTestCase {
    private func readWAV(_ path: String) -> [Float] {
        guard let data = FileManager.default.contents(atPath: path), data.count > 44 else { return [] }
        let body = data.subdata(in: 44..<data.count)
        return body.withUnsafeBytes { raw -> [Float] in
            let int16 = raw.bindMemory(to: Int16.self)
            return int16.map { Float(Int16(littleEndian: $0)) / 32768 }
        }
    }

    func testDump() {
        let path = ProcessInfo.processInfo.environment["OFFAIR"] ?? ""
        let seconds = Double(ProcessInfo.processInfo.environment["SECONDS"] ?? "60") ?? 60
        guard !path.isEmpty else { return }
        let all = readWAV(path)
        let skip = Double(ProcessInfo.processInfo.environment["SKIP"] ?? "0") ?? 0
        let samples = Array(all.dropFirst(Int(skip * 48000)).prefix(Int(seconds * 48000)))
        print("samples \(samples.count) peak \(samples.map { abs($0) }.max() ?? 0) rms \(sqrt(samples.map { $0 * $0 }.reduce(0, +) / Float(max(samples.count, 1))))")

        let tone = Double(ProcessInfo.processInfo.environment["TONE"] ?? "700") ?? 700
        let config = CWConfiguration(toneFrequency: tone, wpm: 20, sampleRate: 48000)
        let demod = CWDemodulator(configuration: config)
        demod.probationDebug = ProcessInfo.processInfo.environment["PDEBUG"] == "1"
        if let m = Double(ProcessInfo.processInfo.environment["MINWPM"] ?? "") { demod.minWPM = m }
        if let t = Double(ProcessInfo.processInfo.environment["TAIL"] ?? "") { demod.tailOffFraction = t }
        let rev = RevisingCWDecoder(base: demod, sampleRate: 48000)
        var elements: [KeyingElement] = []
        let orig = demod.onKeyingElement
        demod.onKeyingElement = { e in elements.append(e); orig?(e) }
        var text = ""
        rev.onTextEvent = { if case .character(let c, _) = $0 { text.append(c) } }
        var signalChanges: [(Int, Bool)] = []
        demod.onSignalChanged = { d, _ in signalChanges.append((demod.sampleClock / 48000, d)) }

        var i = 0
        while i < samples.count { let end = min(i + 4096, samples.count); rev.process(samples: Array(samples[i..<end])); i = end }
        rev.flushPending()

        print("TEXT: «\(text)»")
        print("signal changes (sec, detected): \(signalChanges.prefix(20))")
        print("elements: \(elements.count)  estWPM=\(demod.estimatedWPM) tone=\(demod.toneFrequency)")
        let decoder = TimelineDecoder(sampleRate: 48000)
        var start = 0
        while start < elements.count {
            let win = Array(elements[start..<min(start + 40, elements.count)])
            if let fit = decoder.fit(win) {
                let durs = win.map { String(format: "%.0f", $0.duration / 48) }.joined(separator: ",")
                print(String(format: "win@%.1fs n=%d dit=%.0fms dah=%.0fms ratio=%.2f cvDit=%.2f cvDah=%.2f gaps c=%.1f w=%.1f wpm=%.1f rhythmic=%@ snrMed=%.0f", win[0].start / 48000, win.count, fit.ditSamples / 48, fit.dahSamples / 48, fit.dahDitRatio, fit.ditCV, fit.dahCV, fit.charGapDits, fit.wordGapDits, fit.wpm, fit.isRhythmic ? "YES" : "no", TimelineDecoder.median(win.map(\.snr))))
                print("   durations(ms): \(durs)")
                print("   decode: \(decoder.decode(win[...], fit: fit))")
            } else {
                print("win@\(start): no fit")
            }
            start += 40
        }
    }
}

extension OffAirDiagnosticTests {
    /// Ground truth independent of the gate: Goertzel power at the tone
    /// in 10 ms blocks, printed as an on/off strip with a fixed threshold.
    func testEnvelope() {
        let path = ProcessInfo.processInfo.environment["OFFAIR"] ?? ""
        guard !path.isEmpty else { return }
        let from = Double(ProcessInfo.processInfo.environment["FROM"] ?? "17") ?? 17
        let to = Double(ProcessInfo.processInfo.environment["TO"] ?? "30") ?? 30
        let hz = Double(ProcessInfo.processInfo.environment["TONE"] ?? "720") ?? 720
        let all = readWAV(path)
        let block = 480
        var powers: [Float] = []
        var i = Int(from * 48000)
        while i + block <= min(all.count, Int(to * 48000)) {
            var g = GoertzelFilter(frequency: hz, sampleRate: 48000, blockSize: block)
            powers.append(g.processBlock(Array(all[i..<i + block])))
            i += block
        }
        let sorted = powers.sorted()
        let p90 = sorted[Int(Double(sorted.count) * 0.9)]
        let p10 = sorted[Int(Double(sorted.count) * 0.1)]
        print(String(format: "envelope %.0f-%.0fs at %.0f Hz: p10=%.3g p90=%.3g ratio=%.0f", from, to, hz, p10, p90, p90 / max(p10, 1e-9)))
        let threshold = p90 * 0.25
        var line = ""
        for (k, p) in powers.enumerated() {
            if k % 100 == 0 { line += String(format: "\n%5.1fs ", from + Double(k) / 100) }
            line += p > threshold ? "#" : "."
        }
        print(line)
        // Run lengths of on/off in ms
        var runs: [(Bool, Int)] = []
        for p in powers {
            let on = p > threshold
            if let last = runs.last, last.0 == on { runs[runs.count - 1].1 += 10 } else { runs.append((on, 10)) }
        }
        print("runs(ms): " + runs.prefix(120).map { ($0.0 ? "T" : "g") + "\($0.1)" }.joined(separator: " "))
    }

    func testElementsInRange() {
        let path = ProcessInfo.processInfo.environment["OFFAIR"] ?? ""
        guard !path.isEmpty else { return }
        let from = Double(ProcessInfo.processInfo.environment["FROM"] ?? "17") ?? 17
        let to = Double(ProcessInfo.processInfo.environment["TO"] ?? "30") ?? 30
        let all = readWAV(path)
        let samples = Array(all.prefix(Int(to * 48000)))
        let config = CWConfiguration(toneFrequency: 700, wpm: 20, sampleRate: 48000)
        let demod = CWDemodulator(configuration: config)
        if let t = Double(ProcessInfo.processInfo.environment["TAIL"] ?? "") { demod.tailOffFraction = t }
        var elements: [KeyingElement] = []
        demod.onKeyingElement = { elements.append($0) }
        var i = 0
        while i < samples.count { let end = min(i + 4096, samples.count); demod.process(samples: Array(samples[i..<end])); i = end }
        var out = ""
        for (k, e) in elements.enumerated() where e.start / 48000 >= from {
            let gap = k + 1 < elements.count ? (elements[k + 1].start - e.end) / 48 : 0
            out += String(format: "%.2fs T%.0f g%.0f snr%.0f | ", e.start / 48000, e.duration / 48, gap, e.snr)
        }
        print("gate elements: " + out)
    }
}

extension OffAirDiagnosticTests {
    /// Decay shape at 2.5 ms resolution, as a dB ladder relative to the
    /// loudest quarter-block in the range.
    func testFineEnvelope() {
        let path = ProcessInfo.processInfo.environment["OFFAIR"] ?? ""
        guard !path.isEmpty else { return }
        let from = Double(ProcessInfo.processInfo.environment["FROM"] ?? "18.2") ?? 18.2
        let to = Double(ProcessInfo.processInfo.environment["TO"] ?? "19.2") ?? 19.2
        let hz = Double(ProcessInfo.processInfo.environment["TONE"] ?? "720") ?? 720
        let all = readWAV(path)
        let block = 120
        var powers: [Float] = []
        var i = Int(from * 48000)
        while i + block <= min(all.count, Int(to * 48000)) {
            var g = GoertzelFilter(frequency: hz, sampleRate: 48000, blockSize: block)
            powers.append(g.processBlock(Array(all[i..<i + block])))
            i += block
        }
        let peak = powers.max() ?? 1
        var line = ""
        for (k, p) in powers.enumerated() {
            if k % 80 == 0 { line += String(format: "\n%6.2fs ", from + Double(k) * 0.0025) }
            let db = 10 * log10(Double(max(p, 1e-12) / peak))
            line += db > -3 ? "#" : db > -6 ? "+" : db > -12 ? "-" : db > -20 ? ":" : "."
        }
        print("fine envelope (# >-3dB, + >-6, - >-12, : >-20, . below), 2.5 ms per char:" + line)
    }
}

extension OffAirDiagnosticTests {
    /// Tone power on/off contrast per 10 s chunk: p90 / p10 of 10 ms
    /// Goertzel blocks at the tone. Keyed CW shows a large ratio (tone
    /// on vs off); pure noise shows a small one. In dB.
    func testSNRProfile() {
        let path = ProcessInfo.processInfo.environment["OFFAIR"] ?? ""
        guard !path.isEmpty else { return }
        let hz = Double(ProcessInfo.processInfo.environment["TONE"] ?? "700") ?? 700
        let all = readWAV(path)
        let block = 480
        var line = "SNR profile (dB, per 10 s) of \((path as NSString).lastPathComponent) at \(Int(hz)) Hz:"
        var chunkStart = 0
        while chunkStart + 48000 * 10 <= all.count {
            var powers: [Float] = []
            var i = chunkStart
            while i + block <= chunkStart + 48000 * 10 {
                var g = GoertzelFilter(frequency: hz, sampleRate: 48000, blockSize: block)
                powers.append(g.processBlock(Array(all[i..<i + block])))
                i += block
            }
            let sorted = powers.sorted()
            let p90 = sorted[Int(Double(sorted.count) * 0.9)]
            let p10 = sorted[Int(Double(sorted.count) * 0.1)]
            let db = 10 * log10(Double(p90) / Double(max(p10, 1e-9)))
            line += String(format: " %ds:%.0f", chunkStart / 48000, db)
            chunkStart += 48000 * 10
        }
        print(line)
    }
}

extension OffAirDiagnosticTests {
    /// Which frequency carries keying? Sweep 400–1000 Hz in 10 Hz steps
    /// over the range and rank by tone on/off contrast (p90/p10), not by
    /// power — a receiver's filter noise hump has power, not contrast.
    func testContrastSweep() {
        let path = ProcessInfo.processInfo.environment["OFFAIR"] ?? ""
        guard !path.isEmpty else { return }
        let from = Double(ProcessInfo.processInfo.environment["FROM"] ?? "56") ?? 56
        let to = Double(ProcessInfo.processInfo.environment["TO"] ?? "66") ?? 66
        let all = readWAV(path)
        let slice = Array(all[Int(from * 48000)..<min(all.count, Int(to * 48000))])
        let block = 480
        var results: [(hz: Int, db: Double, p90: Float)] = []
        for hz in stride(from: 400, through: 1000, by: 10) {
            var powers: [Float] = []
            var i = 0
            while i + block <= slice.count {
                var g = GoertzelFilter(frequency: Double(hz), sampleRate: 48000, blockSize: block)
                powers.append(g.processBlock(Array(slice[i..<i + block])))
                i += block
            }
            let sorted = powers.sorted()
            let p90 = sorted[Int(Double(sorted.count) * 0.9)]
            let p10 = sorted[Int(Double(sorted.count) * 0.1)]
            results.append((hz, 10 * log10(Double(p90) / Double(max(p10, 1e-9))), p90))
        }
        let byContrast = results.sorted { $0.db > $1.db }.prefix(8)
        let byPower = results.sorted { $0.p90 > $1.p90 }.prefix(5)
        print("contrast sweep \(Int(from))-\(Int(to))s: " + byContrast.map { "\($0.hz)Hz:\(String(format: "%.0f", $0.db))dB" }.joined(separator: " "))
        print("power top: " + byPower.map { "\($0.hz)Hz" }.joined(separator: " "))
    }
}
