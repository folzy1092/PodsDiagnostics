import SwiftUI
import UIKit
import Combine

@main
struct PodsDiagnosticsApp: App {
    init() { ExportFiles.clean(ExportFiles.parent); PodsAudioController.sweepAbandoned() }
    var body: some Scene {
        WindowGroup { DiagnosticsRoot() }
    }
}

enum Destination: Hashable {
    case preparation(UUID), observation(UUID), result(UUID), export(UUID), history, compare(UUID, UUID), capture, channels, audioHistory
}

struct IdentifiedMessage: Identifiable {
    let id = UUID()
    let text: String
}

@MainActor
final class DiaryModel: ObservableObject {
    @Published var path: [Destination] = []
    @Published private(set) var sessions: [DiagnosticSession] = []
    @Published var problem: IdentifiedMessage?
    @Published private(set) var engine: ObservationEngine?
    @Published private(set) var pausedBySystem = false
    @Published private(set) var storageReady = false
    private var store: LocalStore?
    private var current: DiagnosticSession?
    private(set) var step: Int?
    private(set) var selection: Symptom = .crackle
    private var lastJournalSecond = -1
    private var oldIdleSetting: Bool?
    private var repeatDraft: ObservationRun?
    private var repeatSessionID: UUID?
    func takeRepeatDraft(for id: UUID) -> ObservationRun? {
        let match = repeatSessionID == id ? repeatDraft : nil
        repeatDraft = nil; repeatSessionID = nil
        return match
    }
    private var awaitingPersistence = false

    init() { reload() }

    func reload() {
        do {
            let storage = try LocalStore()
            sessions = try storage.loadAll()
            store = storage; storageReady = true
            if !storage.readWarnings.isEmpty { problem = IdentifiedMessage(text: storage.readWarnings.joined(separator: "\n")) }
        } catch { storageReady = false; problem = IdentifiedMessage(text: "Не удалось открыть историю: " + error.localizedDescription) }
    }

    func session(_ id: UUID) -> DiagnosticSession? {
        sessions.first { $0.id == id } ?? (current?.id == id ? current : nil)
    }

    func newTest() {
        repeatDraft = nil
        let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let draft = DiagnosticSession(appBuild: version, osVersion: UIDevice.current.systemVersion)
        current = draft
        path.append(.preparation(draft.id))
    }

    func start(_ run: ObservationRun, in id: UUID, initial: Symptom?, selected: Symptom, step: Int?) {
        guard storageReady, let base = session(id), engine == nil else { return }
        awaitingPersistence = false
        let worker = ObservationEngine(run: run)
        worker.start(alreadyHearing: initial)
        repeatDraft = nil; self.step = step; selection = selected
        current = base; engine = worker; pausedBySystem = false; lastJournalSecond = -1
        guard persist() else {
            // No timer runs when we cannot create the first checkpoint.
            engine = nil; current = base
            return
        }
        oldIdleSetting = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        replaceLast(.observation(id))
    }

    private func replaceLast(_ next: Destination) {
        if !path.isEmpty { path.removeLast() }
        if path.last != next { path.append(next) }
    }

    @discardableResult private func persist() -> Bool {
        guard let engine, var s = current, let store else { return false }
        s.upsert(engine.run)
        do {
            try store.save(s)
            current = s
            sessions.removeAll { $0.id == s.id }; sessions.append(s)
            sessions.sort { $0.createdAt > $1.createdAt }
            awaitingPersistence = false
            return true
        } catch {
            if !awaitingPersistence { problem = IdentifiedMessage(text: "Не удалось записать прогон. Не закрывай приложение. " + error.localizedDescription) }
            awaitingPersistence = true
            return false
        }
    }

    func tick() {
        guard let e = engine, e.phase == .stabilizing || e.phase == .observing else { return }
        objectWillChange.send(); e.tick()
        if e.phase == .review { restoreIdle(); _ = persist(); return }
        // Durably bound loss on an unannounced termination while avoiding a write every UI tick.
        let second = Int(e.run.observedSeconds)
        if second / 2 != lastJournalSecond / 2 || lastJournalSecond < 0 {
            lastJournalSecond = second
            if !persist() { stop(.interruption) }
        }
    }

    func event(_ action: (ObservationEngine) -> Void) {
        guard let engine else { return }
        let wasActive = engine.phase == .observing || engine.phase == .stabilizing
        objectWillChange.send(); action(engine)
        if wasActive && engine.phase == .review { restoreIdle() }
        if !persist(), engine.phase == .observing { stop(.interruption) }
    }

    func stop(_ reason: StopReason) {
        guard let e = engine, e.phase == .observing || e.phase == .stabilizing else { return }
        objectWillChange.send(); e.stop(reason); restoreIdle(); _ = persist()
    }

    func interrupted(_ reason: StopReason) {
        if pausedBySystem, reason == .background, let e = engine, e.phase == .review, e.run.stopReason == .interruption {
            objectWillChange.send(); e.run.stopReason = .background; _ = persist()
            return
        }
        guard let e = engine, e.phase == .observing || e.phase == .stabilizing else { return }
        pausedBySystem = true; stop(reason)
    }

