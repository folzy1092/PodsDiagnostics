#if os(iOS)
import AVFAudio
import Foundation
import UIKit
import Combine
import Darwin

// The only AVAudioSession owner. Constructing this object never instantiates an
// engine, requests permission, changes the category or activates the session.
@MainActor
final class PodsAudioController: ObservableObject {
    @Published private(set) var phase: PodsAudioPhase = .idle
    @Published private(set) var status = "Требует проверки на устройстве"
    @Published private(set) var elapsed = 0.0
    @Published private(set) var rmsDB = -120.0
    @Published private(set) var routeText = "Маршрут пока не проверен"
    @Published private(set) var permissionDenied = false
    @Published private(set) var probeSide: ToneSide?
    @Published private(set) var confirmedSide: ToneSide?
    @Published private(set) var analysis: PodsAnalysis?
    @Published private(set) var reviewURL: URL?
    @Published private(set) var reportURL: URL?
    @Published private(set) var marks: [AudioManualMark] = []
    @Published private(set) var rattleTimes: [Double] = []
    @Published private(set) var synchronizationExact = false
    var context = AudioCaptureContext()
    var isBusy: Bool { phase != .idle && phase != .review }
    private var wanted: AudioInputChoice = .bluetooth, probeOnly = false, didConfirmInput = false
    private var gate = AudioAttemptGate(), begun: UInt64 = 0, firstHost: UInt64 = 0
    private var token: UUID { gate.generation }
    private var verified = VerifiedAudioSource()
    var verifiedCaptureRoute: AudioRouteLog? { verified.route }
    private let micPermission: @MainActor () async -> Bool
    init(micPermission: @escaping @MainActor () async -> Bool = {
        await withCheckedContinuation { reply in
            AVAudioApplication.requestRecordPermission { reply.resume(returning: $0) }
        }
    }) { self.micPermission = micPermission }
    private var logs: [AudioRouteLog] = [], watch: [NSObjectProtocol] = []
    private var engine: AVAudioEngine?, player: AVAudioPlayerNode?, writer: CaptureWriter?, fifo: CaptureFIFO?
    private var tapInstalled = false, active = false
    private var work: Task<Void,Never>?, analysisWork: Task<PodsAnalysis,Error>?
    private var sourceID = "", confirmedOutputIDs: [String] = [], currentOutputIDs: [String] = []
    private var wav: URL?, tick = CaptureTick(), saved: SavedAudioCapture?, actualRate = 0.0, actualChannels = 0
    private var recordID = UUID(), date = Date(), lastStop = "", frozenContext = AudioCaptureContext()
    private var inFlightTone: ToneKind?, toneStart: UInt64 = 0, toneSide: ToneSide?
    private var openMark: UUID?, deleteOnFinish = false
    @Published private(set) var detector = AudioDetectorParameters()
    @Published private(set) var pendingToneOutputName: String?
    @Published private(set) var toneRouteConfirmed = false
    private var requestedToneUIDs: [String] = []
    var hasRouteLog: Bool { !logs.isEmpty }
    private var clock: UInt64 { mach_absolute_time() }
    private func delta(_ from: UInt64) -> Double { let now = clock; return from > 0 && now >= from ? AVAudioTime.seconds(forHostTime: now-from) : 0 }

