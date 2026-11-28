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
        ReaderClipboard.copy(BibTeXFormatter.entry(for: paper, tags: state.tags(for: paper.id)))
        status = "已复制 BibTeX 引用"
    }
}
