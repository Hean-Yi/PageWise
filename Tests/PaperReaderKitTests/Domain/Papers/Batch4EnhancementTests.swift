import Foundation
import Testing

@testable import PaperReaderKit

@Test func closeReadingInfersPaperGenreImplicitly() {
    #expect(
        CloseReadingEngine.inferPaperGenre(
            title: "A Comprehensive Survey on Large Language Models",
            excerpts: ["We present a taxonomy and discuss open challenges."]) == .survey)
    #expect(
        CloseReadingEngine.inferPaperGenre(
            title: "Tight Minimax Lower Bounds for Online Convex Optimization",
            excerpts: [
                "Theorem 1 establishes a convergence rate and regret bound.",
                "Lemma 2 and its proof show an asymptotic lower bound.",
            ]) == .theoretical)
    #expect(
        CloseReadingEngine.inferPaperGenre(
            title: "PagedAttention: High-Throughput Serving with KV Cache Scheduling",
            excerpts: [
                "We optimize GPU memory throughput, latency, CUDA kernel scheduling and KV cache offloading."
            ]) == .systems)
    #expect(
        CloseReadingEngine.inferPaperGenre(
            title: "Scaling Instruction Fine-Tuning on Reasoning Benchmarks",
            excerpts: [
                "Our ablation study compares against strong baselines on three datasets measuring accuracy and F1."
            ]) == .empirical)
}

@Test func citationFormatterSupportsBibTeXAPAIEEEAndGB7714() {
    var paper = Paper(
        id: UUID(), title: "Attention Is All You Need", digest: "abc",
        originalPath: "Papers/a/original.pdf", pageCount: 15, blocks: [], warnings: [], canReflow: false)
    paper.bibliographic = BibliographicMetadata(
        itemType: .inproceedings,
        authors: ["Ashish Vaswani", "Noam Shazeer", "Niki Parmar", "Jakob Uszkoreit"],
        year: 2017, venue: "NeurIPS", doi: "10.48550/arXiv.1706.03762")

    let apa = BibTeXFormatter.citation(for: paper, style: .apa)
    #expect(apa.contains("Ashish Vaswani, Noam Shazeer"))
    #expect(apa.contains("(2017). Attention Is All You Need."))
    #expect(apa.contains("https://doi.org/10.48550/arxiv.1706.03762"))

    let ieee = BibTeXFormatter.citation(for: paper, style: .ieee)
    #expect(ieee.contains("\"Attention Is All You Need,\""))
    #expect(ieee.contains("NeurIPS, 2017."))

    let gb = BibTeXFormatter.citation(for: paper, style: .gb7714)
    #expect(gb.contains("et al. Attention Is All You Need[C]. NeurIPS, 2017."))
    #expect(gb.contains("DOI:10.48550/arxiv.1706.03762."))
}

@Test func modelServicePresetsProvideDefaultFastModels() {
    for preset in ModelServicePreset.allCases where preset != .custom {
        #expect(!preset.defaultModel.isEmpty)
        #expect(!preset.defaultFastModel.isEmpty)
    }
    #expect(ModelServicePreset.custom.defaultFastModel.isEmpty)
}
