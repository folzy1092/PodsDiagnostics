import XCTest
@testable import PodsDiagnostics

final class PodsAudioTests: XCTestCase {
    func testT07T09FrequencyScaleAndFiniteSilenceAcrossRates() {
        for rate in [16_000.0, 44_100, 48_000] {
            for hz in [100.0, 1_000.0] {
                let n = PodsSignal.fftLength(rate, low: hz == 100)
                let sine = (0..<n).map { Float(0.5 * sin(2 * .pi * hz * Double($0)/rate)) }
                let bins = PodsSignal.spectrum(sine[...])
                let idx = bins.indices.max { bins[$0] < bins[$1] }!
                XCTAssertLessThanOrEqual(abs(Double(idx) * rate / Double(n) - hz), rate / Double(n))
                XCTAssertEqual(bins.count, n/2+1); XCTAssertTrue(bins.allSatisfy(\.isFinite))
                for v: Float in [0, 0.25] {
                    let dc = [Float](repeating: v, count: n)
                    let b = PodsSignal.spectrum(dc[...]); XCTAssertTrue(b.allSatisfy(\.isFinite))
                    XCTAssertEqual(b[0], v == 0 ? -120 : 20 * log10(0.25), accuracy: 1e-4)
                }
            }
        }
    }
    func testT08DetectorFindsImpulsesButNotGapEdgesOrDigitalSilence() {
        let rate = 16_000.0
        var left = [Float](repeating: 0, count: 160_000)
        let right = left, l = AudioChannelScanner(rate: rate), r = AudioChannelScanner(rate: rate)
        for t in [2.4, 2.45, 2.72, 5.2, 8.3] { left[Int(t*rate)] = 0.7 }
        let gap = 80000..<88000  // includes 5.2; no data exists here
        for scanner in [l, r] {
            let channel = scanner === l ? left : right
            for range in [0..<gap.lowerBound, gap.upperBound..<left.count] {
                for start in stride(from: range.lowerBound, to: range.upperBound, by: 4096) {
                    scanner.feed(channel[start..<min(start+4096,range.upperBound)], at: start)
                }
            }
        }
        XCTAssertEqual(l.result.peaks.count, 4)
        XCTAssertEqual(l.result.candidates.count, 3); XCTAssertEqual(l.result.groups.count, 2)
        XCTAssertEqual(l.result.peaks.first ?? 0, 2.4, accuracy: 2/rate)
        XCTAssertTrue(r.result.candidates.isEmpty)
        XCTAssertFalse(l.result.levels.contains { $0.time < 5.5 && $0.time+0.02 > 5.00001 })
        XCTAssertFalse(l.result.spectrum.isEmpty); XCTAssertFalse(r.result.lowSpectrum.isEmpty)
        XCTAssertTrue(r.result.spectrum.allSatisfy { $0.db.allSatisfy { $0 == -120 } })
        XCTAssertEqual(l.result.spectrum.first?.db.count, 128)
    }
    func testUniquePeakMatchingCalibrationAndNoiseNeverProveFault() {
        let marks: [AudioManualMark] = [.init(kind: .series,start: 6,end:7), .init(kind: .click,start:7.1), .init(kind: .noise,start:9)]
        let result = PodsSignal.matches(peaks: [2,6.99,9.1,10], marks: marks, duration: 12)
        XCTAssertEqual(result?.matchedMarks, 1); XCTAssertEqual(result?.unmatchedMarks, 1)
        XCTAssertEqual(result?.outsidePeaks, 1); XCTAssertEqual(result?.nearTouch, 1)
        XCTAssertNil(PodsSignal.matches(peaks:[5], marks:[], duration:10))
    }
    func testDetectorSeparatesCalibrationAndObservation() {
        var signal = [Float](repeating: 0, count: 48_000)
        signal[39_900] = 0.9
        signal[40_100] = 0.5
        let scanner = AudioChannelScanner(rate: 8_000)
        scanner.feed(signal[...], at: 0)
        XCTAssertEqual(scanner.result.candidates, [4.9875, 5.0125])
        XCTAssertEqual(scanner.result.groups.count, 2)
        let hit = PodsSignal.matches(peaks: scanner.result.candidates, marks: [.init(kind: .click, start: 5.1)], duration: 6)
        XCTAssertEqual(hit?.matchedMarks, 1)
    }

    func testCalibrationBoundarySplitsRoundedWindowAt44100Hz() {
        var signal = [Float](repeating: 0, count: 222_000)
        signal[220_300] = 0.9
        signal[220_600] = 0.4
        let scanner = AudioChannelScanner(rate: 44_100)
        for offset in stride(from: 0, to: signal.count, by: 4096) {
            scanner.feed(signal[offset..<min(offset+4096, signal.count)], at: offset)
        }
        XCTAssertEqual(scanner.result.candidates, [220_300.0/44_100, 220_600.0/44_100])
        XCTAssertEqual(scanner.result.groups.count, 2)
    }