    private func session() -> AVAudioSession { AVAudioSession.sharedInstance() }
    private func listen() {
        guard watch.isEmpty else { return }
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ action: @escaping @MainActor (Notification)->Void) {
            watch.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { action(note) }
            })
        }
        observe(AVAudioSession.routeChangeNotification) { [weak self] note in
            guard let self else { return }
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            self.routeChanged(reason)
        }
        observe(AVAudioSession.interruptionNotification) { [weak self] n in
            if (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue == AVAudioSession.InterruptionType.began.rawValue {
                self?.abort("Системное прерывание")
            }
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in self?.abort("Аудиослужбы были перезапущены") }
        observe(UIApplication.didEnterBackgroundNotification) { [weak self] _ in self?.abort("Приложение в фоне") }
        observe(UIApplication.protectedDataWillBecomeUnavailableNotification) { [weak self] _ in self?.abort("Экран заблокирован") }
        observe(UIApplication.willResignActiveNotification) { [weak self] _ in
            guard let self, self.phase != .permission else { return }; self.abort("Приложение неактивно")
        }
        observe(UIAccessibility.monoAudioStatusDidChangeNotification) { [weak self] _ in
            if UIAccessibility.isMonoAudioEnabled { self?.confirmedSide = nil; self?.probeSide = nil; self?.abortTone("Включен системный монозвук") }
        }
    }
    private func abortTone(_ reason: String) { if phase == .playing { stop(reason: reason, drain: false) } }
    private func abort(_ reason: String) {
        confirmedSide = nil; probeSide = nil; toneRouteConfirmed = false; pendingToneOutputName = nil
        if isBusy { stop(reason: reason, drain: false) }
    }
    private func routeChanged(_ reason: UInt) {
        let s = session(), out = s.currentRoute.outputs.map(\.uid)
        if requestedToneUIDs != out || reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            toneRouteConfirmed = false; pendingToneOutputName = nil; confirmedSide = nil; probeSide = nil
        }
        if confirmedOutputIDs != out { confirmedSide = nil; probeSide = nil }
        guard active && isBusy && phase != .stopping else { return }
        snapshot("Изменение маршрута: " + String(reason))
        let lost = reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
        if phase == .playing {
            // Own setup may have queued category-change notifications. Every other
            // notification during generation invalidates this trial even if UIDs persist.
            if AudioAttemptGate.playbackMustStop(categorySetupEvent: reason == AVAudioSession.RouteChangeReason.categoryChange.rawValue, routeLost: lost, sameOutput: out == currentOutputIDs, stereoPermitted: stereoOK()) {
                confirmedSide = nil; probeSide = nil; stop(reason: "Изменился выход", drain: false)
            }
        } else if didConfirmInput && (lost || !inputOK() || out != currentOutputIDs ||
                  s.sampleRate != actualRate || s.inputNumberOfChannels != actualChannels || !hqOK()) {
            stop(reason: "Изменился вход, выход или формат", drain: false)
        }
    }
    private func inputOK() -> Bool { AudioPolicy.inputMatches(expected: sourceID, actual: session().currentRoute.inputs.map(\.uid)) }
    private func hqOK() -> Bool {
        guard wanted == .highQuality else { return true }
        #if compiler(>=6.2)
        if #available(iOS 26, *), let cap = session().currentRoute.inputs.first?.bluetoothMicrophoneExtension?.highQualityRecording {
            return cap.isSupported && cap.isEnabled
        }
        #endif
        return false
    }
    private func stereoOK() -> Bool {
        let s = session(), out = s.currentRoute.outputs
        let allowed: [AVAudioSession.Port] = [.headphones, .bluetoothA2DP, .bluetoothLE]
        return AudioPolicy.stereoAllowed(headphonesOnly: out.count == 1 && out.allSatisfy { allowed.contains($0.portType) },
                                         outputChannels: s.outputNumberOfChannels, mono: UIAccessibility.isMonoAudioEnabled)
    }
    private func snapshot(_ event: String) {
        let s = session(), ins = s.currentRoute.inputs.map { $0.portType.rawValue }, outs = s.currentRoute.outputs.map { $0.portType.rawValue }
        var supported: Bool?, enabled: Bool?
        #if compiler(>=6.2)
        if #available(iOS 26, *), let cap = s.currentRoute.inputs.first?.bluetoothMicrophoneExtension?.highQualityRecording {
            supported = cap.isSupported; enabled = cap.isEnabled
        }
        #endif
        if logs.count < 250 {
            logs.append(.init(seconds: delta(begun), event: event, requested: inFlightTone != nil ? "Стереовыход" : wanted.rawValue,
                inputs: ins, outputs: outs, category: s.category.rawValue, mode: s.mode.rawValue, options: s.categoryOptions.rawValue,
                rate: s.sampleRate, inputChannels: s.inputNumberOfChannels, outputChannels: s.outputNumberOfChannels, ioSeconds: s.ioBufferDuration,
                hqSupported: supported, hqEnabled: enabled))
        }
        let hq = wanted == .highQuality && inFlightTone == nil ? " · HQ: " + (enabled == true ? "подтверждено" : "не подтверждено") : ""
        routeText = "Вход: " + (ins.isEmpty ? "нет" : ins.joined(separator: ", ")) + " · Выход: " + (outs.isEmpty ? "нет" : outs.joined(separator: ", ")) + " · " + String(Int(s.sampleRate)) + " Гц" + hq
    }

    private static func folder(_ name: String) throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var url = base.appendingPathComponent("PodsAudio", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try url.setResourceValues(values)
        return url
    }
    // Call once on launch (does not access AVAudioSession). Unfinished temp WAVs have
    // no user keep consent; commits use atomic folder rename, so they cannot appear here.
    static func sweepAbandoned() {
        guard let dir = try? folder("Review") else { return }
        for item in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: item)
        }
    }
    func startCapture(_ input: AudioInputChoice, probeOnly: Bool = false) {
        guard !isBusy, reviewURL == nil else { return }
        resetToneCheck()
        listen()
        let generation = gate.begin(); verified = VerifiedAudioSource()
        date = Date(); begun = clock; recordID = UUID(); wanted = input; self.probeOnly = probeOnly
        frozenContext = context; didConfirmInput = false; saved = nil; marks = []; openMark = nil
        tick = CaptureTick(); firstHost = 0; synchronizationExact = false; logs = []
        rmsDB = -120; elapsed = 0; permissionDenied = false; analysis = nil; reportURL = nil
        detector = .init(); toneRouteConfirmed = false; pendingToneOutputName = nil
        deleteOnFinish = false; phase = .permission; status = "Ожидаем разрешение на микрофон"
        work = Task { [weak self] in
            guard let self else { return }
            let allowed = await self.micPermission()
            switch self.gate.permission(generation, granted: allowed) {
            case .stale: return
            case .denied: self.permissionDenied = true; self.phase = .idle; self.status = "Нет доступа к микрофону. Дневник без записи доступен."; return
            case .start: break
            }
            self.phase = .routing
            do { try await self.beginCapture(generation) }
            catch {
                if self.token == generation { self.stop(reason: error.localizedDescription, drain: false) }
            }
        }
    }
    private func beginCapture(_ generation: UUID) async throws {
        let s = session()
        #if compiler(>=6.2)
        var opts: AVAudioSession.CategoryOptions = wanted == .phone ? [] : [.allowBluetoothHFP]
        #else
        var opts: AVAudioSession.CategoryOptions = wanted == .phone ? [] : [.allowBluetooth]
        #endif
        if wanted == .highQuality {
            #if compiler(>=6.2)
            if #available(iOS 26, *) { opts.insert(.bluetoothHighQualityRecording) }
            else { throw AudioDiagnosticError.reason("HQ требует iOS 26. Выбери обычный Bluetooth.") }
            #else
            throw AudioDiagnosticError.reason("В этой сборке SDK не поддерживает HQ. Выбери обычный Bluetooth.")
            #endif
        }
        try s.setCategory(.playAndRecord, mode: .default, options: opts)
        try s.setActive(true); active = true
        snapshot("После активации")
        let ports = (s.availableInputs ?? []).filter { p in
            if wanted == .phone { return p.portType == .builtInMic }
            #if compiler(>=6.2)
            if #available(iOS 26, *), p.bluetoothMicrophoneExtension != nil { return true }
            #endif
            return p.portType == .bluetoothHFP || p.portType == .bluetoothLE
        }
        guard ports.count == 1, let port = ports.first else {
            throw AudioDiagnosticError.reason(ports.isEmpty ? "Запрошенного входа нет. Выбери доступный микрофон явно или вернись в дневник." : "Доступно несколько входов. Оставь подключенным один и повтори.")
        }
        try s.setPreferredInput(port); sourceID = port.uid
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000)
            guard token == generation else { return }; if inputOK() { break }
        }
        snapshot("После выбора входа")
        guard inputOK() else { throw AudioDiagnosticError.reason("iOS выбрала другой вход. Запись не начата.") }
        if wanted == .highQuality {
            #if compiler(>=6.2)
            if #available(iOS 26, *) {
                guard let hq = s.currentRoute.inputs.first?.bluetoothMicrophoneExtension?.highQualityRecording, hq.isSupported, hq.isEnabled else {
                    throw AudioDiagnosticError.reason("HQ не подтвержден портом. Ограничения зависят от устройства и региона. Повтори с обычным Bluetooth.")
                }
            }
            #endif
        }
        let eng = AVAudioEngine(), node = eng.inputNode
        let format = node.outputFormat(forBus: 0), channels = Int(format.channelCount), rate = format.sampleRate
        guard rate.isFinite, (8_000...192_000).contains(rate), (1...4).contains(channels), format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw AudioDiagnosticError.reason("Вход не выдал поддерживаемый PCM-формат.")
        }
        currentOutputIDs = s.currentRoute.outputs.map(\.uid)
        let ring = CaptureFIFO(channels: channels, rate: rate); self.fifo = ring
        actualRate = rate; actualChannels = channels; engine = eng
        if !probeOnly {
            let dir = try Self.folder("Review"), url = dir.appendingPathComponent(recordID.uuidString + ".wav")
            if let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
               !AudioAttemptGate.diskFits(available: free, rate: rate, channels: channels) { throw AudioDiagnosticError.reason("Недостаточно места для WAV.") }
            wav = url
            let writer = CaptureWriter(url: url, fifo: ring); self.writer = writer
            try await writer.open()
        }
        guard token == generation, !Task.isCancelled else { return }
        guard inputOK(), hqOK(), currentOutputIDs == s.currentRoute.outputs.map(\.uid),
              s.sampleRate == rate, s.inputNumberOfChannels == channels,
              node.outputFormat(forBus: 0) == format else {
            throw AudioDiagnosticError.reason("Маршрут или формат изменился до старта.")
        }
        // Input-only graph. No connection to mixer/output and no microphone monitoring.
        node.installTap(onBus: 0, bufferSize: 1024, format: format, block: CaptureFIFO.tap(ring)); tapInstalled = true
        eng.prepare(); try eng.start()
        status = "Ожидаем первый буфер с выбранного входа"
        let waiting = clock
        while token == generation, !Task.isCancelled {
            try await Task.sleep(nanoseconds: 50_000_000)
            guard token == generation else { break }
            guard inputOK(), hqOK(), currentOutputIDs == s.currentRoute.outputs.map(\.uid), s.sampleRate == rate, s.inputNumberOfChannels == channels else {
                snapshot("Несовпадение маршрута"); throw AudioDiagnosticError.reason("Вход или выход изменился. Попытка остановлена.")
            }
            if ring.invalid.load(ordering: .acquiring) { throw AudioDiagnosticError.reason("Формат или часы входа изменились.") }
            if !didConfirmInput {
                guard ring.produced.load(ordering: .acquiring) > 0 else {
                    if delta(waiting) > 3 { throw AudioDiagnosticError.reason("За 3 с не пришел первый аудиобуфер.") }; continue
                }
                snapshot("Первый буфер: фактический вход подтвержден")
                if let confirmed = logs.last { verified.firstBuffer(confirmed) }
                didConfirmInput = true
                if probeOnly { stop(reason: "Вход подтвержден при первом буфере. Аудио не сохранялось.", drain: false); return }
                phase = .calibration
            }
            guard let writer else { break }
            let next = try await writer.tick()
            guard token == generation else { break }
            tick = next; firstHost = next.firstHost; synchronizationExact = firstHost > 0
            rmsDB = next.rms; elapsed = Double(next.frames)/rate
            if elapsed >= 65 { stop(reason: "Достигнут лимит 60 с после калибровки", drain: true); return }
            phase = elapsed < 5 ? .calibration : .recording
            status = elapsed < 5 ? "Калибровка тишины" : "Идет запись"
            if delta(waiting) > elapsed + 4 { throw AudioDiagnosticError.reason("Нет новых данных от микрофона.") }
        }
    }
    private func stamp() -> Double { min(65, firstHost > 0 ? delta(firstHost) : elapsed) }
    func markClick() {
        guard phase == .recording else { return }; marks.append(.init(kind: .click, start: stamp()))
    }
    func markBoundary() {
        guard phase == .recording else { return }
        if let id = openMark, let i = marks.firstIndex(where: { $0.id == id }) {
            marks[i].end = max(marks[i].start, stamp()); openMark = nil
        } else { let m = AudioManualMark(kind: .series, start: stamp()); marks.append(m); openMark = m.id }
    }
    func markNoise() {
        guard phase == .recording else { return }; marks.append(.init(kind: .noise, start: stamp()))
    }
    func stop() { stop(reason: "Остановлено пользователем", drain: true) }
    private func stop(reason: String, drain: Bool) {
        guard isBusy, phase != .stopping, gate.stop() else { return }
        phase = .stopping; work?.cancel(); work = nil; lastStop = reason; status = reason
        if inFlightTone != nil { probeSide = nil; confirmedSide = nil }
        player?.stop(); player?.reset(); engine?.stop()
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
        player = nil; engine = nil; inFlightTone = nil
        if active { try? session().setActive(false, options: .notifyOthersOnDeactivation); active = false }
        let w = writer, url = wav
        writer = nil; wav = nil; fifo = nil
        let gen = token
        if w == nil { phase = .idle; return }
        Task { [weak self] in
            guard let self, let w else { return }
            do { self.tick = try await w.close(drain: drain && self.didConfirmInput) }
            catch { self.status = "WAV записан не полностью: " + error.localizedDescription; self.lastStop = self.status; self.deleteOnFinish = true }
            guard self.token == gen else { return }
            self.elapsed = self.actualRate > 0 ? Double(self.tick.frames) / self.actualRate : 0
            if let id = self.openMark, let i = self.marks.firstIndex(where: { $0.id == id }) {
                self.marks[i].end = max(self.marks[i].start, self.elapsed); self.marks[i].incomplete = true
            }
            self.openMark = nil
            if let url, self.didConfirmInput, self.tick.frames > 0, !self.deleteOnFinish {
                self.reviewURL = url; self.phase = .review; self.reanalyze()
            } else {
                if let url { try? FileManager.default.removeItem(at: url) }; self.phase = .idle
            }
        }
    }
    func reanalyze(thresholdDB: Double) {
        guard phase == .review, saved == nil, thresholdDB.isFinite, (6...30).contains(thresholdDB) else { return }
        detector.thresholdDB = thresholdDB; analysis = nil; reanalyze()
    }
    func reanalyze() {
        guard phase == .review, let url = reviewURL else { return }
        let gen = token, gaps = tick.gaps, params = detector
        analysisWork?.cancel()
        let task = Task.detached(priority: .utility) { try AudioAnalysisReader.analyze(url, gaps: gaps, params: params) }
        analysisWork = task
        Task { [weak self] in
            do { let a = try await task.value
                guard let self, self.token == gen, self.phase == .review, !task.isCancelled else { return }
                self.analysis = a
            } catch {
                if let self, self.token == gen, !task.isCancelled { self.status = "Анализ недоступен: " + error.localizedDescription }
            }
        }
    }
    func discard() {
        if isBusy { deleteOnFinish = true; stop(reason: "Попытка отменена", drain: false); return }
        if let reviewURL, saved == nil, FileManager.default.fileExists(atPath: reviewURL.path) {
            do { try FileManager.default.removeItem(at: reviewURL) }
            catch { status = "Не удалось удалить временную запись. Повтори удаление."; return }
        }
        gate.retireReview(); analysisWork?.cancel(); analysisWork = nil
        reviewURL = nil; reportURL = nil; analysis = nil; saved = nil; marks = []; phase = .idle
        resetToneCheck()
    }

    func resetToneCheck() {
        if phase == .playing { stop(reason: "Проверка каналов завершена", drain: false) }
        guard phase == .idle else { return }
        confirmedSide = nil; probeSide = nil; confirmedOutputIDs = []
        requestedToneUIDs = []; pendingToneOutputName = nil; toneRouteConfirmed = false
        rattleTimes = []; logs = []; routeText = "Маршрут пока не проверен"
        status = "Маршрут пока не проверен"; elapsed = 0; permissionDenied = false
    }

    // A2DP/LE also includes loudspeakers. Route type alone never authorizes a tone.
    func prepareToneRoute() {
        guard phase == .idle, reviewURL == nil else { return }
        resetToneCheck(); listen()
        requestedToneUIDs = []; logs = []; begun = clock; inFlightTone = .probe
        let s = session()
        defer { if active { try? s.setActive(false, options: .notifyOthersOnDeactivation); active = false }; inFlightTone = nil }
        do {
            try s.setCategory(.playback, mode: .default); try s.setActive(true); active = true
            snapshot("Беззвучная проверка выхода")
            guard stereoOK(), let port = s.currentRoute.outputs.first else { throw AudioDiagnosticError.reason("Нужны одни стереонаушники и выключенный монозвук. Сигнал не запускался.") }
            requestedToneUIDs = [port.uid]; pendingToneOutputName = port.portName
            status = "Подтверди, что это надетые наушники, а не колонка."
        } catch { status = error.localizedDescription }
    }
    func confirmToneRoute(_ isHeadphones: Bool) {
        guard phase == .idle, pendingToneOutputName != nil else { return }
        pendingToneOutputName = nil
        toneRouteConfirmed = isHeadphones && requestedToneUIDs == session().currentRoute.outputs.map(\.uid) && !UIAccessibility.isMonoAudioEnabled
        status = toneRouteConfirmed ? "Текущий выход подтвержден как наушники" : "Выход не подтвержден. Тест заблокирован."
    }
    func play(_ kind: ToneKind, side: ToneSide) {
        guard phase == .idle, reviewURL == nil else { return }
        guard toneRouteConfirmed else { status = "Сначала проверь и подтверди выбранный выход."; return }
        guard kind == .probe || confirmedSide == side else { status = "Сначала проверь тон на этой стороне."; return }
        if kind == .probe { probeSide = nil; confirmedSide = nil }
        listen(); let gen = gate.begin(); begun = clock; logs = []; inFlightTone = kind; toneSide = side
        rattleTimes = []; phase = .routing
        do {
            let s = session(); try s.setCategory(.playback, mode: .default); try s.setActive(true); active = true
            snapshot("Проверка стереовыхода")
            guard stereoOK() else { throw AudioDiagnosticError.reason("Нужны одни стереонаушники, 2 канала и выключенный монозвук. На динамике тест запрещен.") }
            currentOutputIDs = s.currentRoute.outputs.map(\.uid)
            guard requestedToneUIDs == currentOutputIDs, kind == .probe || confirmedOutputIDs == currentOutputIDs else { throw AudioDiagnosticError.reason("Выход изменился. Проверь сторону снова.") }
            let eng = AVAudioEngine(), node = AVAudioPlayerNode(), rate = s.sampleRate
            guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { throw AudioDiagnosticError.reason("Нет стереоформата.") }
            let samples = AudioPolicy.tone(kind: kind, side: side, rate: rate)
            guard !samples.0.isEmpty, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.0.count)), let planes = buffer.floatChannelData else { throw AudioDiagnosticError.reason("Неподдерживаемая частота выхода.") }
            buffer.frameLength = buffer.frameCapacity
            samples.0.withUnsafeBufferPointer { planes[0].update(from: $0.baseAddress!, count: $0.count) }
            samples.1.withUnsafeBufferPointer { planes[1].update(from: $0.baseAddress!, count: $0.count) }
            engine = eng; player = node; eng.attach(node); eng.connect(node, to: eng.mainMixerNode, format: format)
            eng.prepare(); try eng.start()
            guard stereoOK(), s.currentRoute.outputs.map(\.uid) == currentOutputIDs, eng.outputNode.outputFormat(forBus: 0).channelCount == 2 else { throw AudioDiagnosticError.reason("После старта нет подтвержденного стереовыхода.") }
            phase = .playing; toneStart = clock; status = "Тихий сигнал · " + side.rawValue; elapsed = 0
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.token == gen, self.phase == .playing else { return }
                    let safe = self.stereoOK() && self.session().currentRoute.outputs.map(\.uid) == self.currentOutputIDs
                    self.inFlightTone = nil; self.elapsed = kind == .sweep ? 8 : 0.5
                    self.stop(reason: safe ? "Сигнал завершен" : "Маршрут изменился", drain: false)
                    if safe && kind == .probe { self.probeSide = side; self.confirmedOutputIDs = self.currentOutputIDs }
                }
            }
            node.play()
        } catch { stop(reason: error.localizedDescription, drain: false) }
    }
    func confirmProbe(_ correct: Bool) {
        guard phase == .idle, let side = probeSide else { return }
        confirmedSide = correct ? side : nil; probeSide = nil
        status = correct ? "Сторона подтверждена пользователем" : "Проверка остановлена: сторона не совпала"
    }
    func markRattle() {
        guard phase == .playing, inFlightTone == .sweep else { return }; rattleTimes.append(min(8, delta(toneStart)))
    }
}
#endif

