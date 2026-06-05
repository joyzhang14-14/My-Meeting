import Foundation
import Observation
import Sparkle

/// Sparkle 自动更新封装（替代 Tauri updater 插件）。照搬 2.12。
@MainActor @Observable
final class UpdaterService {
    private let controller: SPUStandardUpdaterController
    init() {
        controller = SPUStandardUpdaterController(startingUpdater: true,
                                                  updaterDelegate: nil, userDriverDelegate: nil)
    }
    var updater: SPUUpdater { controller.updater }
    func checkForUpdates() { updater.checkForUpdates() }
    var canCheckForUpdates: Bool { updater.canCheckForUpdates }
}
