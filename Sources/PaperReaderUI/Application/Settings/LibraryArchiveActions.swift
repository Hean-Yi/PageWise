import Foundation
import PaperReaderKit

extension ReaderModel {
    func checkOriginals() async throws -> String {
        let papers = searchablePapers
        let problems = try await LibraryArchive.problems(in: root, papers: papers)
        guard problems.isEmpty else {
            throw ReaderError.message("有 \(problems.count) 篇原件缺失或校验失败，包括 " + problems.prefix(3).joined(separator: "、"))
        }
        return "已核验 \(papers.count) 篇原始 PDF。"
    }
    func transferLibrary(from backup: URL?, to parent: URL) async throws -> String {
        let source = backup?.startAccessingSecurityScopedResource() == true
        let destination = parent.startAccessingSecurityScopedResource()
        defer {
            if source { backup?.stopAccessingSecurityScopedResource() }
            if destination { parent.stopAccessingSecurityScopedResource() }
        }
        if let backup {
            let restored = try await LibraryArchive.restore(from: backup, to: parent)
            return "已校验并恢复到 \(restored.path)。当前书库未切换。"
        }
        guard pendingImportIDs.isEmpty else { throw ReaderError.message("请等论文导入完成后再备份。") }
        await flushReadingPosition()
        await flushConversation()
        guard await save() else { throw ReaderError.message("本地更改未能保存，已停止备份。") }
        let url = try await LibraryArchive.export(store: store, to: parent)
        return "备份完成，位置为 \(url.path)"
    }
}
