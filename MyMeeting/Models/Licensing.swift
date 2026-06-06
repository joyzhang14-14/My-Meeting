import Foundation
import GRDB

/// licensing：社区版仅建表兼容，不实现激活/校验。最小 Record 供将来扩展（基线运行时不读写）。
struct Licensing: Codable, FetchableRecord, PersistableRecord, Sendable {
    var licenseKey: String               // license_key（主键）
    var encryptedKey: String             // encrypted_key
    var signatureHash: String            // signature_hash
    var activationDate: String
    var expiryDate: String
    var softExpiryDate: String
    var maxActivationTime: String
    var duration: Int
    var generatedOn: String
    var isSoftExpired: Int               // is_soft_expired（默认 0）
    var gracePeriod: Int                 // grace_period（默认 604800，M7）
    static let databaseTableName = "licensing"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}
