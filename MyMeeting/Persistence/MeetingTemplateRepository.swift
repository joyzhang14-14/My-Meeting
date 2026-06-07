import Foundation
import GRDB

/// 会议模板 CRUD。
struct MeetingTemplateRepository: Sendable {
    let dbPool: DatabasePool

    func all() async throws -> [MeetingTemplate] {
        try await dbPool.read { db in try MeetingTemplate.order(Column("created_at").desc).fetchAll(db) }
    }
    func upsert(_ t: MeetingTemplate) async throws {
        try await dbPool.write { db in try t.save(db) }
    }
    func delete(id: String) async throws {
        try await dbPool.write { db in _ = try MeetingTemplate.deleteOne(db, key: id) }
    }
    func rename(id: String, name: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "UPDATE meeting_templates SET name = :n WHERE id = :id", arguments: ["n": name, "id": id])
        }
    }
}
