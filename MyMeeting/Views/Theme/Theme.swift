import SwiftUI

/// 设计令牌 + 可复用样式（替代 globals.css）。macOS 26 原生观感。
enum Theme {
    static let corner: CGFloat = 12
    static let accent = Color.accentColor
}

extension View {
    /// 卡片样式：材质背景 + 圆角。
    func card(_ padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(.separator.opacity(0.5)))
    }

    /// 顶部工具条样式。
    func bar() -> some View {
        self.padding(.horizontal, 16).padding(.vertical, 10)
            .background(.bar)
    }
}

/// 行内提示横幅（信息/错误）。
struct InlineBanner: View {
    enum Kind { case info, error, success }
    let kind: Kind
    let text: String
    var action: (label: String, run: () -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.callout).foregroundStyle(.primary)
            Spacer()
            if let action {
                Button(action.label, action: action.run).buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
        .padding(12)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.3)))
    }

    private var icon: String {
        switch kind { case .info: return "info.circle.fill"; case .error: return "exclamationmark.triangle.fill"; case .success: return "checkmark.circle.fill" }
    }
    private var color: Color {
        switch kind { case .info: return .accentColor; case .error: return .red; case .success: return .green }
    }
}
