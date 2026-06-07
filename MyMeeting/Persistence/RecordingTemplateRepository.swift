import Foundation
import GRDB

/// 录音模板 CRUD。
struct RecordingTemplateRepository: Sendable {
    let dbPool: DatabasePool

    func all() async throws -> [RecordingTemplate] {
        try await dbPool.read { db in try RecordingTemplate.order(Column("created_at").desc).fetchAll(db) }
    }
    func upsert(_ t: RecordingTemplate) async throws {
        try await dbPool.write { db in try t.save(db) }
    }
    func delete(id: String) async throws {
        try await dbPool.write { db in _ = try RecordingTemplate.deleteOne(db, key: id) }
    }
    func rename(id: String, name: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "UPDATE recording_templates SET name = :n WHERE id = :id", arguments: ["n": name, "id": id])
        }
    }
}
