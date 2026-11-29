import Foundation
import Testing

@testable import PaperReaderKit

@Test func implicitFeedbackDecaysOverTimeAndIsolatesByShelf() {
    var profile = ImplicitFeedbackProfile()
    let shelfA = UUID()
    let shelfB = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    for _ in 0..<4 {
        profile.recordDimension(.method, event: .edited, shelfID: shelfA, at: t0)
        profile.recordDimension(.evidence, event: .deleted, shelfID: shelfA, at: t0)
    }
    for _ in 0..<4 {
        profile.recordDimension(.thesis, event: .edited, shelfID: shelfB, at: t0)
    }

    #expect(profile.preferredDimensions(shelfID: shelfA, at: t0) == [.method])
    #expect(profile.deprioritizedDimensions(shelfID: shelfA, at: t0) == [.evidence])
    #expect(profile.preferredDimensions(shelfID: shelfB, at: t0) == [.thesis])
    #expect(profile.deprioritizedDimensions(shelfID: shelfB, at: t0).isEmpty)

    // After 90 days (3 half-lives), 4 signals decay to 0.5 (< threshold 3.0) so stale habits fade out.
    let later = t0.addingTimeInterval(90 * 24 * 3600)
    #expect(profile.preferredDimensions(shelfID: shelfA, at: later).isEmpty)
    #expect(profile.closeReadingFocusHint(shelfID: shelfA, at: later) == nil)
}

@Test func implicitFeedbackRetrievalClicksBiasHybridFusion() {
    var profile = ImplicitFeedbackProfile()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // Before 4 discriminative clicks, weights stay neutral (1.0).
    for _ in 0..<3 {
        profile.recordRetrievalClick(matchedLexical: false, matchedSemantic: true, at: t0)
    }
    #expect(profile.lexicalWeightMultiplier(at: t0) == 1.0)
    #expect(profile.semanticWeightMultiplier(at: t0) == 1.0)

    // After enough semantic clicks, semantic multiplier exceeds lexical multiplier and changes RRF order.
    for _ in 0..<10 {
        profile.recordRetrievalClick(matchedLexical: false, matchedSemantic: true, at: t0)
    }
    let lexW = profile.lexicalWeightMultiplier(at: t0)
    let semW = profile.semanticWeightMultiplier(at: t0)
    #expect(semW > lexW)

    let lexicalOnly = UUID()
    let semanticOnly = UUID()
    let fused = SemanticPassageIndex.fused(
        lexical: [lexicalOnly], semantic: [semanticOnly],
        lexicalWeight: lexW, semanticWeight: semW)
    #expect(fused.first == semanticOnly)
}

@Test func proceduralMemoryPromotesDecaysAndCapsLessons() {
    var profile = AgentProceduralProfile()
    let shelf = UUID()
    let scope = "shelf:\(shelf.uuidString)"
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    profile.record(.noteRevisionRolledBack, scopeKey: scope, target: "note_review", at: t0)
    #expect(profile.runtimeHint(shelfID: shelf, at: t0) == nil)

    profile.record(.noteRevisionRolledBack, scopeKey: scope, target: "note_review", at: t0.addingTimeInterval(60))
    let hint = profile.runtimeHint(shelfID: shelf, at: t0.addingTimeInterval(120))
    #expect(hint?.contains("极度保守") == true)
    #expect(profile.runtimeHint(shelfID: UUID(), at: t0.addingTimeInterval(120)) == nil)

    // Global tool validation errors surface across shelves once promoted.
    profile.record(.toolValidationError, scopeKey: "global", target: "create_reading_note", at: t0)
    profile.record(
        .toolValidationError, scopeKey: "global", target: "create_reading_note", at: t0.addingTimeInterval(10))
    let globalHint = profile.runtimeHint(shelfID: nil, at: t0.addingTimeInterval(20))
    #expect(globalHint?.contains("create_reading_note") == true)

    // After 60 days (2 half-lives), weight ~2.0 decays to ~0.5 (< threshold 2.0).
    let later = t0.addingTimeInterval(60 * 24 * 3600)
    #expect(profile.runtimeHint(shelfID: shelf, at: later) == nil)

    // Bounded capacity never exceeds maxLessons.
    for i in 0..<20 {
        profile.record(.toolValidationError, scopeKey: "global", target: "tool_\(i)", at: t0)
    }
    #expect(profile.lessons.count <= AgentProceduralProfile.maxLessons)
}

@Test func sleepJSONExtractorHandlesFencesAndPreamble() {
    let raw = #"{"groups":[]}"#
    #expect(MemorySleepEdition.extractJSONObject(from: raw).flatMap { String(data: $0, encoding: .utf8) } == raw)

    let fenced = "```json\n{\"groups\":[],\"retire\":[]}\n```"
    let extractedFenced = MemorySleepEdition.extractJSONObject(from: fenced).flatMap {
        String(data: $0, encoding: .utf8)
    }
    #expect(extractedFenced == #"{"groups":[],"retire":[]}"#)

    let prose = "以下是整理结果：\n{\"groups\":[]}\n请查收。"
    let extractedProse = MemorySleepEdition.extractJSONObject(from: prose).flatMap {
        String(data: $0, encoding: .utf8)
    }
    #expect(extractedProse == #"{"groups":[]}"#)
}
