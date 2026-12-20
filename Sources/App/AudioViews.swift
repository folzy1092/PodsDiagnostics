import SwiftUI
import UIKit

private let micChoices = ["Не проверено", "Автоматически", "Всегда правый", "Всегда левый"]

struct CaptureScreen: View {
    @EnvironmentObject private var audio: PodsAudioController
    @EnvironmentObject private var diary: DiaryModel
    @Environment(\.openURL) private var openURL
    @State private var input: AudioInputChoice = .bluetooth
    @State private var mode: ListeningMode = .unknown
    @State private var side: SymptomSide = .right
    @State private var reported = micChoices[0]
    @State private var original = micChoices[0]
    @State private var conditions = ""
    @AppStorage("pods.manualMicReminder") private var reminder = ""
    @State private var confirmDiscard = false
    @State private var kept = false
    @State private var hideNoise = true
    @State private var thresholdDB = 10.0
    @State private var share: ExportBatch?
    @State private var shareDir: URL?

    var body: some View {
        List {
            Section {
                Text("Микрофон может записать голоса рядом. Этот вход не является внутренним микрофоном шумоподавления. Включение записи может поменять профиль Bluetooth.")
                if !audio.isBusy && audio.phase != .review { setup }
            }
            if audio.isBusy || audio.phase == .review || !audio.routeText.isEmpty {
                Section("Фактическое состояние") {
                    Text(audio.status)
                    if audio.phase == .review {
                        if let route = audio.verifiedCaptureRoute {
                            Text("Источник WAV подтвержден на первом буфере. Вход: " + route.inputs.joined(separator: ", ") + ". Выход: " + route.outputs.joined(separator: ", ")).font(.footnote)
                        } else { Text("Источник WAV не проверен.").font(.footnote) }
                        if !audio.routeText.isEmpty { Text("Последнее событие маршрута (не источник WAV): " + audio.routeText).font(.caption) }
                    } else if !audio.routeText.isEmpty { Text(audio.routeText).font(.footnote).textSelection(.enabled) }
                    if audio.phase == .recording || audio.phase == .calibration {
                        Text(audio.phase == .calibration ? "Калибровка тишины" : "Идет запись").font(.headline)
                        Text("Время файла: " + uiSeconds(audio.elapsed)).monospacedDigit()
                        Text("Цифровой уровень: \(audio.rmsDB, specifier: "%.1f") dBFS")
                        ProgressView(value: max(0, min(120, audio.rmsDB + 120)), total: 120).accessibilityHidden(true)
                    }
                    if audio.phase == .recording {
                        let open = audio.marks.contains { $0.kind == .series && $0.end == nil }
                        BoundaryControl(title: open ? "Затихло" : "Слышу звук", icon: "waveform", active: open, disabled: false) { _ in audio.markBoundary() }
                        Button("Один щелчок") { audio.markClick() }
                        Button("Отметить помеху") { audio.markNoise() }
                    }
                    if audio.isBusy {
                        Button(role: .destructive) { audio.stop() } label: { Label("Стоп", systemImage: "stop.fill").font(.headline) }
                            .disabled(audio.phase == .stopping)
                    }
                }
            } else if !audio.status.isEmpty { Text(audio.status) }
            if audio.permissionDenied {
                Section {
                    Text("Доступ к микрофону можно изменить в настройках. Дневнику разрешение не нужно.")
                    Button("Открыть настройки приложения") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
            if audio.phase == .review {
                Text(audio.synchronizationExact ? "Метки привязаны к часам первого аудиобуфера." : "Синхронизация приблизительная.")
                if let result = audio.analysis { AnalysisSections(result: result, marks: audio.marks, parameters: audio.detector, hideNoise: $hideNoise, saved: kept) }
                Section {
                    if audio.reviewURL != nil {
                        Button(kept ? "Запись сохранена в истории" : "Оставить WAV и результаты на iPhone") {
                            do { _ = try audio.keepRecording(hideNoise: hideNoise); kept = true }
                            catch { diary.problem = IdentifiedMessage(text: error.localizedDescription) }
                        }.disabled(kept || audio.analysis == nil)
                        if !kept {
                            Stepper("Порог импульса: \(Int(thresholdDB)) дБ", value: $thresholdDB, in: 6...30, step: 1)
                            Button("Пересчитать с этим порогом") { audio.reanalyze(thresholdDB: thresholdDB) }
                                .disabled(audio.analysis == nil)
                        }
                    }
                    Button(kept ? "Закрыть результат" : "Удалить временную попытку", role: kept ? nil : .destructive) {
                        if kept { audio.discard(); kept = false } else { confirmDiscard = true }
                    }
                } header: { Text("Решение о записи") } footer: { Text("Звук не сохраняется в истории без твоего выбора. Сохраненные файлы можно отдельно удалить или экспортировать.") }
            }
            if audio.hasRouteLog && !audio.isBusy {
                Section {
                    Button { exportRoute() } label: { Label("Поделиться протоколом маршрута", systemImage: "square.and.arrow.up") }
                } footer: { Text("Один файл: Маршрут.json. Только технические свойства и события, без WAV и имен устройств.") }
            }
            if !reminder.isEmpty { RestoreMicRow() }
            if !audio.isBusy {
                Section {
                    Button("Перейти к тесту без записи") { audio.discard(); diary.newTest() }
                        .disabled(!diary.storageReady || (audio.reviewURL != nil && !kept))
                    NavigationLink(value: Destination.audioHistory) { Text("Сохраненные аудиопроверки") }
                        .disabled(audio.reviewURL != nil && !kept)
                }
            }
        }
        .navigationTitle("Запись и спектр")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(audio.isBusy || (audio.reviewURL != nil && !kept))
        .onAppear { kept = audio.reportURL != nil }
        .onDisappear {
            // Unexpected navigation must release the microphone, but not silently delete
            // an unsaved review. Normal navigation is locked until the explicit decision.
            if audio.isBusy { audio.stop() } else if kept { audio.discard() }
        }
        .sheet(item: $share, onDismiss: { ExportFiles.clean(shareDir); shareDir = nil }) { item in
            SystemShareSheet(batch: item) { share = nil }
        }
        .confirmationDialog("Удалить несохраненную попытку?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { audio.discard(); kept = false }
        }
    }

    @ViewBuilder private var setup: some View {
        Picker("Запросить вход", selection: $input) {
            ForEach(AudioInputChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if input == .highQuality {
            Text("Расширенный профиль зависит от системы, региона и наушников. Запрошенное качество не равно подтвержденному.").font(.caption)
        } else if input == .phone {
            Text("Для записи микрофоном iPhone не прижимай устройства друг к другу и не закрывай сетки. Если вынул наушник, отметь изменение посадки. Отсутствие звука снаружи малоинформативно.").font(.caption)
        }
        Picker("Режим вручную", selection: $mode) {
            ForEach(ListeningMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        Picker("Сторона симптома", selection: $side) {
            ForEach(SymptomSide.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        if input != .phone {
            DisclosureGroup("Сравнить голосовые входы") {
                Text("В Настройки → AirPods → Микрофон (или «Звук и его источники») выбери «Всегда правый», затем повтори слева в том же месте. Приложение не определяет и не меняет сторону микрофона.")
                Picker("Исходная настройка", selection: $original) { ForEach(micChoices, id: \.self) { Text($0) } }
                Picker("Сторона по выбору пользователя", selection: $reported) { ForEach(micChoices, id: \.self) { Text($0) } }
                Button("Я изменил настройку: напомнить вернуть") { reminder = original }
            }
        }
        TextField("Помещение, насадка, посадка, помехи", text: $conditions, axis: .vertical)
        Button { start(probe: true) } label: { Label("Проверить фактический вход", systemImage: "list.bullet.rectangle") }
        Button { start(probe: false) } label: { Label("Начать запись", systemImage: "mic.fill").font(.headline) }
        Text("5 с тишины для калибровки, затем до 60 с записи. Проверку можно остановить в любой момент. Сравнение уровней разных профилей недостоверно.").font(.caption)
    }

    private func start(probe: Bool) {
        audio.context = AudioCaptureContext(mode: mode.label, symptomSide: side.label,
            reportedMicSide: input == .phone ? "Не применяется" : reported,
            originalMicSetting: input == .phone ? "Не применяется" : original, conditions: conditions)
        if input != .phone, reported != micChoices[0], reported != original { reminder = original }
        kept = false; thresholdDB = 10; hideNoise = true; audio.startCapture(input, probeOnly: probe)
    }

    private func exportRoute() {
        var folder: URL?, source: URL?
        do {
            let temp = try audio.exportRoute(); source = temp
            let dir = try ExportFiles.makeDir(); folder = dir
            let out = dir.appendingPathComponent("Маршрут.json")
            try FileManager.default.copyItem(at: temp, to: out)
            ExportFiles.clean(source); shareDir = dir; share = ExportBatch(files: [out], cleanup: dir)
        } catch { ExportFiles.clean(source); ExportFiles.clean(folder); diary.problem = IdentifiedMessage(text: error.localizedDescription) }
    }
}

struct RestoreMicRow: View {
    @AppStorage("pods.manualMicReminder") private var reminder = ""
    var body: some View {
        if !reminder.isEmpty {
            Section("Верни настройку микрофона") {
                Text("После проверки открой Настройки → AirPods → Микрофон. Исходная настройка со слов пользователя: " + reminder + ".")
                Button("Настройку проверил") { reminder = "" }
            }
        }
    }
}

struct ChannelsScreen: View {
    @EnvironmentObject private var audio: PodsAudioController
    @State private var side: ToneSide = .left
    @State private var kind: ToneKind = .hz440
    @State private var ready = false
    var body: some View {
        Form {
            Section("Перед началом") {
                Text("В тихом месте уменьши системную громкость до минимума. Проверь баланс, пространственное аудио и моно в настройках. Приложение не поднимает громкость. При дискомфорте нажми «Стоп».")
                Toggle("Громкость снижена, наушники надеты", isOn: $ready).disabled(audio.isBusy)
                Button("Проверить выбранный выход без звука") { audio.prepareToneRoute() }
                    .disabled(!ready || audio.isBusy)
                if let name = audio.pendingToneOutputName {
                    Text("Это твои надетые наушники: " + name + "? Название видно только здесь.")
                    Button("Да, это мои надетые наушники") { audio.confirmToneRoute(true) }
                    Button("Нет или не уверен") { audio.confirmToneRoute(false) }
                }
                if audio.toneRouteConfirmed { Label("Выход подтвержден тобой", systemImage: "headphones") }
                Picker("Канал", selection: $side) { ForEach(ToneSide.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .disabled(audio.isBusy)
                Button("Проба: 440 Гц · 0,5 с") { audio.play(.probe, side: side) }
                    .disabled(!ready || audio.isBusy || !audio.toneRouteConfirmed)
                if audio.probeSide == side && audio.confirmedSide != side && !audio.isBusy {
                    Text("Где ты слышал пробный тон?")
                    Button("В выбранном наушнике") { audio.confirmProbe(true) }
                    Button("В другом месте или не уверен") { audio.confirmProbe(false) }
                }
            }
            if audio.confirmedSide == side {
                Section("Выбранный канал подтвержден тобой") {
                    Picker("Сигнал", selection: $kind) {
                        ForEach(ToneKind.allCases.filter { $0 != .probe }, id: \.self) { Text($0.rawValue).tag($0) }
                    }.disabled(audio.isBusy)
                    Button(kind == .sweep ? "Запустить проход · 8 с" : "Запустить тон · 0,5 с") { audio.play(kind, side: side) }
                        .disabled(audio.isBusy || !ready || !audio.toneRouteConfirmed)
                    if audio.phase == .playing && kind == .sweep { Button("Слышу дребезг") { audio.markRattle() } }
                }
            }
            Section("Маршрут и результат") {
                Text(audio.status)
                if !audio.routeText.isEmpty { Text(audio.routeText).textSelection(.enabled) }
                if !audio.rattleTimes.isEmpty {
                    Text("Дребезг отмечен: " + audio.rattleTimes.map(uiSeconds).joined(separator: ", ") + " от начала прохода.")
                }
                Text("Это субъективная проверка каналов, не измерение АЧХ. Метка во время прохода приблизительна из-за задержки Bluetooth и реакции. Не усиливай неслышимые участки.").font(.footnote)
            }
        }
        .safeAreaInset(edge: .bottom) {
            Button(role: .destructive) { audio.stop() } label: {
                Label("Стоп", systemImage: "stop.fill").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).tint(.red).padding().background(.bar)
        }
        .navigationTitle("Проверка каналов").navigationBarTitleDisplayMode(.inline)
        .onAppear { audio.resetToneCheck() }
        .onChange(of: ready) { if !ready { audio.resetToneCheck() } }
        .onChange(of: side) { audio.resetToneCheck() }
        .onDisappear { audio.resetToneCheck() }
    }
}
