import AVFoundation
import Foundation

/// Was beim Normalisieren passieren würde – aus der vorhandenen Lautheitsmessung berechnet.
struct NormalizePlan {
    /// Verstärkung in dB (negativ = leiser).
    let gain: Double
    /// True Peak nach der Verstärkung, ohne Limiter (dBTP).
    let predictedPeak: Double
    /// Obergrenze, auf die der Limiter begrenzt (dBTP), etwas unter dem True-Peak-Limit.
    let ceiling: Double
    var needsLimiter: Bool { predictedPeak > ceiling }

    /// Abstand des Limiters zum True-Peak-Limit. AAC erzeugt beim Kodieren eigene Überschwinger,
    /// deshalb mehr Reserve als bei unkomprimiertem PCM.
    static func margin(lossy: Bool) -> Double { lossy ? 0.8 : 0.5 }

    static func make(analysis a: LoudnessAnalysis, target: Double, truePeakLimit: Double, lossy: Bool) -> NormalizePlan? {
        guard a.integrated > -70 else { return nil }   // Stille / kein messbarer Ton
        let g = target - a.integrated
        return NormalizePlan(gain: g, predictedPeak: a.truePeak + g, ceiling: truePeakLimit - margin(lossy: lossy))
    }
}

enum NormalizeError: LocalizedError {
    case noAudio, sameFile, cannotWrite(String)
    var errorDescription: String? {
        switch self {
        case .noAudio: return "Das Video hat keine Audiospur."
        case .sameFile: return "Die Originaldatei kann nicht überschrieben werden – bitte einen anderen Namen wählen."
        case .cannotWrite(let s): return "Export nicht möglich: \(s)"
        }
    }
}

/// Schreibt eine Kopie des Videos mit normalisiertem Ton.
/// Video (und Bild-Metadaten) werden 1:1 kopiert, ohne Neukodierung; nur der Ton wird verstärkt/abgesenkt
/// und bei Bedarf durch einen True-Peak-Limiter begrenzt.
enum Normalizer {
    static func fileType(for url: URL) -> AVFileType {
        switch url.pathExtension.lowercased() {
        case "mp4": return .mp4
        case "m4v": return .m4v
        default: return .mov
        }
    }

    /// Wird der Ton beim Export verlustbehaftet (AAC) kodiert? PCM bleibt PCM, wenn der Container das kann.
    static func isLossy(source: URL, destExtension: String) async -> Bool {
        let asset = AVURLAsset(url: source)
        guard let t = try? await asset.loadTracks(withMediaType: .audio).first,
              let fd = try? await t.load(.formatDescriptions).first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { return true }
        return !(asbd.mFormatID == kAudioFormatLinearPCM && destExtension.lowercased() == "mov")
    }

    /// Bestimmt die Verstärkung so, dass der Ton *nach* dem Limiter auf dem Ziel liegt.
    /// Ohne Limiter ist das einfach Ziel − gemessen; mit Limiter wird simuliert und nachgeregelt
    /// (der Limiter nimmt Lautheit weg, je stärker er arbeitet).
    static func solveGain(source: URL, plan: NormalizePlan, target: Double) async throws -> Double {
        guard plan.needsLimiter else { return plan.gain }
        var g = plan.gain
        for _ in 0..<6 {
            try Task.checkCancellation()
            guard let i = try await simulate(source: source, gainDB: g, ceilingDB: plan.ceiling) else { break }
            let diff = target - i
            if abs(diff) < 0.05 { break }
            g += diff
            if g > plan.gain + 30 { break }   // nicht erreichbar – Sicherheitsgrenze
        }
        return g
    }

