import Foundation
import AppKit
import GRDB

/// 旧库检测与首启导入/新建（§3.7）。
enum DatabaseSetup {

    // MARK: - 首启判定与装配

    /// 首启 = 主库 .sqlite 文件不存在。
    static func isFirstLaunch(mainDBURL: URL) -> Bool {
        !FileManager.default.fileExists(atPath: mainDBURL.path)
    }

    /// 启动期同步装配：建目录 → 装池（含 WAL 恢复 + 迁移）→ 首启写默认配置。失败抛错（致命）。
    /// 注意：**不在此自动导入 Meetily 旧库**。Meetily 用 sqlx、本 app 用 GRDB，两套迁移跟踪表
    /// （_sqlx_migrations vs grdb_migrations）不兼容——直接文件拷贝旧库会让 GRDB 迁移器对已存在的表
    /// 重新 `CREATE TABLE` 而崩溃（"table meetings already exists"）。「导入旧 Meetily 数据」改为
    /// 显式可选步骤、且走**数据级搬运**（读出旧库行 → 插入新库），见 importLegacyData / 缺口报告。
    static func bootstrap() throws -> AppDatabase {
        try ensureAppDataDir()
        let mainURL = DatabasePaths.mainDBURL
        let first = isFirstLaunch(mainDBURL: mainURL)
        let pool = try openWithWALRecovery(mainDBURL: mainURL)   // 干净库：从头跑全部迁移
        if first { try? writeDefaultConfigs(pool: pool) }
        return AppDatabase(dbPool: pool)
    }

    /// 非首启：装池 + 迁移。
    static func openExisting(mainDBURL: URL) throws -> AppDatabase {
        AppDatabase(dbPool: try openWithWALRecovery(mainDBURL: mainDBURL))
    }

    /// 首启：新建空库 + 迁移 + 写默认配置。
    static func initializeFresh(mainDBURL: URL) async throws -> AppDatabase {
        try ensureAppDataDir()
        let pool = try openWithWALRecovery(mainDBURL: mainDBURL)
        let repo = SettingsRepository(dbPool: pool)
        try? await repo.saveModelConfig(provider: "builtin-ai", model: "gemma3:1b",
                                        whisperModel: "large-v3", ollamaEndpoint: nil)
        try? await repo.saveTranscriptConfig(provider: "parakeet", model: AppConstants.defaultParakeetModel)
        return AppDatabase(dbPool: pool)
    }

    /// 首启：从遗留库（含真 Meetily 库）导入——**拷贝**到本 app 自己的库后再打开，绝不打开来源原库。
    /// 一并拷贝可能存在的 -wal/-shm，避免来源未 checkpoint 的数据丢失。
    static func importLegacy(mainDBURL: URL, legacyDBURL: URL) async throws -> AppDatabase {
        try ensureAppDataDir()
        let fm = FileManager.default
        if !fm.fileExists(atPath: mainDBURL.path) {
            try fm.copyItem(at: legacyDBURL, to: mainDBURL)
            for ext in ["-wal", "-shm"] {
                let src = URL(fileURLWithPath: legacyDBURL.path + ext)
                let dst = URL(fileURLWithPath: mainDBURL.path + ext)
                if fm.fileExists(atPath: src.path) { try? fm.copyItem(at: src, to: dst) }
            }
        }
        return AppDatabase(dbPool: try openWithWALRecovery(mainDBURL: mainDBURL))
    }

    // MARK: - WAL 损坏恢复

    /// 装池 + 迁移；错误含 malformed/corrupt 则删孤儿 WAL/SHM 重试一次。
    static func openWithWALRecovery(mainDBURL: URL) throws -> DatabasePool {
        func tryOpen() throws -> DatabasePool {
            let pool = try makeDatabasePool(at: mainDBURL)
            try makeMigrator().migrate(pool)
            return pool
        }
        do { return try tryOpen() }
        catch {
            let msg = "\(error)".lowercased()
            guard msg.contains("malformed") || msg.contains("corrupt") else { throw error }
            try? FileManager.default.removeItem(atPath: mainDBURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: mainDBURL.path + "-shm")
            return try tryOpen()
        }
    }

    // MARK: - 遗留库检测

    static func detectLegacyDatabase(selectedPath: URL) -> URL? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: selectedPath.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            return selectedPath.pathExtension == "db" ? selectedPath : nil
        }
        let direct = selectedPath.appendingPathComponent("meeting_minutes.db")
        if fm.fileExists(atPath: direct.path) { return direct }
        let backend = selectedPath.appendingPathComponent("backend/meeting_minutes.db")
        if fm.fileExists(atPath: backend.path) { return backend }
        return nil
    }

    /// 默认遗留库检测：指向真 Meetily（com.meetily.ai）的库，仅供「可选导入」。优先 .sqlite，回退 .db。
    static func checkDefaultLegacyDatabase() -> URL? {
        let fm = FileManager.default
        for url in [DatabasePaths.legacyMeetilyMainURL, DatabasePaths.legacyMeetilyDBURL] {
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Homebrew 遗留库：文件存在且 size>0 才返回。
    static func checkHomebrewDatabase(path: URL) -> DatabaseCheckResult? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path.path),
              let attrs = try? fm.attributesOfItem(atPath: path.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 0 else { return nil }
        return DatabaseCheckResult(exists: true, size: size)
    }

    // MARK: - 目录工具

    static func databaseDirectory() -> String { DatabasePaths.appDataDir.path }

    @MainActor
    static func openDatabaseFolder() {
        let dir = DatabasePaths.appDataDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    // MARK: - 私有

    private static func ensureAppDataDir() throws {
        let dir = DatabasePaths.appDataDir
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// 全新安装的默认配置（同步，ON CONFLICT DO NOTHING 仅首行生效）。
    private static func writeDefaultConfigs(pool: DatabasePool) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO settings (id, provider, model, whisperModel, ollamaEndpoint)
                VALUES ('1', 'builtin-ai', 'gemma3:1b', 'large-v3', NULL)
                ON CONFLICT(id) DO NOTHING
                """)
            try db.execute(sql: """
                INSERT INTO transcript_settings (id, provider, model)
                VALUES ('1', 'parakeet', :m)
                ON CONFLICT(id) DO NOTHING
                """, arguments: ["m": AppConstants.defaultParakeetModel])
        }
    }
}
