#if os(iOS) || os(macOS)
import AVFAudio
import AudioToolbox
import Foundation
import Synchronization

// Single tap producer; one serial disk consumer. The callback never takes a lock,
// calls the filesystem, creates a Task, allocates a sample array, or touches UI.
final class CaptureFIFO: @unchecked Sendable {
    final class Slot {
        let planes: UnsafeMutablePointer<Float>
        var count = 0, index = 0, host: UInt64 = 0
        init(_ size: Int) { planes = .allocate(capacity: size) }
        deinit { planes.deallocate() }
    }
    let channels: Int, rate: Double, size = 8192, depth = 16
    private let slots: [Slot]
    private let writeIndex = Atomic<Int>(0), readIndex = Atomic<Int>(0)
    let produced = Atomic<Int>(0), lostBuffers = Atomic<Int>(0), invalid = Atomic<Bool>(false)
    private var next = 0, baseSample: Int64?
    init(channels: Int, rate: Double) {
        self.channels = channels; self.rate = rate
        slots = (0..<16).map { _ in Slot(channels * 8192) }
    }
    func push(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        guard Int(buffer.format.channelCount) == channels, buffer.format.sampleRate == rate,
              !buffer.format.isInterleaved, let planes = buffer.floatChannelData else { invalid.store(true, ordering: .releasing); return }
        var index = next
        if when.isSampleTimeValid {
            let time = when.sampleTime
            if baseSample == nil { baseSample = time - Int64(next) }
            let relative = time - (baseSample ?? time)
            guard relative >= Int64(next), relative <= Int64(rate * 75) else { invalid.store(true, ordering: .releasing); return }
            index = Int(relative)
        }
        next = index + count
        let w = writeIndex.load(ordering: .relaxed), r = readIndex.load(ordering: .acquiring)
        guard count <= size, w-r < depth else {
            _ = lostBuffers.wrappingAdd(1, ordering: .relaxed); produced.store(next, ordering: .releasing); return
        }
        let slot = slots[w % depth]
        for c in 0..<channels { (slot.planes + c*size).update(from: planes[c], count: count) }
        slot.count = count; slot.index = index; slot.host = when.isHostTimeValid ? when.hostTime : 0
        writeIndex.store(w+1, ordering: .releasing); produced.store(next, ordering: .releasing)
    }
    func pop(_ consume: (Slot) throws -> Void) rethrows -> Bool {
        let r = readIndex.load(ordering: .relaxed)
        guard r < writeIndex.load(ordering: .acquiring) else { return false }
        defer { readIndex.store(r+1, ordering: .releasing) }
        try consume(slots[r % depth]); return true
    }
    static func tap(_ fifo: CaptureFIFO) -> AVAudioNodeTapBlock {
        { [fifo] buffer, when in fifo.push(buffer, when) }
    }
}

