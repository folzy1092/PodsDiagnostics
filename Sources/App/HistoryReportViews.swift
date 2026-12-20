import SwiftUI
import UIKit

private func shortDate(_ date: Date) -> String {
    date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Locale(identifier: "ru_RU")))
}

struct DiaryHistoryScreen: View {
    @EnvironmentObject private var diary: DiaryModel
    @State private var mode: ListeningMode?
    @State private var onlyIncomplete = false
    @State private var comparing = false
    @State private var selected: UUID?
    @State private var deletion: UUID?
    var body: some View {
        List {
            Section {
                NavigationLink(value: Destination.audioHistory) { Label("Сохраненные аудиопроверки", systemImage: "waveform") }
            }
            Section("Серии наблюдений") {
                Picker("Режим", selection: $mode) {
                    Text("Все").tag(nil as ListeningMode?)
                    ForEach(ListeningMode.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                }
                Toggle("Есть незавершенный прогон", isOn: $onlyIncomplete)
                if diary.sessions.count > 1 {
                    Button(comparing ? "Отменить сравнение" : "Сравнить две серии") { comparing.toggle(); selected = nil }
                }
                if comparing { Text(selected == nil ? "Выбери первую серию" : "Теперь выбери другую серию").font(.caption) }
            }
            let filtered = diary.sessions.filter { s in
                let visible = s.runs.filter { mode == nil || $0.mode == mode }
                return !visible.isEmpty && (!onlyIncomplete || visible.contains { $0.confirmation == nil || ($0.stopReason != .elapsed && $0.stopReason != .user) })
            }
            if filtered.isEmpty { Text(diary.sessions.isEmpty ? "Пока нет наблюдений. Заверши первый прогон, чтобы вернуться к нему здесь." : "Под эти условия ничего не найдено.").foregroundStyle(.secondary) }
            ForEach(filtered, id: \.id) { s in
                Button {
                    if comparing {
                        if let first = selected, first != s.id {
                            diary.path.append(.compare(first, s.id)); selected = nil; comparing = false
                        } else { selected = s.id }
                    } else { diary.path.append(.result(s.id)) }
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(shortDate(s.createdAt)).font(.headline)
                        Text("Прогонов: \(s.runs.count) · \(uiSeconds(s.runs.reduce(0) { $0 + $1.observedSeconds }))")
                        if let last = s.runs.last {
                            Text([last.mode.label, last.side.label, last.conditions.room].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption)
                        }
                        if s.runs.contains(where: { $0.confirmation == nil }) { Text("Есть прогон без ответа").font(.caption) }
                        if let reason = s.runs.last?.stopReason, reason != .elapsed && reason != .user { Text(reason.label).font(.caption) }
                        if selected == s.id { Label("Первая серия", systemImage: "checkmark") }
                    }
                }
                .swipeActions { Button("Удалить", role: .destructive) { deletion = s.id } }
                .accessibilityAction(named: Text("Удалить серию")) { deletion = s.id }
            }
        }.navigationTitle("История")
        .confirmationDialog("Удалить серию и ее файлы?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), titleVisibility: .visible) {
            Button("Удалить серию", role: .destructive) { if let deletion { diary.delete(deletion) }; deletion = nil }
        }
    }
}

