import Foundation

enum StoreError: LocalizedError {
    case newerSchema, idMismatch
    var errorDescription: String? { switch self { case .newerSchema: return "Эта версия приложения не читает новый формат дневника. Оригинал сохранен."; case .idMismatch: return "Идентификатор записи не совпадает. Оригинал сохранен." } }
}
/// All access is synchronous on the coordinator's serial context. Audio callbacks never call this class.
final class LocalStore {
    private let root: URL
    private let fm = FileManager.default
    private(set) var readWarnings: [String] = []
    init(root: URL? = nil) throws {
        if let root { self.root = root } else {
            self.root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("PodsDiagnostics", isDirectory: true)
        }
        try makeDirectory(self.root)
    }
    private func makeDirectory(_ url: URL) throws {
        #if os(iOS)
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        var location = url, values = URLResourceValues(); values.isExcludedFromBackup = true; try location.setResourceValues(values)
        #else
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
    }
    func sessionDirectory(_ id: UUID) throws -> URL {
        let d = root.appendingPathComponent(id.uuidString, isDirectory: true); try makeDirectory(d); return d
    }
    private struct Header: Decodable { let schemaVersion: Int }
    static func decode(_ data: Data) throws -> DiagnosticSession {
        let d = JSONDecoder(); guard try d.decode(Header.self, from: data).schemaVersion == DiagnosticSession.currentSchema else { throw StoreError.newerSchema }
        return try d.decode(DiagnosticSession.self, from: data)
    }
    func save(_ session: DiagnosticSession) throws {
        guard session.schemaVersion == DiagnosticSession.currentSchema else { throw StoreError.newerSchema }
        let url = try sessionDirectory(session.id).appendingPathComponent("journal.json")
        let data = try JSONEncoder().encode(session)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
    /// Call on launch or when there is no live observation; never infer elapsed time since the last durable checkpoint.
    func loadAll() throws -> [DiagnosticSession] {
        readWarnings = []; var result: [DiagnosticSession] = []
        for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            guard let id = UUID(uuidString: dir.lastPathComponent) else { continue }
            do {
                let file = dir.appendingPathComponent("journal.json")
                // An audio-only folder or a crash before first journal write is not a recorded observation.
                guard fm.fileExists(atPath: file.path) else { continue }
                var s = try Self.decode(Data(contentsOf: file)); guard id == s.id else { throw StoreError.idMismatch }; var repaired = false
                for i in s.runs.indices where [.observing,.stabilizing].contains(s.runs[i].phase) {
                    s.runs[i].closeOpenMarks(); s.runs[i].stopReason = .crash; s.runs[i].phase = .review; s.runs[i].confirmation = nil; repaired = true
                }
                if repaired { try save(s) }; result.append(s)
            } catch { readWarnings.append("Один сеанс не удалось открыть. Файлы не удалены: " + error.localizedDescription) }
        }
        return result.sorted { $0.createdAt > $1.createdAt }
    }
    func delete(_ id: UUID) throws {
        let dir = root.appendingPathComponent(id.uuidString, isDirectory: true)
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
    }
}
