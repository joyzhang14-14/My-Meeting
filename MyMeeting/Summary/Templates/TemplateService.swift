import Foundation
import OSLog

struct TemplateSection: Codable, Sendable {
    var title: String
    var instruction: String
    var format: String                  // "paragraph" | "list" | "string"
    var item_format: String?
    var example_item_format: String?
}

struct MeetingTemplate: Codable, Sendable, Identifiable {
    var id: String { name }
    var name: String
    var description: String
    var sections: [TemplateSection]
}

/// 摘要模板加载/校验（内置 bundle + 用户覆盖目录）。对应 §13 模板系统。
struct TemplateService: Sendable {
    private let log = Logger(subsystem: AppConstants.bundleID, category: "templates")

    /// 内置模板目录（启动序列第 5 步注册，§2.4）。
    func bundledTemplatesDir() -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent("templates", isDirectory: true)
    }

    /// 用户覆盖目录 ~/Library/Application Support/<bundleID>/templates/。
    func userTemplatesDir() -> URL {
        DatabasePaths.appDataDir.appendingPathComponent("templates", isDirectory: true)
    }

    func listTemplates() -> [MeetingTemplate] {
        var byName: [String: MeetingTemplate] = [:]
        for dir in [bundledTemplatesDir(), userTemplatesDir()].compactMap({ $0 }) {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for f in files where f.pathExtension == "json" {
                if let data = try? Data(contentsOf: f),
                   let t = try? JSONDecoder().decode(MeetingTemplate.self, from: data) {
                    byName[t.name] = t   // 用户目录后加载，覆盖同名内置
                }
            }
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    func getTemplate(_ name: String) -> MeetingTemplate? {
        listTemplates().first { $0.name == name }
    }

    func validateTemplate(_ t: MeetingTemplate) -> Bool {
        !t.name.isEmpty && !t.description.isEmpty && !t.sections.isEmpty
            && t.sections.allSatisfy { !$0.title.isEmpty && !$0.instruction.isEmpty
                && ["paragraph", "list", "string"].contains($0.format) }
    }
}
