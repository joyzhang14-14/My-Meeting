import Foundation
import GRDB

/// 声纹库条目（跨会议复用）。embedding = 256 维 Float32 序列化成 BLOB。
struct SpeakerProfile: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String
    var name: String
    var embedding: Data        // 256 个 Float32（小端字节）
    var createdAt: String      // created_at

    static let databaseTableName = "speakers"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    /// BLOB → [Float]（按非对齐读，安全）。
    var vector: [Float] {
        let n = embedding.count / 4
        return embedding.withUnsafeBytes { raw in
            (0..<n).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
        }
    }

    /// 解码用（GRDB FetchableRecord 走这个）。
    init(id: String, name: String, embedding: Data, createdAt: String) {
        self.id = id; self.name = name; self.embedding = embedding; self.createdAt = createdAt
    }

    /// 新建用：[Float] → BLOB。
    init(id: String = "speaker-\(UUID().uuidString)", name: String, vector: [Float], createdAt: String) {
        self.id = id
        self.name = name
        self.embedding = vector.withUnsafeBufferPointer { Data(buffer: $0) }
        self.createdAt = createdAt
    }
}
