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

/// 路径解析（文件名是魔法常量，照搬原前端）。
enum DatabasePaths {
    static var appDataDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent(AppConstants.bundleID, isDirectory: true)
    }
    static var mainDBURL: URL { appDataDir.appendingPathComponent("meeting_minutes.sqlite") }
    static var legacyDBURL: URL { appDataDir.appendingPathComponent("meeting_minutes.db") }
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
