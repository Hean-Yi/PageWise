import Foundation

/// Shared stateless JSON encoder/decoder instances to avoid repeated allocations on hot persistence paths.
enum JSONCoding {
    static let encoder = JSONEncoder()
    static let sortedKeysEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()
    static let decoder = JSONDecoder()

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    static func encodeSorted<T: Encodable>(_ value: T) throws -> Data {
        try sortedKeysEncoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder.decode(type, from: data)
    }
}