#if os(iOS)
private struct SavedChannelSummary: Codable {
    let clippedSamples: Int, rawPeaks: [Double], candidatePeaks: [Double], groups: [AudioSpan], matches: AudioMatches?
}
private struct SavedAudioMetadata: Codable {
    let schemaVersion: Int, id: UUID, created: Date, actualOS: String, build: String
    let requestedInput: AudioInputChoice, context: AudioCaptureContext, verifiedCaptureRoute: AudioRouteLog?, routeEvents: [AudioRouteLog]
    let sampleRate: Double, channels: Int, format: String, timeBase: String
    let duration: Double, calibration: AudioSpan, observation: AudioSpan?
    let firstBufferOffsetFromRequestSeconds: Double?, approximateSync: Bool
    let missing: [AudioSpan], droppedBufferCount: Int, overloadedSamplesBeforeConversion: Int
    let hideNoise: Bool
    let stopReason: String, marks: [AudioManualMark], detector: AudioDetectorParameters, summaries: [SavedChannelSummary]
}
extension PodsAudioController {
    private func sortedJSON<T: Encodable>(_ data: T) throws -> Data {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted,.sortedKeys]; enc.dateEncodingStrategy = .iso8601
        return try enc.encode(data)
    }
    func exportRoute() throws -> URL {
        guard !logs.isEmpty else { throw AudioDiagnosticError.reason("Пока нет протокола маршрута.") }
        let url = try Self.folder("Review").appendingPathComponent("route-" + UUID().uuidString + ".json")
        struct SafeLog: Encodable { let schemaVersion: Int, systemVersion: String, route: [AudioRouteLog] }
        try sortedJSON(SafeLog(schemaVersion: 1, systemVersion: UIDevice.current.systemVersion, route: logs))
            .write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }
    func keepRecording(hideNoise: Bool = true) throws -> URL {
        if let saved { return saved.wavURL }
        guard phase == .review, let reviewURL else { throw AudioDiagnosticError.reason("Нет записи для сохранения.") }
        guard let analysis else { throw AudioDiagnosticError.reason("Дождись завершения анализа.") }
        let fm = FileManager.default, root = try Self.folder("Saved")
        let transaction = try Self.folder("Review").appendingPathComponent(recordID.uuidString + ".saving", isDirectory: true)
        let final = root.appendingPathComponent(recordID.uuidString, isDirectory: true)
        try fm.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { if fm.fileExists(atPath: transaction.path) { try? fm.removeItem(at: transaction) } }
        let summary = analysis.channels.map { c in SavedChannelSummary(clippedSamples: c.clippedSamples, rawPeaks: c.peaks,
            candidatePeaks: c.candidates, groups: c.groups, matches: PodsSignal.matches(peaks: c.candidates, marks: marks, duration: elapsed, hideNoise: hideNoise, gaps: analysis.gaps)) }
        let meta = SavedAudioMetadata(schemaVersion: 1, id: recordID, created: date, actualOS: UIDevice.current.systemVersion,
            build: Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "?", requestedInput: wanted,
            context: frozenContext, verifiedCaptureRoute: verified.route, routeEvents: logs, sampleRate: actualRate, channels: actualChannels,
            format: "WAV PCM signed 16-bit LE; Float32 input converted by AVAudioFile; analysis from stored PCM; no normalization",
            timeBase: "Seconds from first audio frame; calibration precedes observation. Gap padding is not measured silence.",
            duration: elapsed, calibration: .init(start: 0, end: min(5,elapsed)), observation: elapsed > 5 ? .init(start: 5, end: elapsed) : nil,
            firstBufferOffsetFromRequestSeconds: firstHost >= begun && begun > 0 ? AVAudioTime.seconds(forHostTime: firstHost-begun) : nil,
            approximateSync: !synchronizationExact, missing: tick.gaps, droppedBufferCount: tick.dropped,
            overloadedSamplesBeforeConversion: tick.clipped, hideNoise: hideNoise, stopReason: lastStop, marks: marks, detector: detector, summaries: summary)
        try sortedJSON(meta).write(to: transaction.appendingPathComponent("capture.json"), options: [.atomic,.completeFileProtection])
        try fm.copyItem(at: reviewURL, to: transaction.appendingPathComponent("capture.wav"))
        try fm.moveItem(at: transaction, to: final)
        try? fm.removeItem(at: reviewURL)
        let item = SavedAudioCapture(id: recordID, date: date, wavURL: final.appendingPathComponent("capture.wav"), metadataURL: final.appendingPathComponent("capture.json"))
        saved = item; self.reviewURL = item.wavURL; reportURL = item.metadataURL
        return item.wavURL
    }
    func savedCaptures() throws -> [SavedAudioCapture] {
        let root = try Self.folder("Saved"), fm = FileManager.default
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles]).compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            let wav = url.appendingPathComponent("capture.wav"), json = url.appendingPathComponent("capture.json")
            guard fm.fileExists(atPath: json.path) else { return nil }
            return SavedAudioCapture(id: id, date: (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast, wavURL: wav, metadataURL: json)
        }.sorted { $0.date > $1.date }
    }
    func deleteSavedAudioKeepingSummary(_ capture: SavedAudioCapture) throws {
        let url = try Self.folder("Saved").appendingPathComponent(capture.id.uuidString, isDirectory: true).appendingPathComponent("capture.wav")
        try FileManager.default.removeItem(at: url)
        if saved?.id == capture.id { discard() }
    }
    func deleteSaved(_ capture: SavedAudioCapture) throws {
        // Resolve by UUID, never a caller-provided path.
        let url = try Self.folder("Saved").appendingPathComponent(capture.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: url)
        if saved?.id == capture.id { discard() }
    }
}
#endif
