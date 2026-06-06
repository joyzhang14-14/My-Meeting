import Foundation
import GRDB

/// 持久层错误。
enum PersistenceError: Error, LocalizedError {
    case invalidInput(String)
    var errorDescription: String? {
        switch self {
        case .invalidInput(let m): return m
        }
    }
}

/// 单一数据库句柄（Sendable）。各 Repository 以 dbPool 为入口。
struct AppDatabase: Sendable {
    let dbPool: DatabasePool
}

/// 路径解析。所有用户数据集中在单一根目录 ~/.mymeeting（仿 My-Portrait 的 ~/.portrait）；
/// Meetily 库位置另给出仅供「可选导入」，与本 app 完全隔离。
enum DatabasePaths {
    /// 数据根目录：~/.mymeeting。库、whisper-models、models/parakeet、templates、notifications.json、
    /// recordings 全部在其下（一个文件夹装下所有数据，便于备份/迁移/卸载清理）。
    static var dataRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".mymeeting", isDirectory: true)
    }
    /// 本 app 数据目录 = 根目录（下游 Whisper/Parakeet/模板/通知都从 appDataDir 派生，随之集中）。
    static var appDataDir: URL { dataRoot }
    static var mainDBURL: URL { appDataDir.appendingPathComponent("mymeeting.sqlite") }
    /// 本 app 自身目录里可能的旧 .db（自身历史遗留，非 Meetily）。
    static var legacyDBURL: URL { appDataDir.appendingPathComponent("mymeeting.db") }

    /// —— 旧 Meetily（com.meetily.ai）的库位置：**只读来源**，仅用于「导入旧数据」拷贝，绝不打开/写入原库。
    /// 仍在 Application Support（那是 Meetily 自己的目录，不在我们的根目录里）。
    static var appSupportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    }
    static var legacyMeetilyDir: URL { appSupportBase.appendingPathComponent(AppConstants.legacyMeetilyBundleID, isDirectory: true) }
    static var legacyMeetilyMainURL: URL { legacyMeetilyDir.appendingPathComponent("meeting_minutes.sqlite") }
    static var legacyMeetilyDBURL: URL { legacyMeetilyDir.appendingPathComponent("meeting_minutes.db") }
}

/// DatabasePool 配置 + prepareDatabase（PRAGMA）。开外键 + WAL + synchronous=NORMAL。
func makeDatabasePool(at url: URL) throws -> DatabasePool {
    var config = Configuration()
    config.prepareDatabase { db in
        try db.execute(sql: "PRAGMA foreign_keys = ON")    // GRDB 默认关，必须显式开 → 级联生效
        try db.execute(sql: "PRAGMA journal_mode = WAL")    // 读不阻塞写
        try db.execute(sql: "PRAGMA synchronous = NORMAL")  // WAL 下安全折中
    }
    return try DatabasePool(path: url.path, configuration: config)
}

/// 当前 AppModel 的弱引用（供 AppDelegate 退出清理访问 dbPool）。
@MainActor
enum AppRuntime {
    static weak var model: AppModel?
}
