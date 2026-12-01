import Foundation

/// Value-type cached JSON file storage under `DerivedIndexes/<fileName>` intended to be owned
/// inside a serializing `actor` (e.g. `ImplicitFeedbackStore`, `AgentProceduralMemoryStore`).
struct DerivedJSONProfileStorage<Profile: Codable & Sendable> {
    private let fileURL: URL
    private let makeEmpty: () -> Profile
    private let onLoad: ((inout Profile) -> Void)?
    private var cached: Profile?

    init(
        root: URL,
        fileName: String,
        makeEmpty: @escaping () -> Profile,
        onLoad: ((inout Profile) -> Void)? = nil
    ) {
        self.fileURL =
            root
            .appendingPathComponent("DerivedIndexes", isDirectory: true)
            .appendingPathComponent(fileName)
        self.makeEmpty = makeEmpty
        self.onLoad = onLoad
    }

    mutating func load() -> Profile {
        if let cached { return cached }
        guard let data = try? Data(contentsOf: fileURL),
            var profile = try? JSONDecoder().decode(Profile.self, from: data)
        else {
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
        persist(profile)
    }

    @discardableResult
    mutating func mutate(_ body: (inout Profile) -> Bool) -> Profile {
        var current = load()
        if body(&current) {
            cached = current
            persist(current)
        }
        return current
    }

    mutating func reset() {
        cached = makeEmpty()
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func persist(_ profile: Profile) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(profile) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
