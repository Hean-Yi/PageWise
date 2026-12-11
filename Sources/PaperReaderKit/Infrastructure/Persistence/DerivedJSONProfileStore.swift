import Foundation

/// Value-type cached JSON file storage under `DerivedIndexes/<fileName>` intended to be owned
/// inside a serializing `actor` (e.g. `ImplicitFeedbackStore`, `AgentProceduralMemoryStore`).
struct DerivedJSONProfileStorage<Profile: Codable & Sendable> {
    private let fileURL: URL
    private let makeEmpty: () -> Profile
    private let onLoad: ((inout Profile) -> Void)?
    private var cached: Profile?

    init(
        root: URL, fileName: String, makeEmpty: @escaping () -> Profile, onLoad: ((inout Profile) -> Void)? = nil
    ) {
        self.fileURL =
            root.appendingPathComponent("DerivedIndexes", isDirectory: true).appendingPathComponent(fileName)
        self.makeEmpty = makeEmpty
        self.onLoad = onLoad
    }

    mutating func load() -> Profile {
        if let cached { return cached }
        guard var profile = try? JSONCoding.readIfPresent(Profile.self, from: fileURL) else {
            let empty = makeEmpty()
            cached = empty
            return empty
        }
        onLoad?(&profile)
        cached = profile
        return profile
    }

    mutating func save(_ profile: Profile) {
        cached = profile
        try? JSONCoding.writeAtomic(profile, to: fileURL)
    }

    @discardableResult
    mutating func mutate(_ body: (inout Profile) -> Bool) -> Profile {
        var current = load()
        if body(&current) { save(current) }
        return current
    }

    mutating func reset() {
        cached = makeEmpty()
        try? FileManager.default.removeItem(at: fileURL)
    }
}

extension JSONCoding {
    static func writeAtomic<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encode(value).write(to: url, options: .atomic)
    }

    static func readIfPresent<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        do {
            return try decode(type, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
}
