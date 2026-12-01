import PaperReaderKit
import SwiftUI
import UniformTypeIdentifiers

/// A selected result always keeps the identity and actions of its registered source.
struct AgentResultCard: View {
    let result: AgentPresentedResult
    let group: AgentCard
    let agent: LibraryAgent
    let didNavigate: () -> Void
    let followUp: (AgentCard) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.requestPaperDeletion) private var requestPaperDeletion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsExcerpt = false
    @State private var selectedVersion: UUID?
    @State private var choosingLocalPDFs = false
    @State private var confirmingRemoval = false
    @State private var pendingShelfRemoval: AgentCard?

    private var versions: [AgentCard] {
        [group] + group.alternateVersionIDs.compactMap { agent.card($0) }
    }

    private var selectedCard: AgentCard {
        if let selectedVersion, group.alternateVersionIDs.contains(selectedVersion),
            let card = agent.card(selectedVersion)
        {
            return card
        }
        return agent.currentImportCard(group)
    }

    private func versionLabel(_ item: AgentCard) -> String {
        let suffix = item.sourceURL.flatMap { ArxivClient.versionedIdentifier($0.absoluteString) }?
            .split(separator: "v").last
        let version = suffix.map { "v" + String($0) }
        return [item.sourceName, version, item.year].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func purpose(for card: AgentCard) -> (title: String, icon: AssistantToolTile.Icon) {
        switch card.readingNoteID == nil ? result.purpose : .readingNote {
        case .recommendation: ("推荐论文", .system("bookmark"))
        case .citation: ("引用原文", .reader(.citation))
        case .match: ("检索结果", card.kind == .onlineCandidate ? .system("globe") : .reader(.library))
        case .navigation: ("定位论文", .system("location"))
        case .importAction: ("导入论文", .system("arrow.down.doc"))
        case .readingNote: ("阅读笔记", .reader(.notebook))
        case .localImport: ("导入本地 PDF", .system("doc.badge.plus"))
        case .removal:
            if case .shelf = card.removal { ("移除书架", .reader(.delete)) } else { ("删除论文", .reader(.delete)) }
        }
    }

    private func metadata(for card: AgentCard) -> String? {
        if card.kind == .onlineCandidate {
            let link =
                !card.canAttemptDownload || card.importState == .failed
                ? PaperCandidate.landingPageLabel(for: card.sourceURL) : nil
            return [card.sourceName, card.year, link].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return card.sourcePage.map { "第 \($0) 页" }
    }

    var body: some View {
        let card = selectedCard
        if let id = card.researchMemoryID {
            if let item = agent.reader.state.memories.first(where: { $0.id == id && !$0.deleted }) {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(ReaderMotion.disclosure(reduceMotion)) { showsExcerpt.toggle() }
                    } label: {
                        AssistantToolTile(
                            tool: "研究记忆", icon: .reader(.notebook), title: "待查研究问题",
                            detail: showsExcerpt ? nil : item.text, metadata: nil, accessory: "chevron.down",
                            accessoryRotation: .degrees(showsExcerpt ? 180 : 0))
                    }
                    .readerIconButtonStyle(AssistantToolButtonStyle(embedded: true)).accessibilityHint("展开以查看来源或编辑")
                    if showsExcerpt {
                        MemoryView(model: agent.reader, onlyID: id) { paperID in
                            agent.reader.select(paperID)
                            didNavigate()
                        }
                    }
                }.assistantToolSurface()
            } else {
                Label("研究问题已删除", readerIcon: .notebook, size: 14).font(.caption).foregroundStyle(ReaderTheme.muted)
            }
        } else if let paperID = card.paperID, card.kind != .onlineCandidate,
            !agent.reader.state.papers.contains(where: { $0.id == paperID })
        {
            Label("论文已从书库删除", readerIcon: .delete, size: 14)
                .font(.caption).foregroundStyle(ReaderTheme.muted)
        } else if card.readingNoteID != nil && !agent.canOpen(card) {
            Label("笔记已删除或原文不可用", readerIcon: .notebook, size: 14)
                .font(.caption).foregroundStyle(ReaderTheme.muted)
        } else {
            resultTile(for: card)
        }
    }

    private func resultTile(for card: AgentCard) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !group.alternateVersionIDs.isEmpty {
                ReaderPopupMenu(
                    "选择论文版本",
                    items: versions.map { version in
                        .action(versionLabel(version), selected: version.id == card.id) { selectedVersion = version.id }
                    }
                ) {
                    ReaderMenuValueLabel(versionLabel(card))
                }
                .fixedSize().font(.caption)
                .padding(.leading, 12).padding(.top, 8).accessibilityValue(versionLabel(card))
            }
            if card.removal != nil || card.localImportDestination != nil {
                label(for: card, accessory: nil)
            } else {
                primaryAction(for: card)
            }
            if let error = card.importError {
                Text(error).font(.caption).foregroundStyle(ReaderTheme.muted)
                    .padding(.horizontal, 12).padding(.bottom, 7).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                if let removal = card.removal {
                    removalAction(removal, for: card)
                } else if let destination = card.localImportDestination {
                    localImportAction(destination, for: card)
                } else {
                    if card.kind == .onlineCandidate {
                        importAction(for: card)
                        Spacer(minLength: 4)
                    }
                    Button {
                        followUp(card)
                    } label: {
                        Label("追问", readerIcon: .discussion, size: 14)
                    }
                    .readerIconButtonStyle(.borderless).foregroundStyle(ReaderTheme.muted)
                    .help("基于这项结果追问").accessibilityLabel("基于《\(card.displayTitle)》追问")
                    .disabled(agent.isRunning)
                }
            }
            .labelStyle(.titleAndIcon).font(.caption).padding(.horizontal, 12).padding(.bottom, 9)
            if card.canAttemptDownload && card.importState == .failed {
                fileImportAction(for: card).font(.caption).padding(.horizontal, 12).padding(.bottom, 9)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous)).assistantToolSurface()
    }

    @ViewBuilder private func primaryAction(for card: AgentCard) -> some View {
        if card.kind == .onlineCandidate, let url = card.sourceURL {
            Button {
                openURL(url)
            } label: {
                label(for: card, accessory: "arrow.up.right")
            }
            .readerIconButtonStyle(AssistantToolButtonStyle(embedded: true)).help(
                PaperCandidate.landingPageLabel(for: url)
            )
            .accessibilityHint("在浏览器中查看论文")
        } else if agent.canOpen(card) {
            Button {
                open(card)
            } label: {
                label(for: card, accessory: "chevron.forward")
            }
            .readerIconButtonStyle(AssistantToolButtonStyle(embedded: true)).help(card.displayTitle)
            .accessibilityHint("在阅读器中打开")
        } else if !card.excerpt.isEmpty {
            Button {
                withAnimation(ReaderMotion.disclosure(reduceMotion)) { showsExcerpt.toggle() }
            } label: {
                label(for: card, accessory: "chevron.down", accessoryRotation: .degrees(showsExcerpt ? 180 : 0))
            }
            .readerIconButtonStyle(AssistantToolButtonStyle(embedded: true))
            .accessibilityHint(showsExcerpt ? "收起摘录" : "查看完整摘录")
            if showsExcerpt {
                SearchMatchText(card.excerpt, query: card.searchQuery).font(.callout).textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }
        } else {
            label(for: card, accessory: nil)
        }
    }

    private func label(for card: AgentCard, accessory: String?, accessoryRotation: Angle = .zero) -> some View {
        let purpose = purpose(for: card)
        let detail: String?
        if let id = card.readingNoteID, let paperID = card.paperID {
            detail = agent.reader.referencedReadingNote(id: id, paperID: paperID).map { note in
                ReadingNoteSummary.text(card.noteModifiedAt == note.modifiedAt ? card.excerpt : note.markdown)
            }
        } else {
            detail = card.kind == .onlineCandidate ? card.authors : (showsExcerpt ? nil : card.excerpt)
        }
        return VStack(alignment: .leading, spacing: 0) {
            AssistantToolTile(
                tool: purpose.title, icon: purpose.icon, title: card.displayTitle, detail: detail,
                metadata: metadata(for: card), accessory: accessory, accessoryRotation: accessoryRotation,
                detailLines: result.purpose == .readingNote ? 1 : 2,
                searchQuery: card.searchQuery)
            if let reason = result.reason, !reason.isEmpty {
                Text(reason).font(.caption).lineSpacing(2).foregroundStyle(ReaderTheme.ink)
                    .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 9)
            }
        }
        .contentShape(Rectangle()).accessibilityElement(children: .combine)
    }

    private func open(_ card: AgentCard) {
        if agent.open(cardID: card.id) { didNavigate() }
    }

    @ViewBuilder private func removalAction(_ removal: AgentCard.Removal, for card: AgentCard) -> some View {
        let title =
            switch removal {
            case .paper: "删除论文…"
            case .shelf: "移除书架"
            }
        if card.removalCompleted {
            Label("已完成", systemImage: "checkmark").foregroundStyle(ReaderTheme.muted)
        } else if confirmingRemoval {
            ProgressView().controlSize(.mini)
        } else if !agent.canConfirmRemoval(card) {
            Text("请求已失效").foregroundStyle(ReaderTheme.muted)
        } else {
            Button(role: .destructive) {
                switch removal {
                case .paper:
                    requestPaperDeletion?(PaperDeletionRequest(title: card.displayTitle) { await confirmRemoval(card) })
                case .shelf:
                    pendingShelfRemoval = card
                }
            } label: {
                Label {
                    Text(title)
                } icon: {
                    ReaderIcon(.delete, size: 14)
                }
            }
            .readerIconButtonStyle(.bordered)
            .accessibilityLabel("\(title)：\(card.displayTitle)")
            .confirmationDialog(
                "移除书架“\(pendingShelfRemoval?.displayTitle ?? "")”？",
                isPresented: Binding(
                    get: { pendingShelfRemoval != nil },
                    set: { if !$0 { pendingShelfRemoval = nil } }),
                titleVisibility: .visible
            ) {
                Button("移除书架", role: .destructive) {
                    if let target = pendingShelfRemoval {
                        pendingShelfRemoval = nil
                        Task { await confirmRemoval(target) }
                    }
                }
                Button("取消", role: .cancel) { pendingShelfRemoval = nil }
            } message: {
                Text("仅移除书架分类，书架内的论文、批注与笔记都会保留在「全部论文」中。")
            }
        }
    }

    private func confirmRemoval(_ card: AgentCard) async {
        guard !confirmingRemoval else { return }
        confirmingRemoval = true
        defer { confirmingRemoval = false }
        _ = await agent.confirmRemoval(cardID: card.id)
    }

    @ViewBuilder private func localImportAction(_ destination: AgentCard.ImportDestination, for card: AgentCard)
        -> some View
    {
        if case .shelf(let id) = destination,
            !agent.reader.state.shelves.contains(where: { $0.id == id && $0.name == card.title })
        {
            Text("目标书架已变化").foregroundStyle(ReaderTheme.muted)
        } else if card.importState == .importing {
            ProgressView().controlSize(.mini)
            Text("正在导入").foregroundStyle(ReaderTheme.muted)
        } else if card.importState == .imported {
            Label("已导入", systemImage: "checkmark").foregroundStyle(ReaderTheme.muted)
        } else {
            Button {
                choosingLocalPDFs = true
            } label: {
                Label("选择 PDF 并导入", systemImage: "folder").labelStyle(ReaderSymbolLabelStyle())
            }
            .readerIconButtonStyle(.bordered).disabled(agent.reader.isImporting)
            .fileImporter(isPresented: $choosingLocalPDFs, allowedContentTypes: [.pdf], allowsMultipleSelection: true) {
                result in
                switch result {
                case .success(let urls):
                    if !urls.isEmpty { Task { await agent.importLocalPDFs(urls, cardID: card.id) } }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled {
                        agent.reader.message = error.localizedDescription
                    }
                }
            }
        }
    }

    @ViewBuilder private func importAction(for card: AgentCard) -> some View {
        switch card.importState {
        case .queued, .downloading, .importing:
            let status =
                card.importState == .queued
                ? "等待导入" : (card.importState == .importing ? "正在入库" : (card.hasDownload ? "下载中" : "获取开放全文"))
            ReaderDownloadLabel(title: status, receiving: true).foregroundStyle(ReaderTheme.muted)
            if card.importState != .queued { ProgressView().controlSize(.mini) }
            let cancelTitle = card.importState == .queued ? "取消排队" : "停止导入"
            Button {
                agent.cancelImport(cardID: card.id)
            } label: {
                ReaderActionSymbol("stop.circle")
            }
            .readerIconButtonStyle(.borderless).help(cancelTitle).accessibilityLabel(
                "\(cancelTitle) \(card.displayTitle)")
        case .imported:
            Button {
                open(card)
            } label: {
                Label("在书库打开", readerIcon: .library)
            }
            .readerIconButtonStyle(.bordered).disabled(!agent.canOpen(card))
            .accessibilityHint(card.displayTitle)
        case .unprepared, .ready, .failed, .cancelled:
            let cardID = card.id
            if card.canAttemptDownload {
                let title = card.importState == .failed || card.importState == .cancelled ? "重新下载" : "下载并导入"
                Button {
                    agent.confirmImport(cardID: cardID)
                } label: {
                    ReaderDownloadLabel(title: title)
                }
                .readerIconButtonStyle(.borderedProminent).tint(ReaderTheme.accent).disabled(!card.canImport)
                .help("下载并添加到书库").accessibilityHint(card.displayTitle)
            } else {
                fileImportAction(for: card)
            }
        }
    }

    private func fileImportAction(for card: AgentCard) -> some View {
        PublisherPDFImportButton(
            importFile: { agent.importPublisherPDF($0, cardID: card.id) },
            onFailure: { agent.publisherFileSelectionFailed($0, cardID: card.id) }
        )
        .id(card.id).accessibilityHint(card.displayTitle)
    }
}
