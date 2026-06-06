import Foundation
import GRDB

/// speakers 声纹库访问。
struct SpeakerRepository: Sendable {
    let dbPool: DatabasePool

    func all() async throws -> [SpeakerProfile] {
        try await dbPool.read { db in try SpeakerProfile.order(Column("created_at")).fetchAll(db) }
    }

    /// 插入或更新（按主键）。
    func upsert(_ s: SpeakerProfile) async throws {
        try await dbPool.write { db in try s.save(db) }
    }

    func delete(id: String) async throws {
        try await dbPool.write { db in _ = try SpeakerProfile.deleteOne(db, key: id) }
    }

    func rename(id: String, name: String) async throws {
        try await dbPool.write { db in
            try db.execute(sql: "UPDATE speakers SET name = :n WHERE id = :id", arguments: ["n": name, "id": id])
        }
    }

    /// 按名查找（被动标注时复用/更新同名声纹）。
    func byName(_ name: String) async throws -> SpeakerProfile? {
        try await dbPool.read { db in try SpeakerProfile.filter(Column("name") == name).fetchOne(db) }
    }
}