struct ResultScreen: View {
    let id: UUID
    @EnvironmentObject private var diary: DiaryModel
    var body: some View {
        Group {
            if let s = diary.session(id) {
                List {
                    Section("Итог серии") { Text(ReportBuilder.summary(s)).textSelection(.enabled) }
                    Section("Прогоны") {
                        ForEach(s.runs, id: \.id) { run in
                            DisclosureGroup {
                                Text("\(run.side.label) · \(run.connection.label)")
                                Text(run.confirmation?.label ?? "Нет подтверждения")
                                if let reason = run.stopReason { Text(reason.label) }
                                if !run.conditions.note.isEmpty { Text(run.conditions.note) }
                                MarksList(marks: run.marks)
                                if run.phase == .review && run.confirmation == nil {
                                    Button("Проверить и подтвердить результат") { diary.review(run, in: id) }
                                }
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(run.mode.label).font(.headline)
                                    Text(uiSeconds(run.observedSeconds)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Section {
                        Button { diary.path.append(.preparation(id)) } label: { Label("Добавить прогон", systemImage: "plus.circle") }
                        NavigationLink(value: Destination.export(id)) { Label("Отчет и экспорт", systemImage: "square.and.arrow.up") }
                    }
                }
            } else { ContentUnavailableView("Серия не найдена", systemImage: "doc.questionmark") }
        }.navigationTitle("Результат")
    }
}

struct CompareScreen: View {
    let first: UUID
    let second: UUID
    @EnvironmentObject private var diary: DiaryModel
    var body: some View {
        List {
            Section { Text("Сравни режим, сторону, подключение, длительность и помещение. Серии не объединены. Разница сама по себе не устанавливает причину.") }
            ForEach([first, second], id: \.self) { id in
                if let s = diary.session(id) {
                    Section(shortDate(s.createdAt)) {
                        Text(ReportBuilder.summary(s))
                        ForEach(s.runs, id: \.id) { r in
                            Text([r.mode.label, r.side.label, r.connection.label, r.conditions.room, r.conditions.rightTip, uiSeconds(r.observedSeconds)].filter { !$0.isEmpty }.joined(separator: " · "))
                        }
                    }
                }
            }
        }.navigationTitle("Сравнение серий")
    }
}

struct ExportBatch: Identifiable {
    let id = UUID()
    let files: [URL]
    let cleanup: URL?
}

struct SystemShareSheet: UIViewControllerRepresentable {
    let batch: ExportBatch
    let finished: () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: batch.files, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in DispatchQueue.main.async { finished() } }
        return vc
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum ExportFiles {
    static var parent: URL { FileManager.default.temporaryDirectory.appendingPathComponent("PodsShare", isDirectory: true) }
    static func clean(_ dir: URL?) { if let dir { try? FileManager.default.removeItem(at: dir) } }
    static func makeDir() throws -> URL {
        let url = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        return url
    }
}

struct ReportExportScreen: View {
    let id: UUID
    @EnvironmentObject private var diary: DiaryModel
    @State private var bodyText = ""
    @State private var initialized = false
    @State private var json = false
    @State private var csv = false
    @State private var batch: ExportBatch?
    @State private var cleanupURL: URL?
    var body: some View {
        Form {
            Section("Текст для сервиса") {
                TextEditor(text: $bodyText).frame(minHeight: 180).accessibilityLabel("Редактируемый текст отчета")
                Text("Проверь формулировку перед отправкой. Правки меняют текстовый файл, а не сохраненные наблюдения.").font(.caption)
            }
            Section("Список файлов до отправки") {
                Label("Наблюдения.txt · UTF-8", systemImage: "doc.plaintext")
                Toggle("Данные.json · вся серия", isOn: $json)
                Toggle("Метки.csv · прогоны и события", isOn: $csv)
            }
            Section {
                Button { share() } label: { Label("Поделиться выбранными файлами", systemImage: "square.and.arrow.up") }
                .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: { Text("Без аудио. В структурированных файлах могут быть твои заметки. Получателя выберешь в системном меню; можно отменить отправку.") }
        }.navigationTitle("Экспорт")
        .onAppear {
            if !initialized, let s = diary.session(id) {
                bodyText = ReportBuilder.serviceText(s); initialized = true
            }
        }
        .sheet(item: $batch, onDismiss: { ExportFiles.clean(cleanupURL); cleanupURL = nil }) { item in
            SystemShareSheet(batch: item) { batch = nil }
        }
    }

    private func share() {
        guard batch == nil, let s = diary.session(id) else { return }
        var dir: URL?
        do {
            let folder = try ExportFiles.makeDir(); dir = folder
            var choices: [(ExportFormat, String)] = [(.text, "Наблюдения.txt")]
            if json { choices.append((.json, "Данные.json")) }
            if csv { choices.append((.csv, "Метки.csv")) }
            var urls: [URL] = []
            for (format, name) in choices {
                let url = folder.appendingPathComponent(name)
                try ReportBuilder.export(s, format: format, editedText: bodyText).write(to: url, options: [.atomic, .completeFileProtection])
                urls.append(url)
            }
            cleanupURL = folder; batch = ExportBatch(files: urls, cleanup: folder)
        } catch { ExportFiles.clean(dir); diary.problem = IdentifiedMessage(text: "Не удалось создать файлы: " + error.localizedDescription) }
    }
}
