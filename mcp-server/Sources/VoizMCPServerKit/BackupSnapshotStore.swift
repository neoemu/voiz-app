import Crypto
import Foundation
import VoizMCPCore

/// Mantém o snapshot mais recente do backup em memória.
///
/// A cada atualização lê `snapshots/index.json`; só quando o snapshot mais recente muda baixa o
/// manifest e os blobs de texto que o MCP usa. Blobs já baixados ficam em cache pelo hash, então um
/// backup novo só transfere as reuniões alteradas. Todo blob é conferido pelo tamanho e pelo SHA-256
/// do manifest; qualquer falha mantém o snapshot anterior no ar.
public actor BackupSnapshotStore {
    public enum RefreshOutcome: Sendable, Equatable {
        case unchanged(snapshotID: String)
        case updated(snapshotID: String, report: MCPBackupLibrary.BuildReport, downloadedBlobs: Int)
    }

    public enum RefreshError: Error, CustomStringConvertible, Equatable {
        case indexMissing
        case manifestMissing(String)
        case manifestMismatch
        case blobMissing(String)
        case integrityMismatch(String)

        public var description: String {
            switch self {
            case .indexMissing:
                return "snapshots/index.json não existe no backup (o app já fez o primeiro backup nesse destino e prefixo?)"
            case .manifestMissing(let key):
                return "manifest ausente: \(key)"
            case .manifestMismatch:
                return "o manifest não corresponde ao snapshot indicado no índice"
            case .blobMissing(let key):
                return "arquivo ausente no backup: \(key)"
            case .integrityMismatch(let key):
                return "falha na verificação de integridade: \(key)"
            }
        }
    }

    private let source: any BackupSource
    private let maximumConcurrentDownloads: Int
    private var blobCache: [String: Data] = [:]
    public private(set) var snapshot: MCPMeetingSnapshot?
    public private(set) var snapshotID: String?
    public private(set) var lastReport: MCPBackupLibrary.BuildReport?

    public init(source: any BackupSource, maximumConcurrentDownloads: Int = 8) {
        self.source = source
        self.maximumConcurrentDownloads = max(1, maximumConcurrentDownloads)
    }

    public func refresh() async throws -> RefreshOutcome {
        guard let indexData = try await source.fetch(MCPBackupLibrary.indexKey) else {
            throw RefreshError.indexMissing
        }
        let index = try MCPBackupLibrary.decodeIndex(indexData)
        if index.latestSnapshotID == snapshotID, snapshot != nil {
            return .unchanged(snapshotID: index.latestSnapshotID)
        }

        guard let manifestData = try await source.fetch(index.manifestKey) else {
            throw RefreshError.manifestMissing(index.manifestKey)
        }
        let manifest = try MCPBackupLibrary.decodeManifest(manifestData)
        guard manifest.snapshotID == index.latestSnapshotID else {
            throw RefreshError.manifestMismatch
        }

        let needed = manifest.entriesNeededForMCP
        let cached = blobCache
        let missing = Array(Set(needed.map(\.blobKey)).subtracting(cached.keys))
        let expected = Dictionary(needed.map { ($0.blobKey, $0) }, uniquingKeysWith: { first, _ in first })
        let downloaded = try await download(missing, expected: expected)

        var nextCache: [String: Data] = [:]
        var documents = MCPBackupLibrary.Documents()
        for entry in needed {
            guard let data = downloaded[entry.blobKey] ?? cached[entry.blobKey] else {
                throw RefreshError.blobMissing(entry.blobKey)
            }
            nextCache[entry.blobKey] = data
            switch entry.category {
            case "meeting": documents.sessions.append(data)
            case "folders": documents.folders = data
            case "syncIndex": documents.syncState = data
            default: break
            }
        }

        let (newSnapshot, report) = MCPBackupLibrary.makeSnapshot(from: documents)
        blobCache = nextCache
        snapshot = newSnapshot
        snapshotID = manifest.snapshotID
        lastReport = report
        return .updated(snapshotID: manifest.snapshotID, report: report, downloadedBlobs: downloaded.count)
    }

    private func download(
        _ keys: [String],
        expected: [String: MCPBackupLibrary.ManifestEntry]
    ) async throws -> [String: Data] {
        let source = self.source
        var results: [String: Data] = [:]
        var pending = keys[...]
        try await withThrowingTaskGroup(of: (String, Data).self) { group in
            func enqueue() {
                guard let key = pending.popFirst(), let entry = expected[key] else { return }
                group.addTask {
                    guard let data = try await source.fetch(key) else {
                        throw RefreshError.blobMissing(key)
                    }
                    guard Int64(data.count) == entry.byteSize,
                          S3RequestSigner.hex(SHA256.hash(data: data)) == entry.sha256 else {
                        throw RefreshError.integrityMismatch(key)
                    }
                    return (key, data)
                }
            }
            for _ in 0..<maximumConcurrentDownloads { enqueue() }
            while let (key, data) = try await group.next() {
                results[key] = data
                enqueue()
            }
        }
        return results
    }
}
