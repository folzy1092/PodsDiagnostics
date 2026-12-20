import Foundation

protocol ChoiceLabel: RawRepresentable, CaseIterable, Codable, Hashable where RawValue == String {
    var label: String { get }
}
enum ListeningMode: String, ChoiceLabel {
    case off, anc, transparency, adaptive, unknown
    var label: String { switch self { case .off: return "Выкл."; case .anc: return "Шумоподавление"; case .transparency: return "Прозрачность"; case .adaptive: return "Адаптивный"; case .unknown: return "Не проверено" } }
}
enum SymptomSide: String, ChoiceLabel {
    case right, left, both, unknown
    var label: String { switch self { case .right: return "Справа"; case .left: return "Слева"; case .both: return "С обеих сторон"; case .unknown: return "Не знаю" } }
}
enum ConnectionState: String, ChoiceLabel {
    case connected, disconnected, unknown
    var label: String { switch self { case .connected: return "Подключены"; case .disconnected: return "Bluetooth на iPhone выключен"; case .unknown: return "Связь не проверена" } }
}
enum Symptom: String, ChoiceLabel {
    case crackle, hum, both, other
    var label: String { switch self { case .crackle: return "Треск"; case .hum: return "Гул"; case .both: return "Оба"; case .other: return "Другое" } }
    var lanes: [Self] { self == .both ? [.crackle, .hum] : [self] }
}
enum Confirmation: String, ChoiceLabel {
    case silent, marked, missed, unsure
    var label: String { switch self { case .silent: return "Ничего не слышал"; case .marked: return "Слышал и отмечал"; case .missed: return "Слышал, но не успел отметить"; case .unsure: return "Не уверен" } }
}
enum StopReason: String, ChoiceLabel {
    case elapsed, user, background, interruption, modeChanged, removed, crash, cancelled
    var label: String { switch self { case .elapsed: return "Время вышло"; case .user: return "Завершено вручную"; case .background: return "Приложение свернуто"; case .interruption: return "Прерывание"; case .modeChanged: return "Режим изменился"; case .removed: return "Наушник снят"; case .crash: return "После перезапуска: неполный прогон"; case .cancelled: return "Отменено" } }
}
enum MarkKind: String, Codable { case series, click, transition }
enum ObservationPhase: String, Codable { case ready, stabilizing, observing, review, saved }
enum ExperimentType: String, Codable { case observation, capture }
struct RunConditions: Codable, Equatable {
    var bothWorn: Bool?, otherDevicesRuledOut: Bool?, modeRetained: Bool?
    var room = "", timeOutOfCase = "", rightTip = "", movement = "", fan = "", firmware = "", note = ""
}
struct ObservationMark: Codable, Equatable, Identifiable {
    var id = UUID(); var symptom: Symptom; var kind: MarkKind; var startSec: Double; var endSec: Double?
    var incompleteStart = false, incompleteEnd = false
    var source = "manual"; var excludedReason: String?
}
struct ObservationRun: Codable, Equatable, Identifiable {
    var id = UUID(); var mode: ListeningMode; var side: SymptomSide; var connection: ConnectionState; var plannedSeconds: Int
    var modeSource = "manual", type = ExperimentType.observation
    var reportedMicSide: SymptomSide?, requestedInput: String?, actualRoute: String?
    var createdAt = Date(), observedSeconds: Double = 0, phase = ObservationPhase.ready
    var conditions = RunConditions(), marks: [ObservationMark] = [], confirmation: Confirmation?, stopReason: StopReason?
    init(mode: ListeningMode, side: SymptomSide = .right, connection: ConnectionState = .unknown, plannedSeconds: Int = 60) {
        self.mode = mode; self.side = side; self.connection = connection
        self.plannedSeconds = [30,60,120,300].contains(plannedSeconds) ? plannedSeconds : 60
    }
    mutating func closeOpenMarks() {
        for i in marks.indices where marks[i].kind == .series && marks[i].endSec == nil {
            marks[i].endSec = max(marks[i].startSec, observedSeconds); marks[i].incompleteEnd = true
        }
    }
}
struct DiagnosticSession: Codable, Equatable, Identifiable {
    static let currentSchema = 1
    var id = UUID(), schemaVersion = Self.currentSchema, createdAt = Date(), timeZoneIdentifier = TimeZone.current.identifier
    var appBuild: String, osVersion: String, model: String?, firmware: String?, runs: [ObservationRun] = []
    var runIDs: [UUID] { runs.map(\.id) }
    init(appBuild: String, osVersion: String) { self.appBuild = appBuild; self.osVersion = osVersion }
    mutating func upsert(_ run: ObservationRun) {
        if let i = runs.firstIndex(where: { $0.id == run.id }) { runs[i] = run } else { runs.append(run) }
    }
}
enum ObservationError: LocalizedError {
    case wrongPhase, contradictory
    var errorDescription: String? { switch self { case .wrongPhase: return "Сначала заверши прогон."; case .contradictory: return "Ответ противоречит меткам. Проверь ответ или исправь последнюю метку." } }
}
/// Uses one monotonic origin. Rendering cadence never changes measurement boundaries.
final class ObservationEngine {
    var run: ObservationRun
    private let now: () -> Double
    private var startTime: Double = 0, elapsed: Double = 0, lastMarkTime = -Double.infinity
    private struct Change { var inserted: [UUID] = []; var previous: [ObservationMark] = [] }
    private var edits: [Change] = []
    init(run: ObservationRun, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) { self.run = run; self.now = now }
    var phase: ObservationPhase { run.phase }
    var remainingSeconds: Double { phase == .stabilizing ? max(0,5-elapsed) : max(0, Double(run.plannedSeconds)-run.observedSeconds) }
    func start(alreadyHearing: Symptom? = nil) {
        guard phase == .ready else { return }; startTime = now(); run.phase = .stabilizing
        if let symptom = alreadyHearing {
            run.marks.append(ObservationMark(symptom: symptom, kind: .transition, startSec: 0, incompleteStart: true, excludedReason: "До начала наблюдения"))
        }
    }
    func tick() { advance(to: now()) }
    private func advance(to timestamp: Double) {
        guard phase == .stabilizing || phase == .observing else { return }; let delta = timestamp-startTime
        guard delta.isFinite else { return }; elapsed = max(elapsed,delta)
        guard elapsed >= 5 else { return }
        if phase == .stabilizing { run.phase = .observing }
        run.observedSeconds = min(Double(run.plannedSeconds),elapsed-5)
        if run.observedSeconds >= Double(run.plannedSeconds) { end(.elapsed) }
    }
    /// A reported switch event is not evidence that sound continued through 5 s stabilization.
    /// User specifically confirms that the sound was present at observation zero and remains audible now.
    func alreadyAtObservationStart(_ symptom: Symptom) {
        tick(); guard phase == .observing else { return }; var edit = Change()
        for lane in symptom.lanes where !run.marks.contains(where: { $0.kind == .series && $0.symptom == lane }) {
            let m = ObservationMark(symptom: lane, kind: .series, startSec: 0, incompleteStart: true)
            run.marks.append(m); edit.inserted.append(m.id)
        }; if !edit.inserted.isEmpty { edits.append(edit); lastMarkTime = run.observedSeconds }
    }
    func isOpen(_ symptom: Symptom) -> Bool { symptom.lanes.allSatisfy { openIndex($0) != nil } }
    private func openIndex(_ symptom: Symptom) -> Int? { run.marks.lastIndex { $0.symptom == symptom && $0.kind == .series && $0.endSec == nil } }
    /// UIKit touch-down timestamps and systemUptime share the boot-relative time base.
    /// A delayed event may precede the latest repaint, but never a prior action or the run's actual start.
    private func acceptTouch(at supplied: Double?) -> Double? {
        guard phase == .stabilizing || phase == .observing else { return nil }
        let current = now(), stamp = supplied ?? current
        guard stamp.isFinite && current.isFinite && stamp <= current else { return nil }
        let offset = stamp-startTime-5
        guard offset >= 0, offset < Double(run.plannedSeconds) else { tick(); return nil }
        advance(to: stamp)
        guard phase == .observing, offset-lastMarkTime >= 0.18 else { return nil }
        lastMarkTime = offset; return offset
    }
    func toggle(_ symptom: Symptom, atUptime: Double? = nil) {
        guard let time = acceptTouch(at: atUptime) else { return }; var edit = Change(); let closing = isOpen(symptom)
        for lane in symptom.lanes {
            if let i = openIndex(lane) { if closing { edit.previous.append(run.marks[i]); run.marks[i].endSec = time } }
            else { let m = ObservationMark(symptom: lane, kind: .series, startSec: time); run.marks.append(m); edit.inserted.append(m.id) }
        }
        edits.append(edit); tick()
    }
    func click(_ symptom: Symptom, atUptime: Double? = nil) {
        guard let time = acceptTouch(at: atUptime) else { return }; let m = ObservationMark(symptom: symptom, kind: .click, startSec: time)
        run.marks.append(m); edits.append(Change(inserted:[m.id])); tick()
    }
    var canUndo: Bool { !edits.isEmpty && (phase == .observing || phase == .review) }
    func undo() {
        tick(); guard canUndo, let edit = edits.popLast() else { return }
        run.marks.removeAll { edit.inserted.contains($0.id) }
        for prior in edit.previous { if let i = run.marks.firstIndex(where: { $0.id == prior.id }) { run.marks[i] = prior } }
        if phase == .review { run.closeOpenMarks() }; lastMarkTime = run.marks.flatMap { [$0.startSec,$0.endSec ?? $0.startSec] }.max() ?? -Double.infinity
    }
    func clearMarksForReview() {
        guard phase == .review else { return }; run.marks.removeAll(); edits.removeAll(); run.confirmation = nil
    }
    func stop(_ reason: StopReason) { tick(); guard phase == .observing || phase == .stabilizing else { return }; end(reason) }
    private func end(_ reason: StopReason) { run.closeOpenMarks(); run.stopReason = reason; run.phase = .review }
    func confirm(_ value: Confirmation) throws {
        guard phase == .review else { throw ObservationError.wrongPhase }
        let hasMarks = run.marks.contains { $0.kind != .transition && $0.source == "manual" && $0.excludedReason == nil }
        guard !(value == .marked && !hasMarks), !(value == .silent && hasMarks) else { throw ObservationError.contradictory }
        run.confirmation = value; run.phase = .saved
    }
}
