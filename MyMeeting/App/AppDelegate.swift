import AppKit
import OSLog

/// 启动序列与退出清理（替代原 setup/RunEvent::Exit）。照搬 2.4。
/// 完整启动序列（建库/通知授权/prewarm/摘要 ModelManager/模板目录）随各模块接入。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "app")

    func applicationDidFinishLaunching(_ notification: Notification) {
        log.info("MyMeeting did finish launching")
        IconCustomizer.applySavedIcon()                                  // 自定义图标
        Task.detached(priority: .utility) { RetentionCleaner.run() }     // 旧录音保留期清理
        // 1. 建 GRDB 库：在 AppModel.init 阻塞完成（§3）
        // 2. 请求通知授权（异步）—— §16 接入
        // 3. 预热转录引擎（异步，不阻塞窗口）：RootView.task → AppModel.bootstrap()
        // 4. 初始化摘要 ModelManager（异步，失败降级）—— §13 接入
        // 5. 解析内置模板目录（同步，容错）—— §13 接入
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 退出清理：WAL checkpoint（对齐原 db_manager.cleanup()）
        if let pool = AppRuntime.model?.database.dbPool {
            try? pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
        }
        log.info("cleanup complete")
    }

    /// 关闭主窗口不退出 app —— 留后台/菜单栏待命，点 Dock 图标或菜单栏「Open Main Window」重开。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
