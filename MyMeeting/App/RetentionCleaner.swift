import Foundation
import OSLog

/// 旧录音保留期自动清理：删除录音文件夹里超过 retentionDays 的音频文件（0=永不删）。
/// 只删音频文件（占盘大头），不动数据库里的会议文本记录。
enum RetentionCleaner {
    private static let log = Logger(subsystem: AppConstants.bundleID, category: "retention")

    /// 在后台线程跑。
    static func run() {
        let days = ConfigStore.snapshot.general.retentionDays
        guard days > 0 else { return }
        let folder = RecordingPreferences.load().saveFolder
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
        else { return }
        var removed = 0
        for url in items {
            guard let mod = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  mod < cutoff else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
        }
        if removed > 0 { log.info("retention: removed \(removed) recordings older than \(days)d") }
    }
}
