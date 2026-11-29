import Foundation
import PaperReaderKit

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

enum ReaderClipboard {
    @MainActor static func copy(_ string: String) {
        #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(string, forType: .string)
        #else
            UIPasteboard.general.string = string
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
}