    func review(_ run: ObservationRun, in id: UUID) {
        guard engine == nil, let base = session(id), base.runs.contains(run),
              run.phase == .review, run.confirmation == nil else { return }
        current = base
        engine = ObservationEngine(run: run)
        pausedBySystem = false
        awaitingPersistence = false
        path.append(.observation(id))
    }

    func finish(id: UUID, confirmation: Confirmation, conditions: RunConditions, repeatSame: Bool = false) {
        guard let e = engine else { return }
        do {
            objectWillChange.send()
            e.run.conditions = conditions
            try e.confirm(confirmation)
            guard persist() else {
                // Keep the check-pointed review editable when the write fails.
                e.run.phase = .review
                e.run.confirmation = nil
                awaitingPersistence = false
                return
            }
            restoreIdle(); engine = nil; pausedBySystem = false
            repeatSessionID = repeatSame ? id : nil; repeatDraft = repeatSame ? e.run : nil
            replaceLast(repeatSame ? .preparation(id) : .result(id))
        } catch { problem = IdentifiedMessage(text: error.localizedDescription) }
    }

    func finishWithoutAnswer(id: UUID, conditions: RunConditions, repeatSame: Bool = false) {
        guard let e = engine, e.phase == .review else { return }
        e.run.conditions = conditions
        guard persist() else { awaitingPersistence = false; return }
        repeatSessionID = repeatSame ? id : nil; repeatDraft = repeatSame ? e.run : nil
        restoreIdle(); engine = nil; pausedBySystem = false; replaceLast(repeatSame ? .preparation(id) : .result(id))
    }

    func delete(_ id: UUID) {
        guard let store else { return }
        do {
            try store.delete(id); sessions.removeAll { $0.id == id }
            if current?.id == id { current = nil }
        } catch { problem = IdentifiedMessage(text: "Не удалось удалить серию: " + error.localizedDescription) }
    }

    private func restoreIdle() {
        if let oldIdleSetting { UIApplication.shared.isIdleTimerDisabled = oldIdleSetting }
        oldIdleSetting = nil
    }
}

struct DiagnosticsRoot: View {
    @StateObject private var diary = DiaryModel()
    @StateObject private var audio = PodsAudioController()
    @Environment(\.scenePhase) private var scene

    var body: some View {
        NavigationStack(path: $diary.path) {
            HomeScreen()
                .navigationDestination(for: Destination.self) { target in
                    switch target {
                    case .preparation(let id): PrepareScreen(id: id)
                    case .observation(let id): ObservationScreen(id: id)
                    case .result(let id): ResultScreen(id: id)
                    case .export(let id): ReportExportScreen(id: id)
                    case .history: DiaryHistoryScreen()
                    case .compare(let a, let b): CompareScreen(first: a, second: b)
                    case .capture: CaptureScreen()
                    case .channels: ChannelsScreen()
                    case .audioHistory: AudioLibraryScreen()
                    }
                }
        }
        .environmentObject(diary).environmentObject(audio)
        .onChange(of: scene) { _, value in
            if value == .inactive {
                // Inactive may be Control Center. Never count that gap as observed silence.
                diary.interrupted(.interruption)
                if audio.isBusy && audio.phase != .permission { audio.stop() }
            } else if value == .background {
                diary.interrupted(.background)
                if audio.isBusy { audio.stop() }
            }
        }
        .alert(item: $diary.problem) { err in Alert(title: Text("Не удалось продолжить"), message: Text(err.text)) }
    }
}

struct HomeScreen: View {
    @EnvironmentObject private var diary: DiaryModel
    var body: some View {
        List {
            Section {
                Label("Дневник слуховых наблюдений", systemImage: "waveform.path.ecg").font(.headline)
                Text("Сравни, в каких режимах слышен посторонний звук. Отмечаешь его ты, а не микрофон.").foregroundStyle(.secondary)
                Button { diary.newTest() } label: { Label("Проверить треск", systemImage: "timer").font(.headline) }
                    .disabled(!diary.storageReady).accessibilityIdentifier("p0-start")
            } footer: { Text("Около 5 минут · без записи звука. Можно остановиться после одного прогона.") }
            if !diary.storageReady {
                Button("Попробовать открыть историю снова") { diary.reload() }
            }
            if let last = diary.sessions.first {
                Section("Последняя серия") {
                    Button { diary.path.append(.preparation(last.id)) } label: { Label("Продолжить новым прогоном", systemImage: "arrow.uturn.forward.circle") }
                    NavigationLink(value: Destination.result(last.id)) { Text("Результат серии") }
                }
            }
            RestoreMicRow()
            Section("Другие проверки") {
                NavigationLink(value: Destination.capture) { Label("Запись и спектр", systemImage: "mic") }
                NavigationLink(value: Destination.channels) { Label("Проверка каналов", systemImage: "headphones") }
            }
            Section {
                NavigationLink(value: Destination.history) { Label("История", systemImage: "clock.arrow.circlepath") }
            } footer: { Text("Данные остаются на iPhone. Ты сам выбираешь, чем поделиться. Дневник не определяет причину звука.") }
        }.navigationTitle("Pods Diagnostics")
    }
}

func uiSeconds(_ seconds: Double) -> String {
    guard seconds.isFinite else { return "нет данных" }
    return String(format: "%.1f с", locale: Locale(identifier: "ru_RU"), max(0, seconds))
}
