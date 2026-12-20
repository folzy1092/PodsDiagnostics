import SwiftUI

struct AudioLibraryScreen: View {
    @EnvironmentObject private var audio: PodsAudioController
    @EnvironmentObject private var diary: DiaryModel
    @State private var comparing = false
    @State private var first: SavedAudioCapture?
    @State private var pair: AudioPair?
    @State private var recordings: [SavedAudioCapture] = []
    @State private var selected: SavedAudioCapture?
    @State private var target: SavedAudioCapture?
    @State private var summaryTarget: SavedAudioCapture?
    @State private var errorText: String?
    var body: some View {
        List {
            if let errorText {
                Text(errorText); Button("Повторить") { reload() }
            } else if recordings.isEmpty {
                ContentUnavailableView("Нет сохраненных аудиопроверок", systemImage: "waveform", description: Text("После проверки записи выбери, сохранять ли ее. Ничего не записывается автоматически."))
            }
            if recordings.count > 1 {
                Button(comparing ? "Отменить сравнение" : "Сравнить две аудиопроверки") { comparing.toggle(); first = nil }
                if comparing { Text(first == nil ? "Выбери первую проверку" : "Выбери вторую проверку").font(.caption) }
            }
            ForEach(recordings) { entry in
                Button {
                    if comparing {
                        if let previous = first, previous.id != entry.id {
                            pair = AudioPair(first: previous, second: entry); first = nil; comparing = false
                        } else { first = entry }
                    } else { selected = entry }
                } label: {
                    VStack(alignment: .leading) {
                        Text(entry.date.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                        Text(first?.id == entry.id ? "Первая проверка для сравнения" : (entry.hasWAV ? "Протокол и WAV" : "Только протокол, WAV удален")).font(.caption)
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Удалить все", role: .destructive) { target = entry }
                    if entry.hasWAV { Button("Убрать WAV") { summaryTarget = entry }.tint(.orange) }
                }
                .contextMenu {
                    if entry.hasWAV { Button("Удалить только WAV, оставить протокол") { summaryTarget = entry } }
                    Button("Удалить попытку целиком", role: .destructive) { target = entry }
                }
                .accessibilityAction(named: Text("Удалить попытку")) { target = entry }
            }
        }
        .navigationTitle("Аудиопроверки")
        .onAppear { reload() }
        .sheet(item: $selected, onDismiss: { reload() }) { entry in
            SavedCaptureDetail(entry: entry)
        }
        .sheet(item: $pair) { pair in AudioArchiveComparison(pair: pair) }
        .confirmationDialog("Удалить только WAV и оставить протокол?", isPresented: Binding(get: { summaryTarget != nil }, set: { if !$0 { summaryTarget = nil } }), titleVisibility: .visible) {
            Button("Убрать только звук", role: .destructive) {
                if let summaryTarget {
                    do { try audio.deleteSavedAudioKeepingSummary(summaryTarget); reload() } catch { diary.problem = IdentifiedMessage(text: error.localizedDescription) }
                }
                summaryTarget = nil
            }
        }
        .confirmationDialog("Удалить WAV и результаты этой проверки?", isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }), titleVisibility: .visible) {
            Button("Удалить попытку", role: .destructive) {
                if let target {
                    do { try audio.deleteSaved(target); reload() } catch { diary.problem = IdentifiedMessage(text: error.localizedDescription) }
                }
                target = nil
            }
        }
    }

    private func reload() {
        do { recordings = try audio.savedCaptures(); errorText = nil }
        catch { errorText = "Не удалось открыть историю: " + error.localizedDescription }
    }
}