    /// Integrated-Lautheit (LUFS) des Tons nach Verstärkung + Limiter, ohne etwas zu schreiben.
    static func simulate(source: URL, gainDB: Double, ceilingDB: Double) async throws -> Double? {
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let first = tracks.first else { return nil }
        var ch = 2
        if let desc = try await first.load(.formatDescriptions).first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
            ch = asbd.pointee.mChannelsPerFrame == 1 ? 1 : 2
        }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: ch,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        let proc = AudioGainProcessor(channels: ch, sampleRate: 48000, gainDB: gainDB, limiter: true, ceilingDB: ceilingDB)
        let meter = IntegratedMeter(channels: ch)
        while let sb = out.copyNextSampleBuffer() {
            try Task.checkCancellation()
            meter.add(proc.processSamples(sb))
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
        meter.add(proc.flushSamples())
        return meter.integrated
    }

    static func export(source: URL, dest: URL, gainDB: Double, limiter: Bool, ceilingDB: Double,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        if source.standardizedFileURL.resolvingSymlinksInPath() == dest.standardizedFileURL.resolvingSymlinksInPath() {
            throw NormalizeError.sameFile
        }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !audioTracks.isEmpty else { throw NormalizeError.noAudio }

        let fileType = fileType(for: dest)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)   // Überschreiben hat der Sicherungsdialog bestätigt
        }
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: dest, fileType: fileType)
        writer.metadata = (try? await asset.load(.metadata)) ?? []
        writer.shouldOptimizeForNetworkUse = fileType != .mov

        var pumps: [Pump] = []
        for t in videoTracks {
            let out = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            let fd = try await t.load(.formatDescriptions).first
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fd)
            input.transform = try await t.load(.preferredTransform)
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(out) else { throw NormalizeError.cannotWrite("Videospur nicht lesbar") }
            guard writer.canAdd(input) else { throw NormalizeError.cannotWrite("Videoformat passt nicht in .\(dest.pathExtension)") }
            reader.add(out); writer.add(input)
            pumps.append(Pump(output: out, input: input, processor: nil, duration: duration, progress: nil))
        }

        var reportsProgress = false
        for t in audioTracks {
            guard let fd = try await t.load(.formatDescriptions).first,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { continue }
            let ch = max(1, Int(asbd.mChannelsPerFrame))
            let sr = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000
            var layoutSize = 0
            var layout: Data?
            if let p = CMAudioFormatDescriptionGetChannelLayout(fd, sizeOut: &layoutSize), layoutSize > 0 {
                layout = Data(bytes: p, count: layoutSize)
            } else if ch > 2 {
                var l = AudioChannelLayout()
                l.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(ch)
                layout = Data(bytes: &l, count: MemoryLayout<AudioChannelLayout>.size)
            }

            var readSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sr,
                AVNumberOfChannelsKey: ch,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            if let layout { readSettings[AVChannelLayoutKey] = layout }
            let out = AVAssetReaderTrackOutput(track: t, outputSettings: readSettings)
            out.alwaysCopiesSampleData = false

            var writeSettings: [String: Any]
            if asbd.mFormatID == kAudioFormatLinearPCM && fileType == .mov {
                // Unkomprimiert bleibt unkomprimiert (gleiche Bittiefe wie das Original).
                let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
                writeSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sr,
                    AVNumberOfChannelsKey: ch,
                    AVLinearPCMBitDepthKey: isFloat ? 32 : max(16, Int(asbd.mBitsPerChannel)),
                    AVLinearPCMIsFloatKey: isFloat,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            } else {
                writeSettings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: min(sr, 48000),
                    AVNumberOfChannelsKey: ch,
                    AVEncoderBitRateKey: ch == 1 ? 160_000 : ch == 2 ? 320_000 : 128_000 * ch,
                ]
            }
            if let layout { writeSettings[AVChannelLayoutKey] = layout }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: writeSettings)
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(out) else { throw NormalizeError.cannotWrite("Audiospur nicht lesbar") }
            guard writer.canAdd(input) else { throw NormalizeError.cannotWrite("Tonformat passt nicht in .\(dest.pathExtension)") }
            reader.add(out); writer.add(input)
            let proc = AudioGainProcessor(channels: ch, sampleRate: sr, gainDB: gainDB, limiter: limiter, ceilingDB: ceilingDB)
            pumps.append(Pump(output: out, input: input, processor: proc, duration: duration,
                              progress: reportsProgress ? nil : progress))
            reportsProgress = true
        }

        guard reader.startReading() else { throw reader.error ?? NormalizeError.cannotWrite("Lesen fehlgeschlagen") }
        guard writer.startWriting() else { throw writer.error ?? NormalizeError.cannotWrite("Schreiben fehlgeschlagen") }
        writer.startSession(atSourceTime: .zero)

        let all = pumps
        let readerRef = UncheckedBox(reader)
        let cancelled = await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for p in all { group.addTask { await p.run() } }
            }
            return Task.isCancelled
        } onCancel: {
            readerRef.value.cancelReading()
            for p in all { p.cancel() }
        }

        if cancelled || pumps.contains(where: { $0.failed }) || reader.status == .failed {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: dest)
            if cancelled { throw CancellationError() }
            throw reader.error ?? writer.error ?? NormalizeError.cannotWrite("Abgebrochen")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            try? FileManager.default.removeItem(at: dest)
            throw writer.error ?? NormalizeError.cannotWrite("Datei konnte nicht abgeschlossen werden")
        }
        progress(1)
    }
}

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}