    func testExcludesGapsAndSyntheticEndsFromMatching() {
        let marks: [AudioManualMark] = [.init(kind: .click, start: 5.5),
            .init(kind: .series, start: 6, end: 8, incomplete: true),
            .init(kind: .click, start: 8.1)]
        let match = PodsSignal.matches(peaks: [5.55,7.88,8.12], marks: marks, duration: 8,
                                       gaps: [.init(start: 5.4, end: 5.6)])
        XCTAssertEqual(match?.excludedMarks, 2)
        XCTAssertEqual(match?.matchedMarks, 1)
        XCTAssertEqual(match?.unmatchedMarks, 0)
        XCTAssertEqual(match?.outsidePeaks, 0)
        XCTAssertEqual(match?.nearTouch, 0)
    }

    func testNoiseSettingChangesMatches() {
        let marks: [AudioManualMark] = [.init(kind: .noise, start: 6), .init(kind: .click, start: 6.1)]
        for filter in [true, false] {
            let match = PodsSignal.matches(peaks: [6.1], marks: marks, duration: 7, hideNoise: filter)
            XCTAssertEqual(match?.matchedMarks, filter ? 0 : 1)
        }
    }

    func testT10RouteMismatchAndT11StereoGates() {
        XCTAssertFalse(AudioPolicy.inputMatches(expected:"BT", actual:["iPhone"]))
        XCTAssertFalse(AudioPolicy.inputMatches(expected:"BT", actual:["BT","other"]))
        XCTAssertTrue(AudioPolicy.inputMatches(expected:"BT", actual:["BT"]))
        for mono in [false,true] { for channels in [0,1,2,4] { for hp in [false,true] {
            XCTAssertEqual(AudioPolicy.stereoAllowed(headphonesOnly: hp, outputChannels: channels, mono: mono), hp && channels == 2 && !mono)
        } } }
    }
    func testT11T13StalePermissionAndRepeatedStopNoResumption() {
        var g = AudioAttemptGate()
        let old = g.begin()
        XCTAssertTrue(g.stop()); XCTAssertFalse(g.stop())
        let now = g.begin()
        XCTAssertEqual(g.permission(old, granted:true), .stale)
        XCTAssertEqual(g.permission(now, granted:false), .denied)
        XCTAssertFalse(g.live); XCTAssertFalse(g.stop())
        let next = g.begin()
        XCTAssertEqual(g.permission(next, granted:true), .start)
        XCTAssertTrue(AudioAttemptGate.playbackMustStop(categorySetupEvent:false, routeLost:true, sameOutput:false, stereoPermitted:false))
        XCTAssertTrue(g.stop()); XCTAssertFalse(g.stop()); XCTAssertNotEqual(g.generation, next)
        XCTAssertFalse(AudioAttemptGate.diskFits(available:1,rate:48000,channels:2))
        XCTAssertTrue(AudioAttemptGate.diskFits(available:30_000_000,rate:48000,channels:2))
    }
    func testPersistedSourceCannotBecomeNewInputAfterRouteLoss() {
        func log(_ name: String) -> AudioRouteLog {
            .init(seconds:1,event:"verified",requested:"Bluetooth",inputs:[name],outputs:[],category:"test",mode:"test",options:0,rate:16000,inputChannels:1,outputChannels:0,ioSeconds:0.01)
        }
        var source = VerifiedAudioSource()
        source.firstBuffer(log("Bluetooth HFP"))
        source.firstBuffer(log("Built-in Mic"))
        XCTAssertEqual(source.route?.inputs, ["Bluetooth HFP"])
    }
    func testT12ToneIsBoundedFiniteSilentOnOtherChannelAndNeverLoops() {
        for kind in ToneKind.allCases {
            for side in ToneSide.allCases {
                let (l,r) = AudioPolicy.tone(kind:kind, side:side, rate:16_000)
                let active = side == .left ? l:r, other = side == .left ? r:l
                XCTAssertEqual(active.count, kind == .sweep ? 128_000 : 8_000)
                XCTAssertEqual(active.first, 0); XCTAssertEqual(active.last, 0); XCTAssertTrue(other.allSatisfy { $0 == 0 })
                XCTAssertLessThanOrEqual(active.map(abs).max()!, Float(pow(10.0,-48.0/20))+1e-7)
                XCTAssertLessThan(active.prefix(80).map(abs).max()!, 0.0002)
                XCTAssertLessThan(active.suffix(80).map(abs).max()!, 0.0002)
            }
        }
        XCTAssertTrue(AudioPolicy.tone(kind:.probe,side:.left,rate:.nan).0.isEmpty)
    }
}
