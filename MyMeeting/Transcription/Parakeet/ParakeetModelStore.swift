import Foundation
import AppKit
import FluidAudio
import OSLog

/// Parakeet 模型目录定位/发现/校验/删除。models/parakeet/<model_name>/。
struct ParakeetModelStore: Sendable {
    let parakeetDir: URL

    init() {
        parakeetDir = DatabasePaths.appDataDir.appendingPathComponent("models/parakeet", isDirectory: true)
        try? FileManager.default.createDirectory(at: parakeetDir, withIntermediateDirectories: true)
    }

    func modelDir(_ name: String) -> URL { parakeetDir.appendingPathComponent(name, isDirectory: true) }
    func modelsDirectory() -> URL { parakeetDir }

    /// 完整性校验：用 FluidAudio 的 modelsExist 判定 CoreML 模型齐全。
    func status(of name: String, sizeMB: UInt32) -> ParakeetModelStatus {
        let dir = modelDir(name)
        guard FileManager.default.fileExists(atPath: dir.path) else { return .missing }
        if AsrModels.modelsExist(at: dir) { return .available }
        let bytes = Self.dirSize(dir)
        if bytes > 0 { return .corrupted(fileSize: bytes, expectedMinSize: UInt64(Double(sizeMB) * 1024 * 1024 * 0.89)) }
        return .missing
    }

    func discoverModels() -> [ParakeetModelInfo] {
        ParakeetModelCatalog.catalog.map { e in
            ParakeetModelInfo(name: e.name, version: e.version, path: modelDir(e.name),
                              sizeMB: e.sizeMB, speed: e.speed,
                              status: status(of: e.name, sizeMB: e.sizeMB), description: e.description)
        }
    }

    func info(for name: String) throws -> ParakeetModelInfo {
        guard let e = ParakeetModelCatalog.catalog.first(where: { $0.name == name }) else {
            throw ParakeetEngineError.modelNotFound(name)
        }
        return ParakeetModelInfo(name: e.name, version: e.version, path: modelDir(e.name),
                                 sizeMB: e.sizeMB, speed: e.speed,
                                 status: status(of: e.name, sizeMB: e.sizeMB), description: e.description)
    }

    func isAvailable(_ name: String) -> Bool {
        guard let e = ParakeetModelCatalog.catalog.first(where: { $0.name == name }) else { return false }
        return status(of: name, sizeMB: e.sizeMB) == .available
    }

    func deleteModel(_ name: String) throws -> String {
        let dir = modelDir(name)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
        return "Model \(name) deleted"
    }

    @MainActor
    func openModelsFolder() {
        try? FileManager.default.createDirectory(at: parakeetDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(parakeetDir)
    }

    static func dirSize(_ url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: UInt64 = 0
        for case let f as URL in en {
            total += UInt64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
