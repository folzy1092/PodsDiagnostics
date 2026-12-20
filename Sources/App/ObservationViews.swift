import SwiftUI
import Combine
import UIKit

private let standardModes: [ListeningMode] = [.off, .anc, .transparency, .off, .anc]
private func nextStandardStep(_ runs: [ObservationRun]) -> Int {
    var matched = 0
    for run in runs where matched < standardModes.count {
        if run.mode == standardModes[matched], run.confirmation != nil,
           run.stopReason == .elapsed, run.plannedSeconds == 60 { matched += 1 }
    }
    return matched
}

struct PrepareScreen: View {
    let id: UUID
    @EnvironmentObject private var diary: DiaryModel
    @State private var mode: ListeningMode = .off
    @State private var side: SymptomSide = .right
    @State private var connection: ConnectionState = .unknown
    @State private var symptom: Symptom = .crackle
    @State private var seconds = 60
    @State private var step: Int? = 0
    @State private var already = false
    @State private var ready = false
    @State private var bothWorn: Bool?
    @State private var modeRetained: Bool?
    @State private var otherDevices: Bool?
    @State private var initialized = false
    @State private var conditions = RunConditions()

    var body: some View {
        Form {
            Section {
                Text("Надень оба наушника, останови музыку и звонки. Найди тихое место, не закрывай сетки и не меняй посадку без отметки.")
                DisclosureGroup("Как выбрать режим") {
                    Text("Переключай режим в Пункте управления или ножкой наушника. Если «Выкл.» скрыт: Настройки → AirPods → Режим прослушивания: выкл. Пункт может быть в «Аудио и маршрутизация». В шумном месте не отключай защиту.")
                    Text("Можно включить беззвучный режим iPhone. Озвучка VoiceOver может влиять на наблюдение.")
                }
            }
            Section("Сценарий") {
                Picker("Шаг", selection: $step) {
                    ForEach(standardModes.indices, id: \.self) { i in Text("\(i + 1)/5 · \(standardModes[i].label)").tag(Optional(i)) }
                    Text("Своя последовательность").tag(nil as Int?)
                }.onChange(of: step) { _, value in
                    if let value { mode = standardModes[value]; seconds = 60 }; ready = false
                }
                Picker("Режим вручную", selection: $mode) {
                    ForEach(ListeningMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }.onChange(of: mode) { _, value in
                    if let i = step, standardModes[i] != value { step = nil }; ready = false
                }
                Picker("Длительность", selection: $seconds) {
                    ForEach([30, 60, 120, 300], id: \.self) { Text("\($0) с").tag($0) }
                }
                Picker("Где слышен звук", selection: $side) {
                    ForEach(SymptomSide.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Подключение к iPhone", selection: $connection) {
                    ForEach(ConnectionState.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            if connection == .disconnected {
                Section("Без подключения") {
                    Text("Сначала выбери режим и проверь звук. Выключи Bluetooth в Настройках iPhone и убедись, что наушники не подключились к соседнему устройству. Если режим неизвестен, выбери «Не проверено». После опыта верни Bluetooth как было.")
                    triChoice("Оба наушника надеты", $bothWorn)
                    triChoice("Режим сохранился", $modeRetained)
                    triChoice("Другие подключения исключены", $otherDevices)
                }
            }
            Section {
                Picker("Вид звука", selection: $symptom) {
                    ForEach(Symptom.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Toggle("Слышно уже при старте", isOn: $already)
                Button { ready.toggle() } label: {
                    Label("Подтверждаю указанные условия", systemImage: ready ? "checkmark.square.fill" : "square")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("p0-confirm")
                .accessibilityValue(ready ? "Подтверждено" : "Не подтверждено")
                .accessibilityAddTraits(ready ? .isSelected : [])
                Button {
                    let actualMode: ListeningMode = connection == .disconnected && modeRetained != true ? .unknown : mode
                    var run = ObservationRun(mode: actualMode, side: side, connection: connection, plannedSeconds: seconds)
                    run.conditions = conditions
                    run.conditions.modeRetained = nil
                    run.conditions.otherDevicesRuledOut = nil
                    run.conditions.bothWorn = nil
                    if connection == .disconnected {
                        run.conditions.bothWorn = bothWorn; run.conditions.modeRetained = modeRetained
                        run.conditions.otherDevicesRuledOut = otherDevices
                    }
                    diary.start(run, in: id, initial: already ? symptom : nil, selected: symptom, step: step)
                } label: { Label("Начать наблюдение", systemImage: "play.fill").font(.headline) }
                .disabled(!ready || !diary.storageReady).accessibilityIdentifier("p0-begin")
            } footer: { Text("Сначала 5 с на стабилизацию, затем таймер. Режим не проверяется автоматически. При редком звуке попробуй 120 с или повтори шаги в обратном порядке.") }
            Section { DisclosureGroup("Добавить условия") { ConditionFields(conditions: $conditions) } }
        }
        .navigationTitle("Подготовка")
        .onChange(of: conditions) { ready = false }
        .onChange(of: already) { ready = false }
        .onChange(of: symptom) { ready = false }
        .onChange(of: side) { ready = false }
        .onChange(of: connection) { ready = false }
        .onChange(of: seconds) { ready = false }
        .onChange(of: bothWorn) { ready = false }
        .onChange(of: modeRetained) { ready = false }
        .onChange(of: otherDevices) { ready = false }
        .onAppear {
            guard !initialized else { return }; initialized = true
            if let copy = diary.takeRepeatDraft(for: id) {
                step = nil; mode = copy.mode; side = copy.side; connection = copy.connection
                seconds = copy.plannedSeconds; conditions = copy.conditions; symptom = diary.selection
                modeRetained = copy.conditions.modeRetained; otherDevices = copy.conditions.otherDevicesRuledOut
                bothWorn = copy.conditions.bothWorn; return
            }
            let idx = nextStandardStep(diary.session(id)?.runs ?? [])
            step = idx < standardModes.count ? idx : nil
            mode = step.map { standardModes[$0] } ?? .unknown
        }
    }

    private func triChoice(_ title: String, _ value: Binding<Bool?>) -> some View {
        Picker(title, selection: value) {
            Text("Не проверено").tag(nil as Bool?)
            Text("Да").tag(Optional(true)); Text("Нет").tag(Optional(false))
        }
    }
}

struct ConditionFields: View {
    @Binding var conditions: RunConditions
    var body: some View {
        TextField("Помещение", text: $conditions.room)
        TextField("Время после извлечения из кейса", text: $conditions.timeOutOfCase)
        TextField("Размер насадки справа", text: $conditions.rightTip)
        TextField("Движение", text: $conditions.movement)
        TextField("Был ли вентилятор", text: $conditions.fan)
        TextField("Версия прошивки со слов пользователя", text: $conditions.firmware)
        TextField("Заметка", text: $conditions.note, axis: .vertical)
    }
}

/// Touch-down instead of touch-up. The alternate action is the same command for VoiceOver,
/// keyboards and Switch Control. Minimum target size remains stable across mark boundaries.
struct BoundaryControl: View {
    let title: String
    let icon: String
    let active: Bool
    let disabled: Bool
    var identifier: String? = nil
    let action: (Double?) -> Void
    var body: some View {
        Label(title, systemImage: icon).font(.title2.bold())
            .frame(maxWidth: .infinity, minHeight: 82)
            .foregroundStyle(.white)
            .background((active ? Color(red: 0.53, green: 0.25, blue: 0.05) : Color(red: 0.12, green: 0.30, blue: 0.56)).opacity(disabled ? 0.55 : 1), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityHidden(true)
            .overlay {
                TouchDownTarget(title: title, disabled: disabled, identifier: identifier, action: action)
            }
    }
}

/// No gesture on touch-up; an accessibility activation does not synthesize a second
/// tap. One continuous touch (including a drag out/in) is exactly one command.
private struct TouchDownTarget: UIViewRepresentable {
    let title: String, disabled: Bool
    var identifier: String? = nil
    let action: (Double?) -> Void
    func makeUIView(context: Context) -> MarkTarget { MarkTarget() }
    func updateUIView(_ target: MarkTarget, context: Context) {
        target.isAccessibilityElement = true
        target.accessibilityTraits = disabled ? [.button, .notEnabled] : [.button]
        target.accessibilityLabel = title
        target.accessibilityIdentifier = identifier
        target.accessibilityHint = "Фиксирует время касания"
        target.isEnabled = !disabled
        target.invoke = action
    }
    final class MarkTarget: UIControl {
        var invoke: ((Double?) -> Void)?
        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard isEnabled else { return false }
            invoke?(touch.timestamp)
            return true
        }
        override func accessibilityActivate() -> Bool {
            guard isEnabled else { return false }; invoke?(nil); return true
        }
        override var canBecomeFocused: Bool { isEnabled }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if isEnabled, presses.contains(where: { $0.type == .select || $0.key?.keyCode == .keyboardSpacebar || $0.key?.keyCode == .keyboardReturnOrEnter }) {
                invoke?(nil)
            } else { super.pressesBegan(presses, with: event) }
        }
    }
}

struct ObservationScreen: View {
    let id: UUID
    @EnvironmentObject private var diary: DiaryModel
    @State private var symptom: Symptom = .crackle
    private let updates = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    var body: some View {
        Group {
            if let e = diary.engine {
                if e.phase == .review || e.phase == .saved { ReviewScreen(id: id, initialConditions: e.run.conditions) }
                else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if let i = diary.step { Text("Шаг \(i + 1) из 5").font(.caption) }
                            Text("\(e.run.mode.label) · \(e.run.side.label)").font(.headline)
                            Text(e.phase == .stabilizing ? "Стабилизация" : "До конца наблюдения").foregroundStyle(.secondary)
                            Text(uiSeconds(e.remainingSeconds)).font(.system(.largeTitle, design: .rounded).bold()).monospacedDigit()
                                .accessibilityLabel("Осталось " + uiSeconds(e.remainingSeconds))
                            Picker("Вид звука", selection: $symptom) {
                                ForEach(Symptom.allCases, id: \.self) { Text($0.label).tag($0) }
                            }.pickerStyle(.menu)
                            BoundaryControl(title: e.isOpen(symptom) ? "Затихло" : "Слышу " + verbObject(symptom),
                                            icon: e.isOpen(symptom) ? "stop.fill" : "waveform",
                                            active: e.isOpen(symptom), disabled: e.phase != .observing, identifier: "p0-mark") { timestamp in
                                diary.event { $0.toggle(symptom, atUptime: timestamp) }
                            }
                            if e.phase == .observing && !e.isOpen(symptom) {
                                Button("Было слышно с начала отсчета и слышно сейчас") {
                                    diary.event { $0.alreadyAtObservationStart(symptom) }
                                }
                            }
                            Text("Один щелчок").padding(.horizontal).frame(minHeight: 44)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
                                .overlay { TouchDownTarget(title: "Один щелчок", disabled: e.phase != .observing) { timestamp in diary.event { $0.click(symptom, atUptime: timestamp) } } }
                            HStack {
                                Button("Отменить метку") { diary.event { $0.undo() } }.disabled(!e.canUndo)
                                Spacer(); Button("Завершить") { diary.stop(.user) }.accessibilityIdentifier("p0-finish")
                            }
                            Menu("Условия изменились") {
                                Button("Режим изменился") { diary.stop(.modeChanged) }
                                Button("Снял наушник") { diary.stop(.removed) }
                            }
                            Divider()
                            MarksList(marks: e.run.marks)
                        }.padding()
                    }
                }
            } else { ContentUnavailableView("Прогон закрыт", systemImage: "timer") }
        }
        .navigationTitle(diary.engine?.phase == .review ? "Проверка отметок" : "Наблюдение")
        .navigationBarTitleDisplayMode(.inline).navigationBarBackButtonHidden(diary.engine != nil)
        .onAppear { symptom = diary.selection }
        .onReceive(updates) { _ in diary.tick() }
    }

    private func verbObject(_ s: Symptom) -> String {
        switch s { case .crackle: "треск"; case .hum: "гул"; case .both: "оба звука"; case .other: "другой звук" }
    }
}

struct MarksList: View {
    let marks: [ObservationMark]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Шкала событий").font(.headline)
            if marks.isEmpty { Text("Меток пока нет").foregroundStyle(.secondary) }
            ForEach(marks, id: \.id) { m in
                Text(label(m)).font(.subheadline).monospacedDigit()
            }
        }
    }

    private func label(_ m: ObservationMark) -> String {
        let start = uiSeconds(m.startSec)
        switch m.kind {
        case .transition: return "Переход · \(m.symptom.label) · \(start)"
        case .click: return "Щелчок · \(m.symptom.label) · \(start)"
        case .series:
            let left = m.incompleteStart ? "уже слышно на старте" : start
            let right = m.endSec.map(uiSeconds) ?? "еще слышно"
            return "\(m.symptom.label): \(left) → \(right)" + (m.incompleteEnd ? " · конец неполный" : "")
        }
    }
}

private struct ReviewScreen: View {
    let id: UUID
    @EnvironmentObject private var diary: DiaryModel
    @State private var confirmation: Confirmation?
    @State private var conditions: RunConditions
    @State private var clear = false
    init(id: UUID, initialConditions: RunConditions) { self.id = id; _conditions = State(initialValue: initialConditions) }

    var body: some View {
        Form {
            if let run = diary.engine?.run {
                Section("Прогон остановлен") {
                    Text("\(run.mode.label) · \(uiSeconds(run.observedSeconds))")
                    if let reason = run.stopReason { Text(reason.label).foregroundStyle(.secondary) }
                    if diary.pausedBySystem {
                        Text("Пока приложение было перекрыто, таймер не шел. Проверь режим и посадку. Если условия сохранились, начни новый прогон с ними после сохранения.")
                    }
                    if run.connection == .disconnected { Text("Верни Bluetooth в исходное состояние после проверки.") }
                }
                Section("Что ты слышал?") {
                    ForEach(Confirmation.allCases, id: \.self) { choice in
                        Button { confirmation = choice } label: {
                            HStack { Text(choice.label); Spacer(); if confirmation == choice { Image(systemName: "checkmark") } }
                        }.accessibilityAddTraits(confirmation == choice ? .isSelected : [])
                    }
                    let hasManual = run.marks.contains { $0.kind != .transition && $0.source == "manual" && $0.excludedReason == nil }
                    if let confirmation, (confirmation == .silent && hasManual) || (confirmation == .marked && !hasManual) {
                        Text("Ответ расходится с метками. Выбери другой ответ или исправь ошибочные метки.").foregroundStyle(.secondary)
                    }
                }
                Section {
                    MarksList(marks: run.marks)
                    if !run.marks.isEmpty {
                        Button("Отменить последнюю границу") { diary.event { $0.undo() } }.disabled(diary.engine?.canUndo != true)
                        Button("Убрать все метки", role: .destructive) { clear = true }
                    }
                }
                Section { DisclosureGroup("Условия и заметка") { ConditionFields(conditions: $conditions) } }
                Section {
                    Button("Сохранить ответ") { if let confirmation { diary.finish(id: id, confirmation: confirmation, conditions: conditions) } }
                        .disabled(confirmation == nil)
                    Button("Оставить без ответа") { diary.finishWithoutAnswer(id: id, conditions: conditions) }.accessibilityIdentifier("p0-save-unanswered")
                    if diary.pausedBySystem {
                        Button("Условия те же: сохранить и подготовить новый прогон") {
                            if let confirmation { diary.finish(id: id, confirmation: confirmation, conditions: conditions, repeatSame: true) }
                            else { diary.finishWithoutAnswer(id: id, conditions: conditions, repeatSame: true) }
                        }
                    }
                } footer: { Text("Без ответа прогон останется в истории, но не будет считаться тишиной.") }
            }
        }.confirmationDialog("Убрать метки этого прогона? Время наблюдения сохранится.", isPresented: $clear, titleVisibility: .visible) {
            Button("Убрать метки", role: .destructive) { diary.event { $0.clearMarksForReview() } }
        }
    }
}
