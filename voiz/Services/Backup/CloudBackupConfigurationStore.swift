import Foundation

nonisolated final class CloudBackupConfigurationStore: @unchecked Sendable {
    let baseDirectory: URL
    private let lock = NSLock()
    private let fileManager: FileManager

    var configURL: URL { baseDirectory.appendingPathComponent("config.json") }
    var historyURL: URL { baseDirectory.appendingPathComponent("history.json") }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voiz/Backup", isDirectory: true)
    }

    init(baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.baseDirectory = baseDirectory ?? Self.defaultDirectory
        self.fileManager = fileManager
    }

    func loadConfiguration() -> CloudBackupConfiguration {
        lock.withLock {
            guard fileManager.fileExists(atPath: configURL.path),
                  let data = try? Data(contentsOf: configURL) else {
                return CloudBackupConfiguration()
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(CloudBackupConfiguration.self, from: data)) ?? CloudBackupConfiguration()
        }
    }

    func saveConfiguration(_ configuration: CloudBackupConfiguration) throws {
        try lock.withLock {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(configuration)
            try DurableLocalFile.write(data, to: configURL, fileManager: fileManager)
        }
    }

    func loadHistory() -> [CloudBackupRunRecord] {
        lock.withLock {
            readHistoryLocked()
        }
    }

    func appendRun(_ record: CloudBackupRunRecord, limit: Int = 50) throws {
        try lock.withLock {
            var current = readHistoryLocked()
            current.insert(record, at: 0)
            if current.count > limit {
                current = Array(current.prefix(limit))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(current)
            try DurableLocalFile.write(data, to: historyURL, fileManager: fileManager)
        }
    }

    func clearHistory() throws {
        try lock.withLock {
            try DurableLocalFile.write(Data("[]\n".utf8), to: historyURL, fileManager: fileManager)
        }
    }

    private func readHistoryLocked() -> [CloudBackupRunRecord] {
        guard fileManager.fileExists(atPath: historyURL.path),
              let data = try? Data(contentsOf: historyURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([CloudBackupRunRecord].self, from: data)) ?? []
    }
}
