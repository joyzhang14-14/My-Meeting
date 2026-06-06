import Foundation
import Observation
import Sparkle

/// Sparkle 自动更新封装（替代 Tauri updater 插件）。照搬 2.12。
/// 注：发布前需在 Info.plist 配置真实 SUFeedURL + SUPublicEDKey。未配置时不启动 updater，
/// 避免 "The updater failed to start" 报错（feed 为占位 example.com / 公钥为空时）。
@MainActor @Observable
final class UpdaterService {
    private let controller: SPUStandardUpdaterController?
    private(set) var isConfigured: Bool

    init() {
        // 仅当 Info.plist 配了真实 feed（非占位）才启动 updater
        let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        let pubKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        let configured = !feed.isEmpty && !feed.contains("example.com") && !pubKey.isEmpty
        isConfigured = configured
        controller = configured
            ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            : nil
    }

    func checkForUpdates() { controller?.updater.checkForUpdates() }
    var canCheckForUpdates: Bool { isConfigured && (controller?.updater.canCheckForUpdates ?? false) }
}
