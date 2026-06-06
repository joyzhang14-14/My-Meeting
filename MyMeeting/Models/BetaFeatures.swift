import Foundation

/// Beta 功能开关（§19.11.2）。改存 ConfigStore（config.toml 的 [beta] 段）。默认开。
enum BetaFeatures {
    @MainActor static var importAndRetranscribe: Bool {
        get { ConfigStore.shared.config.beta.importAndRetranscribe }
        set { ConfigStore.shared.update { $0.beta.importAndRetranscribe = newValue } }
    }
}