private struct SavedCaptureDetail: View {
    let entry: SavedAudioCapture
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var diary: DiaryModel
    @State private var referenceSessionID: UUID?
    @State private var referenceRunID: UUID?
    @State private var raw = ""
    @State private var summary = ""
    @State private var withAudio = false
    @State private var warning = false
    @State private var errorMessage: IdentifiedMessage?
    @State private var share: ExportBatch?
    @State private var cleanupURL: URL?
    var body: some View {
        NavigationStack {
            List {
                Section("Сохраненный результат") {
                    Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                    if !summary.isEmpty { Text(summary) }
                    if !raw.isEmpty {
                        DisclosureGroup("Показать технические данные") { Text(raw).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                }
                if !diary.sessions.isEmpty {
                    Section {
                        DisclosureGroup("Сопоставить с наблюдением без записи") {
                            Picker("Серия дневника", selection: $referenceSessionID) {
                                Text("Не выбрана").tag(nil as UUID?)
                                ForEach(diary.sessions, id: \.id) { session in
                                    Text(session.createdAt.formatted(date: .abbreviated, time: .shortened)).tag(Optional(session.id))
                                }
                            }.onChange(of: referenceSessionID) { _,_ in referenceRunID = nil }
                            if let id = referenceSessionID, let s = diary.session(id) {
                                Picker("Прогон без захвата", selection: $referenceRunID) {
                                    Text("Не выбран").tag(nil as UUID?)
                                    ForEach(s.runs, id: \.id) { run in
                                        Text(run.createdAt.formatted(date: .omitted, time: .standard) + " · " + run.mode.label + " · " + uiSeconds(run.observedSeconds)).tag(Optional(run.id))
                                    }
                                }
                                if let chosen = s.runs.first(where: { $0.id == referenceRunID }) {
                                    Text("Без записи: " + [chosen.mode.label, chosen.side.label, chosen.connection.label, chosen.conditions.room, chosen.conditions.rightTip].filter { !$0.isEmpty }.joined(separator: " · "))
                                    let answer = chosen.confirmation?.label ?? "Нет подтверждения"
                                    Text(verbatim: "Наблюдал: \(uiSeconds(chosen.observedSeconds)). \(answer). Меток: \(chosen.marks.count)")
                                    Text("С записью: " + summary)
                                    Text("Не складывай эти результаты: включение записи могло изменить профиль Bluetooth. Ноль меток в WAV не означает тишину.").font(.caption)
                                }
                            }
                        }
                    }
                }
                Section {
                    Label("Протокол.json", systemImage: "doc.text")
                    if entry.hasWAV { Toggle("Добавить Запись.wav", isOn: $withAudio) }
                    else { Text("WAV удален, сохранен только протокол.").foregroundStyle(.secondary) }
                    Button { if withAudio { warning = true } else { send() } } label: { Label("Поделиться", systemImage: "square.and.arrow.up") }
                } header: { Text("Файлы для экспорта") } footer: { Text("Звук выключен по умолчанию. Проверь свои поля и заметки в протоколе перед отправкой.") }
            }
            .navigationTitle("Аудиопроверка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
        .task {
            do {
                let contents = try await Task.detached(priority: .utility) { try Self.readReport(entry.metadataURL) }.value
                summary = contents.0; raw = contents.1
            } catch { errorMessage = IdentifiedMessage(text: error.localizedDescription) }
        }
        .confirmationDialog("Поделиться записью окружающего звука?", isPresented: $warning, titleVisibility: .visible) {
            Button("Включить WAV и выбрать получателя") { send() }
        } message: { Text("В записи могут быть чужие голоса. Файлы: Протокол.json и Запись.wav.") }
        .sheet(item: $share, onDismiss: { ExportFiles.clean(cleanupURL); cleanupURL = nil }) { item in
            SystemShareSheet(batch: item) { share = nil }
        }
        .alert(item: $errorMessage) { item in Alert(title: Text("Файл недоступен"), message: Text(item.text)) }
    }

    nonisolated fileprivate static func readReport(_ url: URL) throws -> (String,String) {
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data)
        let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        guard let decoded = String(data: pretty, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        let dict = object as? [String: Any] ?? [:], context = dict["context"] as? [String: Any] ?? [:]
        var parts = [("Режим", "mode"), ("Сторона симптома", "symptomSide"), ("Микрофон со слов пользователя", "reportedMicSide"), ("Условия", "conditions")].compactMap { (label, key) -> String? in
            guard let s = context[key] as? String, !s.isEmpty else { return nil }; return label + ": " + s
        }
        if let duration = dict["duration"] as? Double { parts.append("Длительность файла: " + uiSeconds(duration)) }
        if let rate = dict["sampleRate"] as? Double { parts.append("Частота дискретизации: " + String(Int(rate)) + " Гц") }
        let verified = (dict["verifiedCaptureRoute"] as? [String:Any]) ??
            (dict["routeEvents"] as? [[String:Any]])?.first { $0["event"] as? String == "Первый буфер: фактический вход подтвержден" }
        if let route = verified, let inputs = route["inputs"] as? [String], let outputs = route["outputs"] as? [String] {
            parts.append("Подтверждено на первом буфере. Вход: " + inputs.joined(separator: ", ") + ". Выход: " + outputs.joined(separator: ", "))
        } else { parts.append("Маршрут записи не подтвержден. Последующие события не определяют источник WAV.") }
        if let marks = dict["marks"] as? [[String: Any]] { parts.append("Ручных меток (включая помехи): " + String(marks.count)) }
        if let filtered = dict["hideNoise"] as? Bool {
            parts.append(filtered ? "Пики рядом с помехами исключены" : "Пики рядом с помехами учтены")
        }
        if let channels = dict["summaries"] as? [[String: Any]] {
            for (i,c) in channels.enumerated() {
                let peaks = (c["candidatePeaks"] as? [Double])?.count ?? 0
                parts.append("Канал " + String(i+1) + ": возможных импульсов " + String(peaks))
                if let matches = c["matches"] as? [String:Int] {
                    if let excluded = matches["excludedMarks"], excluded > 0 {
                        parts.append("В пропусках или за границами записи: " + String(excluded))
                    }
                    parts.append("Совпавших меток: " + String(matches["matchedMarks"] ?? 0) + ", без совпадений: " + String(matches["unmatchedMarks"] ?? 0))
                }
            }
        }
        let preview = String(decoded.prefix(18000)) + (decoded.count > 18000 ? "\n… Полный протокол доступен в JSON." : "")
        return (parts.joined(separator: "\n"), preview)
    }

    private func send() {
        var temp: URL?
        do {
            let folder = try ExportFiles.makeDir(); temp = folder
            let meta = folder.appendingPathComponent("Протокол.json")
            try FileManager.default.copyItem(at: entry.metadataURL, to: meta)
            var files = [meta]
            if withAudio {
                let wav = folder.appendingPathComponent("Запись.wav")
                try FileManager.default.copyItem(at: entry.wavURL, to: wav); files.append(wav)
            }
            cleanupURL = folder; share = ExportBatch(files: files, cleanup: folder)
        } catch { ExportFiles.clean(temp); errorMessage = IdentifiedMessage(text: error.localizedDescription) }
    }
}


private struct AudioPair: Identifiable {
    let id = UUID()
    let first: SavedAudioCapture, second: SavedAudioCapture
}

private struct AudioArchiveComparison: View {
    let pair: AudioPair
    @Environment(\.dismiss) private var dismiss
    @State private var sections: [String] = []
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Сравни размещение, голосовой вход, режим и длительность. Автоусиление и профиль записи могут отличаться даже у тех же наушников. Абсолютные уровни между файлами не сравниваются.")
                }
                ForEach(sections.indices, id: \.self) { i in Section(i == 0 ? "Первая проверка" : "Вторая проверка") { Text(sections[i]) } }
            }
            .navigationTitle("Сравнение записей")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }.task {
            sections = await Task.detached(priority: .utility) {
                [pair.first, pair.second].map { entry in
                    do { return try SavedCaptureDetail.readReport(entry.metadataURL).0 }
                    catch { return "Не удалось открыть протокол: " + error.localizedDescription }
                }
            }.value
        }
    }
}
