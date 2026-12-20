import Foundation

enum AudioInputChoice: String, Codable, CaseIterable {
    case bluetooth = "Bluetooth", highQuality = "Bluetooth HQ", phone = "Микрофон iPhone"
}
enum ToneSide: String, Codable, CaseIterable { case left = "Левый", right = "Правый" }
enum ToneKind: String, Codable, CaseIterable {
    case probe = "Проба 440 Гц", hz80 = "80 Гц", hz160 = "160 Гц", hz440 = "440 Гц", hz1000 = "1000 Гц", hz3000 = "3000 Гц", sweep = "80–6000 Гц"
    var frequency: Double {
        switch self { case .hz80, .sweep: return 80; case .hz160: return 160; case .hz1000: return 1000; case .hz3000: return 3000; default: return 440 }
    }
}
enum PodsAudioPhase { case idle, permission, routing, calibration, recording, playing, stopping, review }
struct AudioCaptureContext: Codable {
    var mode = "Не проверено", symptomSide = "Не проверено", reportedMicSide = "Не проверено", originalMicSetting = "Не проверено", conditions = ""
}
struct SavedAudioCapture: Identifiable {
    let id: UUID, date: Date, wavURL: URL, metadataURL: URL
    var hasWAV: Bool { FileManager.default.fileExists(atPath: wavURL.path) }
}
struct AudioSpan: Codable, Equatable { var start: Double, end: Double }
struct AudioManualMark: Codable, Identifiable {
    enum Kind: String, Codable { case click, series, noise }
    var id = UUID()
    var kind: Kind
    var start: Double
    var end: Double?
    var incomplete = false
}
struct AudioWavePoint { let time: Double, low: Double, high: Double }
struct AudioMeterPoint { let time: Double, rms: Double, peak: Double }
struct AudioSpectrumColumn { let time: Double, db: [Float] }
struct AudioChannelAnalysis {
    var wave: [AudioWavePoint] = [], levels: [AudioMeterPoint] = []
    var spectrum: [AudioSpectrumColumn] = [], lowSpectrum: [AudioSpectrumColumn] = []
    var peaks: [Double] = [], candidates: [Double] = [], groups: [AudioSpan] = []
    var clippedSamples = 0
}
struct AudioMatches: Codable {
    var matchedMarks = 0, unmatchedMarks = 0, outsidePeaks = 0, nearTouch = 0, excludedMarks = 0
}
struct PodsAnalysis {
    let rate: Double, duration: Double, channels: [AudioChannelAnalysis], gaps: [AudioSpan], maxHz: Double, lowMaxHz: Double
}
struct AudioDetectorParameters: Codable {
    var version = "difference-mad-1"
    var windowSeconds = 0.008, baselineSeconds = 2.0, thresholdDB = 10.0, madScale = 6.0
    var floorDB = -78.0, mergeSeconds = 0.08, groupSeconds = 0.5
}
struct AudioRouteLog: Codable {
    var seconds: Double, event: String, requested: String
    var inputs: [String], outputs: [String], category: String, mode: String, options: UInt
    var rate: Double, inputChannels: Int, outputChannels: Int, ioSeconds: Double
    var hqSupported: Bool?, hqEnabled: Bool?
}
enum AudioDiagnosticError: Error, LocalizedError {
    case reason(String)
    var errorDescription: String? { if case let .reason(text) = self { return text }; return nil }
}
enum AudioPolicy {
    static func inputMatches(expected: String, actual: [String]) -> Bool { !expected.isEmpty && actual.count == 1 && actual[0] == expected }
    static func stereoAllowed(headphonesOnly: Bool, outputChannels: Int, mono: Bool) -> Bool {
        headphonesOnly && outputChannels == 2 && !mono
    }
    // Never call a system-volume setter. Even this quiet signal is not calibrated in dB SPL.
    static func tone(kind: ToneKind, side: ToneSide, rate: Double) -> ([Float], [Float]) {
        guard rate.isFinite, (16_000...192_000).contains(rate) else { return ([], []) }
        let duration = kind == .sweep ? 8.0 : 0.5
        let n = Int((rate * duration).rounded()), gain = pow(10.0, -48.0 / 20.0)
        let ramp = max(1, Int(0.04 * rate)), zero = [Float](repeating: 0, count: n)
        var signal = zero
        for i in 0..<n {
            let t = Double(i) / rate
            let env = min(1.0, Double(min(i, n - 1 - i)) / Double(ramp))
            let phase: Double
            if kind == .sweep { let k = log(6000.0 / 80) / duration; phase = 2 * .pi * 80 * expm1(k * t) / k }
            else { phase = 2 * .pi * kind.frequency * t }
            signal[i] = Float(gain * (0.5 - 0.5 * cos(.pi * env)) * sin(phase))
        }
        return side == .left ? (signal, zero) : (zero, signal)
    }
}


// A consumed permission callback or a route loss can only act on the live attempt.
// Read by the controller on MainActor, independently testable without a microphone.
struct AudioAttemptGate {
    enum PermissionAction { case stale, denied, start }
    private(set) var generation = UUID()
    private(set) var live = false
    mutating func begin() -> UUID { generation = UUID(); live = true; return generation }
    mutating func stop() -> Bool {
        guard live else { return false }; live = false; generation = UUID(); return true
    }
    mutating func retireReview() { generation = UUID(); live = false }
    mutating func permission(_ id: UUID, granted: Bool) -> PermissionAction {
        guard live, id == generation else { return .stale }
        if !granted { _ = stop(); return .denied }; return .start
    }
    static func playbackMustStop(categorySetupEvent: Bool, routeLost: Bool, sameOutput: Bool, stereoPermitted: Bool) -> Bool {
        routeLost || !sameOutput || !stereoPermitted || !categorySetupEvent
    }
    static func diskFits(available: Int, rate: Double, channels: Int) -> Bool {
        guard rate.isFinite, (8_000...192_000).contains(rate), (1...4).contains(channels) else { return false }
        return available >= Int(rate*65)*channels*2 + 2_000_000
    }
}
struct VerifiedAudioSource {
    private(set) var route: AudioRouteLog?
    mutating func firstBuffer(_ snapshot: AudioRouteLog) { if route == nil { route = snapshot } }
}
