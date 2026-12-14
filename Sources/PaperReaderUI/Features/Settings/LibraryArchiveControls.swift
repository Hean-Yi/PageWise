import PaperReaderKit
import SwiftUI
import UniformTypeIdentifiers

struct LibraryArchiveControls: View {
    let model: ReaderModel
    private enum Action { case export, chooseBackup, restore }
    @State private var action = Action.export
    @State private var pick = false
    @State private var source: URL?
    @State private var busy = false
    @State private var result = ""
    @State private var failed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本地书库").font(.callout.weight(.medium))
            HStack {
                if let source {
                    Text(source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Button("选择恢复位置…") { choose(.restore) }
                    Button("取消") { self.source = nil }
                } else {
                    Button("检查原件") { run { try await model.checkOriginals() } }
                    Button("备份…") { choose(.export) }
                    Button("恢复到新目录…") { choose(.chooseBackup) }
                }
                if busy { ProgressView().controlSize(.small) }
            }.disabled(busy)
            Text("备份包含原件、笔记、对话与记忆，未加密。请选择可信的本地目录。恢复后保留当前书库。")
                .font(.caption).foregroundStyle(.secondary)
            if !result.isEmpty {
                Text(result).font(.caption).foregroundStyle(failed ? Color.red : Color.secondary)
                    .textSelection(.enabled)
            }
        }
        .fileImporter(isPresented: $pick, allowedContentTypes: [.folder]) { selection in
            do {
                let url = try selection.get()
                if action == .chooseBackup {
                    source = url
                    result = ""
                } else {
                    let backup = source
                    run { try await model.transferLibrary(from: backup, to: url) }
                }
            } catch {
                if (error as NSError).code != NSUserCancelledError {
                    failed = true
                    result = error.localizedDescription
                }
            }
        }
    }
    private func choose(_ option: Action) {
        action = option
        pick = true
    }
    private func run(_ operation: @escaping @MainActor () async throws -> String) {
        busy = true
        result = ""
        Task {
            defer {
                busy = false
                source = nil
            }
            do {
                result = try await operation()
                failed = false
            } catch {
                result = error.localizedDescription
                failed = true
            }
        }
    }
}