/// Überträgt eine Spur vom Reader zum Writer (Ton optional durch den Verstärker/Limiter).
private final class Pump: @unchecked Sendable {
    let output: AVAssetReaderOutput
    let input: AVAssetWriterInput
    let processor: AudioGainProcessor?
    let duration: Double
    let progress: (@Sendable (Double) -> Void)?
    let queue = DispatchQueue(label: "videomaster.normalize.pump")
    private var pending: [CMSampleBuffer] = []
    private var done = false
    private var stop = false
    private var lastReport = 0.0
    private(set) var failed = false

    init(output: AVAssetReaderOutput, input: AVAssetWriterInput, processor: AudioGainProcessor?, duration: Double,
         progress: (@Sendable (Double) -> Void)?) {
        self.output = output; self.input = input; self.processor = processor
        self.duration = duration; self.progress = progress
    }

    func cancel() { queue.async { self.stop = true } }

    func run() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                guard !done else { return }
                while input.isReadyForMoreMediaData {
                    if stop { finish(cont); return }
                    if !pending.isEmpty {
                        let sb = pending.removeFirst()
                        if !input.append(sb) { failed = true; finish(cont); return }
                        continue
                    }
                    guard let sb = output.copyNextSampleBuffer() else {
                        if let tail = processor?.flush() { pending.append(contentsOf: tail) ; processor?.finished = true }
                        if pending.isEmpty { finish(cont); return }
                        continue
                    }
                    if let processor {
                        pending.append(contentsOf: processor.process(sb))
                        report(sb)
                    } else if !input.append(sb) {
                        failed = true; finish(cont); return
                    }
                }
            }
        }
    }

    private func report(_ sb: CMSampleBuffer) {
        guard let progress, duration > 0 else { return }
        let p = CMSampleBufferGetPresentationTimeStamp(sb).seconds / duration
        if p - lastReport > 0.005 { lastReport = p; progress(min(0.99, max(0, p))) }
    }

    private func finish(_ cont: CheckedContinuation<Void, Never>) {
        guard !done else { return }
        done = true
        input.markAsFinished()
        cont.resume()
    }
}

/// Verstärkung plus True-Peak-Limiter (Lookahead 5 ms, Release 80 ms, alle Kanäle gekoppelt).
///
/// Ablauf je Frame: True Peak des verstärkten Signals schätzen (4× Oversampling wie in der Messung)
/// → nötige Absenkung r → gleitendes Minimum über das Lookahead-Fenster → Release → Glättung
/// (gleitender Mittelwert gleicher Länge). Das Signal wird um dieselbe Länge verzögert, so dass die
/// Absenkung schon voll greift, wenn die Spitze ankommt.
final class AudioGainProcessor {
    let ch: Int
    let sr: Double
    let gain: Double
    let limiter: Bool
    let ceiling: Double
    var finished = false

