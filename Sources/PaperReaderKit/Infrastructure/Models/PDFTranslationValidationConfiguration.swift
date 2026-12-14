import Foundation

/// Explicit test fixture only. Device builds always resolve saved credentials through Keychain.
public struct PDFTranslationValidationConfiguration: Sendable {
    public let settings: ModelSettings
    let key: String

    public func key(for request: ModelSettings) -> String? {
        guard let endpoint = try? request.endpointURL(), endpoint == (try? settings.endpointURL()),
            request.model.trimmingCharacters(in: .whitespacesAndNewlines) == settings.model
        else { return nil }
        return key
    }
}
