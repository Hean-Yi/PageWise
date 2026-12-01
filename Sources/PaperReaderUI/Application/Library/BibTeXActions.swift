import Foundation
import PaperReaderKit

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

enum ReaderClipboard {
    @discardableResult
    @MainActor static func copy(_ string: String) -> Bool {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(string, forType: .string)
        #else
            UIPasteboard.general.string = string
            return true
        #endif
    }

    @MainActor static func readString() -> String? {
        #if os(macOS)
            NSPasteboard.general.string(forType: .string)
        #else
            UIPasteboard.general.string
        #endif
    }
}

extension ReaderModel {
    public func copyBibTeX(for paper: Paper) {
        copyCitation(for: paper, style: .bibTeX)
    }

    public func copyCitation(for paper: Paper, style: CitationStyle) {
        let formatted = BibTeXFormatter.citation(for: paper, style: style, tags: state.tags(for: paper.id))
        ReaderClipboard.copy(formatted)
        status = "已复制 \(style.rawValue) 引用"
    }

    public func copyCitations(for papers: [Paper], style: CitationStyle) {
        guard !papers.isEmpty else { return }
        let formatted = BibTeXFormatter.citations(for: papers, style: style, tagsByPaper: state.paperTags)
        ReaderClipboard.copy(formatted)
        status =
            papers.count == 1
            ? "已复制 \(style.rawValue) 引用"
            : "已复制 \(papers.count) 篇论文的 \(style.rawValue) 引用"
    }

    func citationMenuItems(for paper: Paper) -> [ReaderMenuItem] {
        [
            .action("BibTeX", icon: .citation) { self.copyCitation(for: paper, style: .bibTeX) },
            .action("APA", icon: .citation) { self.copyCitation(for: paper, style: .apa) },
            .action("IEEE", icon: .citation) { self.copyCitation(for: paper, style: .ieee) },
            .action("GB/T 7714", icon: .citation) { self.copyCitation(for: paper, style: .gb7714) },
            .action("CSL-JSON", icon: .citation) {
                if let data = try? BibliographyCodec.encodeCSLJSON(
                    papers: [paper], tagsByPaper: self.state.paperTags)
                {
                    ReaderClipboard.copy(String(decoding: data, as: UTF8.self))
                    self.status = "已复制 CSL-JSON 引用"
                }
            },
        ]
    }
}