    private let L: Int                // Lookahead-/Glättungslänge in Frames
    private let D: Int                // Verzögerung der Samples (L - 1)
    private static let histDelay = 6  // Position der Peak-Schätzung im 12-Tap-Verlauf
    private let relCoef: Double
    private var hist: [[Double]]
    private var delay: [Double]       // D Frames × ch
    private var dqIdx: [Int], dqVal: [Double]
    private var dqHead = 0, dqCount = 0
    private var box: [Double]
    private var boxSum: Double
    private var hRel = 1.0
    private var n = 0                 // verarbeitete Frames
    private var emitted = 0           // ausgegebene Frames
    private var startPTS: CMTime?
    private var format: CMAudioFormatDescription?
    private(set) var reduction = 0.0  // stärkste Absenkung durch den Limiter (dB, positiv)

    init(channels: Int, sampleRate: Double, gainDB: Double, limiter: Bool, ceilingDB: Double) {
        ch = channels; sr = sampleRate
        gain = pow(10, gainDB / 20)
        self.limiter = limiter
        ceiling = pow(10, ceilingDB / 20)
        L = max(16, Int(sampleRate * 0.005))
        D = L - 1
        relCoef = exp(-1 / (0.08 * sampleRate))
        hist = [[Double]](repeating: [Double](repeating: 0, count: 12), count: channels)
        delay = [Double](repeating: 0, count: (L - 1) * channels)
        dqIdx = [Int](repeating: 0, count: L + 1)
        dqVal = [Double](repeating: 1, count: L + 1)
        box = [Double](repeating: 1, count: L)
        boxSum = Double(L)
    }

    /// Gesamtverzögerung des Limiters in Frames.
    private var latency: Int { limiter ? D + Self.histDelay : 0 }

    func process(_ sb: CMSampleBuffer) -> [CMSampleBuffer] { makeBuffers(processSamples(sb)) }

    /// Leert die Verzögerungsleitung am Ende.
    func flush() -> [CMSampleBuffer] { makeBuffers(flushSamples()) }

