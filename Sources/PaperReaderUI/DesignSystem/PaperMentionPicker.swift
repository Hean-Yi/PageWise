import PaperReaderKit
import SwiftUI

/// Shared horizontal pill strip of `@`-pinned papers for both Library Agent and Paper Assistant.
struct PinnedPaperChips: View {
    let pinnedIDs: [UUID]
    let papers: [Paper]
    let onRemove: (UUID) -> Void

    var body: some View {
        if !pinnedIDs.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(pinnedIDs, id: \.self) { id in
                        if let paper = papers.first(where: { $0.id == id }) {
                            HStack(spacing: 5) {
                                Text("@" + paper.displayTitle).lineLimit(1).frame(maxWidth: 160)
                                Button {
                                    onRemove(id)
                                } label: {
                                    ReaderIcon(.close, size: 11)
                                }
                                .buttonStyle(.plain)
                            }
                            .font(.caption).foregroundStyle(ReaderTheme.accent)
                            .padding(.vertical, 4).padding(.horizontal, 8)
                            .background(ReaderTheme.accent.opacity(0.10), in: Capsule())
                        }
                    }
                }
            }
        }
    }
}

/// Shared `@ 论文` picker button and filterable popover used by both assistant composers.
struct PaperMentionPickerButton: View {
    let papers: [Paper]
    let pinnedIDs: [UUID]
    let maxSelection: Int
    let isDisabled: Bool
    let onToggle: (UUID) -> Void
    let onClear: () -> Void
    @State private var isPresented = false
    @State private var filter = ""

    var body: some View {
        if !papers.isEmpty {
            Button {
                filter = ""
                isPresented.toggle()
            } label: {
                Label("论文", systemImage: "at").font(.caption.weight(.medium))
                    .padding(.horizontal, 8).frame(minHeight: 28)
            }
            .readerIconButtonStyle(.plain)
            .foregroundStyle(pinnedIDs.isEmpty ? ReaderTheme.muted : ReaderTheme.accent)
            .help("点选多篇论文进行横向对比或针对性提问（最多 \(maxSelection) 篇）")
            .disabled(isDisabled)
            .popover(isPresented: $isPresented) {
                popoverContent
            }
        }
    }

    private var popoverContent: some View {
        let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = papers.filter {
            trimmed.isEmpty || $0.displayTitle.localizedCaseInsensitiveContains(trimmed)
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("选择对比论文（最多 \(maxSelection) 篇）").font(.caption.weight(.semibold))
                Spacer()
                if !pinnedIDs.isEmpty {
                    Button("清空", action: onClear).buttonStyle(.borderless).font(.caption)
                }
            }
            TextField("筛选书库论文…", text: $filter)
                .textFieldStyle(.plain).font(.callout)
                .padding(.horizontal, 8).frame(height: 30)
                .background(ReaderTheme.canvas, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ReaderTheme.line))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(filtered) { paper in
                        let selected = pinnedIDs.contains(paper.id)
                        Button {
                            onToggle(paper.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? ReaderTheme.accent : ReaderTheme.muted)
                                Text(paper.displayTitle).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 5).padding(.horizontal, 6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12).frame(width: 290, height: 280)
        .readerPopupSurface()
    }
}
