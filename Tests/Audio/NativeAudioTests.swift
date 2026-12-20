#if os(iOS) || os(macOS)
import XCTest
import AVFAudio
@testable import PodsDiagnostics

final class NativeAudioTests: XCTestCase {
    #if os(iOS)
    // Real controller boundary, simulated OS approval callback. No actual OS permission or audio activation.
    @MainActor
    func testCancellingPendingPermissionDoesNotStartCaptureWhenApprovalArrives() async {
        let waiting = expectation(description: "explicit recording request")
        var reply: CheckedContinuation<Bool,Never>?
        let controller = PodsAudioController(micPermission: {
            await withCheckedContinuation { continuation in reply = continuation; waiting.fulfill() }
        })
        controller.startCapture(.phone)
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertEqual(controller.phase, .permission)
        controller.stop(); controller.stop()
        reply?.resume(returning: true)
        for _ in 0..<4 { await Task.yield() }
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.hasRouteLog); XCTAssertNil(controller.reviewURL)
    }

    #endif

    // Only locally generated stereo samples. Verify the app's actual writer/reader, not a fixture WAV parser.
    func testSyntheticStereoPCM16RoundTripTracksGapAndClosesTwice() async throws {
        let rate = 16000.0, fifo = CaptureFIFO(channels: 2, rate: rate)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = CaptureWriter(url: url, fifo: fifo)
        try await writer.open()
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 160))
        buf.frameLength = 160
        let p = try XCTUnwrap(buf.floatChannelData)
        for i in 0..<160 { p[0][i] = 0.125; p[1][i] = 0 }
        fifo.push(buf, AVAudioTime(sampleTime: 0, atRate: rate))
        fifo.push(buf, AVAudioTime(sampleTime: 320, atRate: rate))
        let finished = try await writer.close(drain: true)
        XCTAssertEqual(finished.frames, 480)
        XCTAssertEqual(finished.gaps, [.init(start: 0.01, end: 0.02)])
        let repeated = try await writer.close(drain: true)
        XCTAssertEqual(repeated.frames, 480)
        let result = try AudioAnalysisReader.analyze(url, gaps: finished.gaps, params: .init())
        XCTAssertEqual(result.duration, 0.03, accuracy: 1e-8)
        XCTAssertEqual(result.channels.count, 2)
        let f = try AVAudioFile(forReading: url)
        XCTAssertEqual(f.fileFormat.streamDescription.pointee.mBitsPerChannel, 16)
        let restored = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 480))
        try f.read(into: restored)
        let planes = try XCTUnwrap(restored.floatChannelData)
        XCTAssertEqual(planes[0][0], 0.125, accuracy: 0.0001)
        XCTAssertEqual(planes[0][200], 0, accuracy: 0.0001)
        XCTAssertEqual(planes[1][0], 0, accuracy: 0.0001)
    }
}
#endif
