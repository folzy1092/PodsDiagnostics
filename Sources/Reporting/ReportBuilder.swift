import Foundation

enum ExportFormat: String, CaseIterable { case text, json, csv }
struct ObservationStats {
    var validSeconds: Double = 0, coveredSeconds: Double = 0
    var starts = 0, seriesCount = 0, clicks = 0
    var durations: [Double] = [], pauses: [Double] = [], periods: [Double] = []
    var rate: Double? { validSeconds > 0 ? 60*Double(starts)/validSeconds : nil }
    var fraction: Double? { validSeconds > 0 ? coveredSeconds/validSeconds : nil }
    var medianDuration: Double? { Self.median(durations) }
    var medianPause: Double? { Self.median(pauses) }
    var medianPeriod: Double? { periods.count >= 3 ? Self.median(periods) : nil }
    var mad: Double? { medianPeriod.flatMap { m in Self.median(periods.map { abs($0-m) }) } }
    static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }; let v = xs.sorted(), i = xs.count/2; return xs.count % 2 == 0 ? (v[i]+v[i-1])/2 : v[i]
    }
    static func measurable(_ r: ObservationRun) -> Bool {
        r.phase == .saved && [.silent,.marked].contains(r.confirmation) && r.observedSeconds > 0 && r.observedSeconds.isFinite
    }
    static func unionSeconds(_ run: ObservationRun) -> Double {
        guard measurable(run) else { return 0 }; var total = 0.0, end = 0.0
        for m in run.marks.filter({ $0.kind == .series && $0.source == "manual" && $0.excludedReason == nil }).sorted(by: { $0.startSec < $1.startSec }) {
            let start = min(run.observedSeconds,max(0,m.startSec)), finish = max(start,min(run.observedSeconds,m.endSec ?? run.observedSeconds))
            total += max(0,finish-max(start,end)); end = max(end,finish)
        }; return total
    }
    /// Call separately by physical side, experimental condition and symptom. Never create cross-run pairs.
    mutating func add(_ run: ObservationRun, symptom: Symptom) {
        guard Self.measurable(run) else { return }; let t = run.observedSeconds; validSeconds += t
        let eligible = run.marks.filter { $0.symptom.lanes.contains(symptom) && $0.source == "manual" && $0.excludedReason == nil && $0.startSec.isFinite && (0...t).contains($0.startSec) }
        clicks += eligible.filter { $0.kind == .click }.count
        let series = eligible.filter { $0.kind == .series }.sorted { $0.startSec < $1.startSec }; seriesCount += series.count
        var unionEnd = 0.0, previous: ObservationMark?
        for mark in series {
            if !mark.incompleteStart { starts += 1 }
            // Open series may contribute observed coverage, never an invented exact end.
            let end = max(mark.startSec,min(t,mark.endSec ?? t))
            coveredSeconds += max(0,end-max(mark.startSec,unionEnd)); unionEnd = max(unionEnd,end)
            if !mark.incompleteStart && !mark.incompleteEnd && mark.endSec != nil { durations.append(end-mark.startSec) }
            if let p = previous, !mark.incompleteStart {
                if !p.incompleteStart { periods.append(mark.startSec-p.startSec) }
                if let e = p.endSec, !p.incompleteEnd, e <= mark.startSec { pauses.append(mark.startSec-e) }
            }; previous = mark
        }
    }
}
struct ReportGroup: Hashable {
    var mode: ListeningMode, side: SymptomSide, connection: ConnectionState, capture: Bool
    private let conditions: ControlConditions
    init(_ r: ObservationRun) { self.init(r, sessionFirmware: nil) }
    init(_ r: ObservationRun, sessionFirmware: String?) {
        mode = r.mode; side = r.side; connection = r.connection; capture = r.type == .capture
        conditions = ControlConditions(r, sessionFirmware: sessionFirmware)
    }
    var label: String {
        ([mode.label, side.label, connection.label, capture ? "С записью" : "Без записи"] + conditions.details).joined(separator: " · ")
    }
}
private struct ControlConditions: Hashable {
    let side: SymptomSide, type: ExperimentType, connection: ConnectionState, modeSource: String
    let room: String, tip: String, firmware: String, fan: String, movement: String, timeOut: String
    let worn: Bool?, retained: Bool?, otherDevicesRuledOut: Bool?
    var details: [String] {
        var result = [String]()
        for (label, value) in [("Помещение", room), ("Насадка", tip), ("Прошивка", firmware),
                               ("Вентилятор", fan), ("Движение", movement), ("Вне кейса", timeOut)] where !value.isEmpty {
            result.append(label + ": " + value)
        }
        for (label, value) in [("Оба надеты", worn), ("Режим сохранён", retained), ("Другие устройства исключены", otherDevicesRuledOut)] {
            if let value { result.append(label + (value ? ": да" : ": нет")) }
        }
        if modeSource != "manual" { result.append("Источник режима: " + modeSource) }
        return result
    }
    init(_ r: ObservationRun, sessionFirmware: String?) {
        func norm(_ s: String) -> String { s.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }
        side = r.side; type = r.type; connection = r.connection; modeSource = r.modeSource; let c = r.conditions
        room = norm(c.room); tip = norm(c.rightTip); let fw = norm(c.firmware); firmware = fw.isEmpty ? norm(sessionFirmware ?? "") : fw
        fan = norm(c.fan); movement = norm(c.movement); timeOut = norm(c.timeOutOfCase); worn = c.bothWorn; retained = c.modeRetained; otherDevicesRuledOut = c.otherDevicesRuledOut
    }
}
enum ReportBuilder {
    private static let locale = Locale(identifier: "ru_RU")
    private static func num(_ x: Double) -> String { String(format: "%.1f", locale: locale, x) }
    private static func plural(_ n: Int, _ a: String, _ b: String, _ c: String) -> String {
        let v = n % 100; if (11...14).contains(v) { return c }; switch n % 10 { case 1:return a; case 2...4:return b; default:return c }
    }
    static func summary(_ session: DiagnosticSession) -> String {
        let runs = session.runs, confirmed = runs.filter { $0.phase == .saved && $0.confirmation != nil && $0.observedSeconds > 0 }
        var lines = ["Что ты услышал"]
        if confirmed.isEmpty { lines.append("Пока нет подтвержденного наблюдения. Отсутствие меток не означает тишину.") }
        if confirmed.count == 1 { lines.append("Пока одно наблюдение.") }
        if !confirmed.isEmpty && confirmed.allSatisfy({ $0.confirmation == .silent }) {
            lines.append("За \(num(confirmed.reduce(0){$0+$1.observedSeconds})) с симптом воспроизвести не удалось.")
        }
        let groups = Dictionary(grouping: runs) { ReportGroup($0, sessionFirmware: session.firmware) }
        for key in groups.keys.sorted(by: { $0.label < $1.label }) {
            let group = groups[key] ?? [], checked = group.filter { $0.phase == .saved && $0.confirmation != nil && $0.observedSeconds > 0 }
            let heard = checked.filter { $0.confirmation == .marked || $0.confirmation == .missed }.count
            lines += ["", key.label, "Подтверждено: \(checked.count) \(plural(checked.count,"прогон","прогона","прогонов")), \(num(checked.reduce(0){$0+$1.observedSeconds})) с. Со звуком: \(heard)."]
            for run in group {
                let stop = run.stopReason.map { ", " + $0.label.lowercased() } ?? ""
                lines.append("• \(num(run.observedSeconds)) с: \(run.confirmation?.label ?? "нет подтверждения")\(stop).")
            }
            let measured = group.filter(ObservationStats.measurable)
            guard !measured.isEmpty else { lines.append("Для количественного сравнения данных нет."); continue }
            let seconds = measured.reduce(0) { $0+$1.observedSeconds }, marked = measured.reduce(0) { $0+ObservationStats.unionSeconds($1) }
            lines.append("По всем типам вместе отмечено \(num(marked)) с из \(num(seconds)) с (\(num(100*marked/seconds)) %).")
            for symptom in [Symptom.crackle,.hum,.other] {
                var stats = ObservationStats(); for r in measured { stats.add(r, symptom: symptom) }
                if stats.seriesCount == 0 && stats.clicks == 0 && symptom != .crackle { continue }
                var result = "\(symptom.label): серий \(stats.seriesCount), отдельных щелчков \(stats.clicks); \(num(stats.validSeconds)) с учтено."
                if let d = stats.medianDuration { result += " Медиана длительности \(num(d)) с." }
                if let p = stats.medianPause { result += " Медиана пауз \(num(p)) с." }
                if let p = stats.medianPeriod, let mad = stats.mad { result += " Медиана периода \(num(p)) с, MAD \(num(mad)) с." }
                else if !stats.periods.isEmpty { result += " Между началами: " + stats.periods.map(num).joined(separator: "; ") + " с. Для оценки регулярности мало интервалов." }
                if let rate = stats.rate, let fraction = stats.fraction { result += " Начал в минуту: \(num(rate)). Доля отмеченного времени: \(num(100*fraction)) %." }; lines.append(result)
            }
        }
        let strata = Dictionary(grouping: confirmed) { ControlConditions($0,sessionFirmware:session.firmware) }
        var displayed: Set<ControlConditions> = []
        for observed in confirmed {
            let key = ControlConditions(observed,sessionFirmware:session.firmware); guard displayed.insert(key).inserted else { continue }
            let peers = strata[key] ?? []; guard let first = peers.first else { continue }
            let context = ([first.side.label, first.connection.label, first.type == .capture ? "С записью" : "Без записи"] + key.details).joined(separator: " · ")
            let control = peers.filter { $0.mode == .off }, active = peers.filter { [.anc,.transparency,.adaptive].contains($0.mode) }
            let repeats = active.filter { r in r.confirmation == .marked && r.marks.contains { m in [.crackle,.both].contains(m.symptom) && m.kind != .transition && m.excludedReason == nil && m.source == "manual" } }
            if !active.isEmpty && control.isEmpty { lines.append("Нужен контрольный прогон «Выкл.» в тех же условиях (\(context)).") }
            if key.retained != false && key.modeSource == "manual" && repeats.count >= 2 && !control.isEmpty && control.allSatisfy({ $0.confirmation == .silent }) {
                lines.append("\(context): в этой серии треск отмечен при работе с окружающим звуком. В режиме «Выкл.» за \(num(control.reduce(0){$0+$1.observedSeconds})) с ты его не отметил.")
            }
            if repeats.count >= 2 && [.left,.right].contains(first.side) { lines.append("\(context). Повторился односторонний треск. Можно передать наблюдения в сервис.") }
        }
        if confirmed.contains(where: { $0.connection == .disconnected && [.marked,.missed].contains($0.confirmation) }) {
            lines.append("Звук отмечен при вручную указанном отключении Bluetooth на iPhone. Это не исключает связь с другим устройством, если ее не проверяли.")
        }
        lines += ["", "Что попало в запись", "Метки дневника описывают услышанное и не являются результатом анализа аудио.", "", "Что осталось неизвестным", "Причину по этому тесту определить нельзя. Неподтвержденные, пропущенные и неуверенные ответы не входят в расчет частоты."]
        return lines.joined(separator: "\n")
    }
    static func serviceText(_ session: DiagnosticSession) -> String {
        guard session.runs.contains(where: { $0.phase == .saved && $0.confirmation != nil && $0.observedSeconds > 0 }) else { return "Нет подтвержденных наблюдений для отчета." }; var lines: [String] = []; let date = DateFormatter(); date.locale = locale; date.dateStyle = .medium; date.timeZone = TimeZone(identifier: session.timeZoneIdentifier)
        if let m = session.model, !m.isEmpty { lines.append("Модель: \(m).") }; if let f = session.firmware, !f.isEmpty { lines.append("Прошивка: \(f).") }
        for r in session.runs where r.phase == .saved && r.observedSeconds > 0 {
            guard let c = r.confirmation else { continue }; var s = "\(date.string(from:r.createdAt)): \(r.mode.label), \(r.side.label.lowercased()), \(r.connection.label.lowercased()), \(r.type == .observation ? "без записи" : "с записью"), \(num(r.observedSeconds)) с. \(c.label)."
            if c == .marked { for symptom in [Symptom.crackle,.hum,.other] { var a = ObservationStats(); a.add(r,symptom:symptom); if a.seriesCount+a.clicks > 0 { s += " \(symptom.label): \(a.seriesCount) \(plural(a.seriesCount,"серия","серии","серий")), \(a.clicks) \(plural(a.clicks,"щелчок","щелчка","щелчков"))." } } }
            let f = r.conditions
            for (name,value) in [("Помещение",f.room),("После извлечения из кейса",f.timeOutOfCase),("Правая насадка",f.rightTip),("Движение",f.movement),("Вентилятор",f.fan),("Прошивка",f.firmware),("Заметка",f.note)] where !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { s += " \(name): \(value)." }
            for (name,value) in [("Оба наушника надеты",f.bothWorn),("Связь с другими устройствами исключена",f.otherDevicesRuledOut),("Режим сохранился",f.modeRetained)] { if let value { s += " \(name): \(value ? "да" : "нет")." } }; lines.append(s)
        }; if lines.isEmpty { return "Нет подтвержденных наблюдений для отчета." }; lines.append("Прошу проверить наушники в указанных режимах, включая паузы между сериями."); return lines.joined(separator:"\n")
    }
    static func export(_ session: DiagnosticSession, format: ExportFormat, editedText: String? = nil) throws -> Data {
        switch format {
        case .text: return Data((editedText ?? summary(session)).utf8)
        case .json:
            // Do not share device/port IDs, filenames, local app UUIDs or raw routes. Numbers below are ordinal positions within this export.
            let out = ExportJournal(session); let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted,.sortedKeys]; e.dateEncodingStrategy = .iso8601; return try e.encode(out)
        case .csv:
            var rows = [["run","mode","side","connection","experiment","symptom","event","start_s","end_s","incomplete_start","incomplete_end","source","excluded_reason","note","observed_s","confirmation","stop_reason","phase"]]
            for (index,r) in session.runs.enumerated() {
                let run = [String(index+1),r.mode.label,r.side.label,r.connection.label,r.type.rawValue]
                let details = [r.conditions.note, String(r.observedSeconds), r.confirmation?.rawValue ?? "", r.stopReason?.rawValue ?? "", r.phase.rawValue]
                if r.marks.isEmpty { rows.append(run + Array(repeating: "", count: 8) + details) }
                for mark in r.marks {
                    let fields = [mark.symptom.label,mark.kind.rawValue,String(mark.startSec),mark.endSec.map { String($0) } ?? "",
                                  String(mark.incompleteStart),String(mark.incompleteEnd),mark.source,mark.excludedReason ?? ""]
                    rows.append(run + fields + details)
                }
            }; return Data((rows.map { $0.map(csvField).joined(separator:",") }.joined(separator:"\r\n")+"\r\n").utf8)
        }
    }
    static func csvField(_ field: String) -> String {
        let prefix = field.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).first
        let unsafe = prefix.map { "=+-@＝＋－＠".contains($0) } == true || field.first.map { "\t\r\n".contains($0) } == true
        return "\"" + (unsafe ? "'" : "") + field.replacingOccurrences(of:"\"",with:"\"\"") + "\""
    }
}
private struct ExportJournal: Encodable {
    let schemaVersion: Int, createdAt: Date, timeZoneIdentifier: String, appBuild: String, osVersion: String, model: String?, firmware: String?, runs: [ExportRun]
    init(_ s: DiagnosticSession) { schemaVersion = s.schemaVersion; createdAt = s.createdAt; timeZoneIdentifier = s.timeZoneIdentifier; appBuild = s.appBuild; osVersion = s.osVersion; model = s.model; firmware = s.firmware; runs = s.runs.map(ExportRun.init) }
}
private struct ExportRun: Encodable {
    let createdAt: Date, type: ExperimentType, mode: ListeningMode, modeSource: String, side: SymptomSide, connection: ConnectionState
    let plannedSeconds: Int, observedSeconds: Double, phase: ObservationPhase, stopReason: StopReason?, confirmation: Confirmation?, conditions: RunConditions, marks: [ExportMark]
    init(_ r: ObservationRun) { createdAt = r.createdAt; type = r.type; mode = r.mode; modeSource = r.modeSource; side = r.side; connection = r.connection; plannedSeconds = r.plannedSeconds; observedSeconds = r.observedSeconds; phase = r.phase; stopReason = r.stopReason; confirmation = r.confirmation; conditions = r.conditions; marks = r.marks.map(ExportMark.init) }
}
private struct ExportMark: Encodable {
    let symptom: Symptom, kind: MarkKind, startSec: Double, endSec: Double?, incompleteStart: Bool, incompleteEnd: Bool, source: String, excludedReason: String?
    init(_ m: ObservationMark) { symptom = m.symptom; kind = m.kind; startSec = m.startSec; endSec = m.endSec; incompleteStart = m.incompleteStart; incompleteEnd = m.incompleteEnd; source = m.source; excludedReason = m.excludedReason }
}