struct CaptureTick {
    var frames = 0, firstHost: UInt64 = 0, sawFirst = false
    var rms = -120.0, gaps: [AudioSpan] = []
    var dropped = 0, clipped = 0
}
// Actor owns writer lifetime, conversion scratch and all disk I/O. Only bounded
// chunks are retained. Placeholder zeros preserve WAV time; gaps in the sidecar
// are authoritative and are excluded from analysis, not interpreted as silence.
actor CaptureWriter {
    let url: URL, fifo: CaptureFIFO, limit: Int
    private var file: AVAudioFile?, buffer: AVAudioPCMBuffer?
    private var state = CaptureTick()
    init(url: URL, fifo: CaptureFIFO) {
        self.url = url; self.fifo = fifo; limit = Int(fifo.rate * 65)
    }
    func open() throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: fifo.rate,
            AVNumberOfChannelsKey: fifo.channels, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
        guard let format = file?.processingFormat, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(fifo.size)) else {
            throw AudioDiagnosticError.reason("Не удалось подготовить PCM.")
        }
        buffer = buf
    }
    func tick() throws -> CaptureTick {
        guard file != nil else { return state }
        if fifo.invalid.load(ordering: .acquiring) { throw AudioDiagnosticError.reason("Формат или часы входа изменились. Захват остановлен.") }
        var blocks = 0
        while blocks < fifo.depth, try fifo.pop({ try append($0) }) { blocks += 1 }
        state.dropped = fifo.lostBuffers.load(ordering: .acquiring)
        return state
    }
    private func fillGap(to proposed: Int) throws {
        guard let buffer, let planes = buffer.floatChannelData, let file else { throw AudioDiagnosticError.reason("WAV закрыт.") }
        let target = min(limit, proposed)
        guard target > state.frames else { return }
        let start = Double(state.frames) / fifo.rate
        while state.frames < target {
            let n = min(fifo.size, target-state.frames)
            buffer.frameLength = AVAudioFrameCount(n)
            for c in 0..<fifo.channels { planes[c].update(repeating: 0, count: n) }
            try file.write(from: buffer); state.frames += n
        }
        state.gaps.append(.init(start: start, end: Double(target)/fifo.rate))
    }
    private func append(_ slot: CaptureFIFO.Slot) throws {
        guard let buffer, let planes = buffer.floatChannelData, let file else { throw AudioDiagnosticError.reason("WAV закрыт.") }
        if !state.sawFirst {
            state.sawFirst = true
            if slot.host > 0 { // Allow an initial dropped slot without changing the observation origin.
                let offset = AVAudioTime.hostTime(forSeconds: Double(slot.index) / fifo.rate)
                state.firstHost = slot.host > offset ? slot.host - offset : 0
            }
        }
        try fillGap(to: slot.index)
        let n = min(max(0,limit - state.frames), slot.count)
        guard n > 0 else { return }
        buffer.frameLength = AVAudioFrameCount(n); var sum = 0.0
        for c in 0..<fifo.channels {
            let src = slot.planes + c * fifo.size; planes[c].update(from: src, count: n)
            for i in 0..<n {
                let v = src[i]
                if v.isFinite { sum += Double(v) * Double(v); if abs(v) >= 1 { state.clipped += 1 } }
                else { planes[c][i] = 0 }
            }
        }
        try file.write(from: buffer); state.frames += n
        state.rms = PodsSignal.db(sqrt(sum / Double(n * fifo.channels)))
    }
    func close(drain: Bool) throws -> CaptureTick {
        defer { file = nil; buffer = nil }
        if drain, file != nil {
            _ = try tick()
            try fillGap(to: fifo.produced.load(ordering: .acquiring))
        }
        return state
    }
}

enum AudioAnalysisReader {
    // Only the controller's own protected WAV is accepted by the UI. Never import or scan external audio.
    static func analyze(_ url: URL, gaps: [AudioSpan], params: AudioDetectorParameters) throws -> PodsAnalysis {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = file.processingFormat.sampleRate, count = Int(file.processingFormat.channelCount)
        guard rate.isFinite, (8_000...192_000).contains(rate), (1...4).contains(count),
              file.length <= Int64(rate * 65) + 1,
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
              let planes = buf.floatChannelData else { throw AudioDiagnosticError.reason("Неподдерживаемый WAV.") }
        let scanners = (0..<count).map { _ in AudioChannelScanner(rate: rate, params: params) }
        let excluded = gaps.map { Int(($0.start * rate).rounded())..<Int(($0.end * rate).rounded()) }
        var frame = 0, gap = 0
        while frame < Int(file.length) {
            try Task.checkCancellation()
            while gap < excluded.count && excluded[gap].upperBound <= frame { gap += 1 }
            if gap < excluded.count, excluded[gap].contains(frame) {
                frame = excluded[gap].upperBound; file.framePosition = Int64(frame)
                for scanner in scanners { scanner.gap(to: frame) }; continue
            }
            let fence = gap < excluded.count ? min(Int(file.length), excluded[gap].lowerBound) : Int(file.length)
            let n = min(4096, fence-frame); guard n > 0 else { break }
            try file.read(into: buf, frameCount: AVAudioFrameCount(n)); let actual = Int(buf.frameLength)
            guard actual > 0 else { throw AudioDiagnosticError.reason("Неполный WAV.") }
            for c in 0..<count {
                let chunk = Array(UnsafeBufferPointer(start: planes[c], count: actual))
                scanners[c].feed(chunk[...], at: frame)
            }
            frame += actual
        }
        let lowN = PodsSignal.fftLength(rate, low: true)
        return .init(rate: rate, duration: Double(file.length)/rate, channels: scanners.map(\.result), gaps: gaps,
                     maxHz: rate/2, lowMaxHz: floor(300*Double(lowN)/rate)*rate/Double(lowN))
    }
}
#endif
