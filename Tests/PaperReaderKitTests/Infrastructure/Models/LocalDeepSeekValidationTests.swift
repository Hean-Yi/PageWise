import Foundation
import Testing

@testable import PaperReaderKit

@Test func validationCredentialCannotFollowModelOrEndpointChanges() {
    var settings = ModelSettings()
    settings.baseURL = "https://api.deepseek.com"
    settings.model = "deepseek-flash"
    let fixture = PDFTranslationValidationConfiguration(settings: settings, key: "fixture")
    var other = settings
    other.model = "different"
    #expect(fixture.key(for: other) == nil)
    other = settings
    other.baseURL = "https://example.org"
    #expect(fixture.key(for: other) == nil)
}
