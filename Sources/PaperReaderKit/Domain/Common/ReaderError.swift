import Foundation

public enum ReaderError: Error, LocalizedError, Sendable {
    case message(String)
    case pdfTranslationIncomplete(String)
    case toolValidation(AgentToolErrorKind, String)

    public var errorDescription: String? {
        switch self {
        case .message(let value), .pdfTranslationIncomplete(let value), .toolValidation(_, let value): value
        }
    }
}