    func processSamples(_ sb: CMSampleBuffer) -> [Float] {
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return [] }
        if startPTS == nil {
            startPTS = CMSampleBufferGetPresentationTimeStamp(sb)
            format = CMSampleBufferGetFormatDescription(sb)
        }
        let len = CMBlockBufferGetDataLength(bb)
        let frames = len / 4 / ch
        guard frames > 0 else { return [] }
        var data = [Float](repeating: 0, count: frames * ch)
        data.withUnsafeMutableBytes { raw in
            _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: frames * ch * 4, destination: raw.baseAddress!)
        }
        var out = [Float]()
        out.reserveCapacity(frames * ch)
        data.withUnsafeBufferPointer { p in
            for f in 0..<frames { step(p, f * ch, &out) }
        }
        return out
    }

    func flushSamples() -> [Float] {
        guard !finished, latency > 0 else { return [] }
        let zeros = [Float](repeating: 0, count: ch)
        var out = [Float]()
        zeros.withUnsafeBufferPointer { p in
            for _ in 0..<latency { step(p, 0, &out) }
        }
        return out
    }

    @inline(__always) private func step(_ p: UnsafeBufferPointer<Float>, _ off: Int, _ out: inout [Float]) {
        if !limiter {
            for c in 0..<ch {
                let y = Double(p[off + c]) * gain
                out.append(Float(y))
            }
            n += 1
            return
        }
        // 1. True Peak des verstärkten Signals an Position n - 6
        var peak = 0.0
        for c in 0..<ch {
            for k in 0..<11 { hist[c][k] = hist[c][k + 1] }
            hist[c][11] = Double(p[off + c]) * gain
            let x = hist[c][Self.histDelay - 1]   // hist[5] = Sample n - 6
            peak = max(peak, abs(x))
            var m = 0.0
            for k in 3...8 { m = max(m, abs(hist[c][k])) }
            if m > ceiling * 0.6 {
                for ph in 0..<3 {
                    var s = 0.0
                    let cf = LoudnessAnalyzer.tpCoef[ph]
                    for k in 0..<12 { s += cf[k] * hist[c][k] }
                    peak = max(peak, abs(s))
                }
            }
        }
        let r = peak > ceiling ? ceiling / peak : 1.0

        // 2. gleitendes Minimum über die letzten L Werte (monotone Warteschlange)
        let cap = L + 1
        while dqCount > 0, dqVal[(dqHead + dqCount - 1) % cap] >= r { dqCount -= 1 }
        dqIdx[(dqHead + dqCount) % cap] = n
        dqVal[(dqHead + dqCount) % cap] = r
        dqCount += 1
        while dqIdx[dqHead] <= n - L { dqHead = (dqHead + 1) % cap; dqCount -= 1 }
        let h = dqVal[dqHead]

        // 3. Release, 4. Glättung
        hRel = min(h, 1 - (1 - hRel) * relCoef)
        let bi = n % L
        boxSum += hRel - box[bi]
        box[bi] = hRel
        let g = min(1, boxSum / Double(L))
        if g < 1 { reduction = max(reduction, -20 * log10(g)) }

        // 5. verzögertes Sample (n - 6 - D) ausgeben
        let di = (n % D) * ch
        for c in 0..<ch {
            let y = delay[di + c] * g
            delay[di + c] = hist[c][Self.histDelay - 1]
            if n >= latency { out.append(Float(y)) }
        }
        n += 1
    }

    private func makeBuffers(_ samples: [Float]) -> [CMSampleBuffer] {
        let frames = samples.count / ch
        guard frames > 0, let fd = format, let start = startPTS else { return [] }
        let bytes = frames * ch * 4
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &bb) == noErr,
              let block = bb else { return [] }
        let ok = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard ok == noErr else { return [] }
        let pts = CMTimeAdd(start, CMTime(value: CMTimeValue(emitted), timescale: CMTimeScale(sr.rounded())))
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                   formatDescription: fd, sampleCount: frames,
                                                                   presentationTimeStamp: pts, packetDescriptions: nil,
                                                                   sampleBufferOut: &sb) == noErr, let res = sb else { return [] }
        emitted += frames
        return [res]
    }
}

/// Integrated-Lautheit nach ITU-R BS.1770 (wie LoudnessAnalyzer, 48 kHz, nur der Gesamtwert).
final class IntegratedMeter {
    private let ch: Int
    private var s1: [LoudnessAnalyzer.Biquad]
    private var s2: [LoudnessAnalyzer.Biquad]
    private var blocks: [Double] = []
    private var sum = 0.0
    private var count = 0

    init(channels: Int) {
        ch = channels
        s1 = .init(repeating: .init(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                                    a1: -1.69065929318241, a2: 0.73248077421585), count: channels)
        s2 = .init(repeating: .init(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621), count: channels)
    }

    func add(_ x: [Float]) {
        let frames = x.count / ch
        for f in 0..<frames {
            for c in 0..<ch {
                let y = s2[c].process(s1[c].process(Double(x[f * ch + c])))
                sum += y * y
            }
            count += 1
            if count == 4800 { blocks.append(sum / 4800); sum = 0; count = 0 }
        }
    }

    var integrated: Double? {
        guard blocks.count >= 4 else { return nil }
        var gated: [Double] = []
        for i in 3..<blocks.count {
            let p = (blocks[i] + blocks[i - 1] + blocks[i - 2] + blocks[i - 3]) / 4
            if LoudnessAnalyzer.lufs(p) > -70 { gated.append(p) }
        }
        guard !gated.isEmpty else { return nil }
        let thr = LoudnessAnalyzer.lufs(gated.reduce(0, +) / Double(gated.count)) - 10
        let rel = gated.filter { LoudnessAnalyzer.lufs($0) > thr }
        guard !rel.isEmpty else { return nil }
        return LoudnessAnalyzer.lufs(rel.reduce(0, +) / Double(rel.count))
    }
}
