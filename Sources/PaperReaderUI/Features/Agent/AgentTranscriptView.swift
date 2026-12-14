import PaperReaderKit
import SwiftUI

/// Give the lazy stack one stable, independently measured row per message part, including each selected result.
private struct TranscriptRow: Identifiable {
    enum Part: Hashable {
        case question, process, answer
        case result(UUID)
        case batchActions
        case clarification, status
    }

    struct ID: Hashable {
        let turn: UUID
        let part: Part
    }

    let id: ID
    let turn: AgentTurn
    let spacingBefore: CGFloat

    static func rows(for turns: [AgentTurn], activeQuestion: UUID?) -> [Self] {
        var rows: [Self] = []
        for turn in turns {
            func append(_ part: Part, spacing: CGFloat = 16) {
                rows.append(Self(id: ID(turn: turn.id, part: part), turn: turn, spacingBefore: spacing))
            }
            append(.question, spacing: rows.isEmpty ? 0 : 28)
            if !turn.activities.isEmpty || !turn.processNotes.isEmpty { append(.process) }
            if !turn.answer.isEmpty { append(.answer) }
            for (index, result) in turn.presentedResults.enumerated() {
                append(.result(result.id), spacing: index == 0 ? 16 : 8)
            }
            if !turn.presentedResults.isEmpty {
                append(.batchActions, spacing: 10)
            }
            if turn.clarification != nil, turn.id != activeQuestion { append(.clarification) }
            if turn.error != nil || (turn.isCancelled && turn.activities.last?.status != .cancelled) { append(.status) }
        }
        return rows
    }
}

struct AgentTranscriptView: View {
    let agent: LibraryAgent
    let activeQuestionID: UUID?
    let didNavigate: () -> Void
    let followUp: (AgentCard) -> Void
    let retry: (AgentTurn) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(
                        TranscriptRow.rows(
                            for: agent.turns,
                            activeQuestion: activeQuestionID)
                    ) { row in
                        content(row)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, row.spacingBefore)
                    }
                    if agent.isRunning, let last = agent.turns.last, last.activities.isEmpty,
                        last.processNotes.isEmpty, last.answer.isEmpty
                    {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            Text("正在准备回答…").font(.system(size: 11)).foregroundStyle(ReaderTheme.muted)
                        }.padding(.top, 16)
                    }
                    Color.clear.frame(height: 1).id("agent-bottom")
                }.padding(20)
            }
            .modifier(
                JumpToLatest(
                    target: .init(turn: agent.turns.last?.id, awaitsReply: agent.pendingClarificationTurnID != nil)
                ) { proxy.scrollTo("agent-bottom", anchor: .bottom) })
        }
    }

    @ViewBuilder private func content(_ row: TranscriptRow) -> some View {
        let turn = row.turn
        switch row.id.part {
        case .question:
            VStack(alignment: .leading, spacing: 5) {
                if let title = turn.referencedCardTitle {
                    Label(title, systemImage: "text.quote").font(.caption).foregroundStyle(ReaderTheme.muted)
                        .lineLimit(2)
                }
                Text(turn.question).font(.callout).lineSpacing(4)
            }
            .padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(ReaderTheme.elevated, in: RoundedRectangle(cornerRadius: 12))
            .agentCopyMenu(turn.question)
        case .process:
            AgentProcessView(turn: turn, isRunning: agent.isRunning && agent.turns.last?.id == turn.id)
        case .answer:
            AssistantMarkdownText(markdown: turn.answer)
        case .result(let id):
            if let result = turn.presentedResults.first(where: { $0.id == id }),
                let card = turn.cards.first(where: { $0.id == id })
            {
                AgentResultCard(result: result, group: card, agent: agent, didNavigate: didNavigate, followUp: followUp)
            }
        case .batchActions:
            turnBatchActions(for: turn)
        case .clarification:
            if let clarification = turn.clarification {
                Label(clarification.question, systemImage: "questionmark.bubble")
                    .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            }
        case .status:
            if let error = turn.error {
                VStack(alignment: .leading, spacing: 8) {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.system(size: 12)).foregroundStyle(ReaderTheme.muted)
                    Button("重新提问") { retry(turn) }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(ReaderTheme.accent)
                }
            } else {
                Text("已停止").font(.system(size: 11)).foregroundStyle(ReaderTheme.muted)
            }
        }
    }

    @ViewBuilder private func turnBatchActions(for turn: AgentTurn) -> some View {
        let presentedCards = turn.presentedResults.compactMap { item -> AgentCard? in
            guard let raw = turn.cards.first(where: { $0.id == item.id }) else { return nil }
            return agent.currentImportCard(raw)
        }
        let importableIDs = presentedCards.compactMap { card -> UUID? in
            guard card.kind == .onlineCandidate, card.canAttemptDownload,
                [.unprepared, .ready, .failed, .cancelled].contains(card.importState)
            else { return nil }
            return card.id
        }
        let activeImportIDs = presentedCards.compactMap { card -> UUID? in
            guard card.kind == .onlineCandidate,
                [.queued, .downloading, .importing].contains(card.importState)
            else { return nil }
            return card.id
        }
        let importedPaperIDs = Array(
            Set(
                presentedCards.compactMap { card -> UUID? in
                    guard let id = card.paperID,
                        card.kind != .onlineCandidate || card.importState == .imported
                    else { return nil }
                    return id
                }))
        let currentReadingID = agent.reader.selectedPaperID
        let comparePaperIDs: [UUID] = {
            var ids = importedPaperIDs
            if let currentReadingID, !ids.contains(currentReadingID) {
                ids.insert(currentReadingID, at: 0)
            }
            return Array(ids.prefix(6))
        }()
        if importableIDs.count >= 2 || !activeImportIDs.isEmpty || (comparePaperIDs.count >= 2 && !agent.isRunning) {
            HStack(spacing: 8) {
                if !activeImportIDs.isEmpty {
                    Button {
                        agent.cancelBatchImport(cardIDs: activeImportIDs)
                    } label: {
                        Label("取消导入（\(activeImportIDs.count)）", systemImage: "xmark.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ReaderTheme.muted)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(ReaderTheme.elevated, in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else if importableIDs.count >= 2 {
                    Button {
                        _ = agent.batchImport(cardIDs: importableIDs, shelfID: agent.reader.activeShelfID)
                    } label: {
                        Label("批量导入（\(importableIDs.count) 篇）", systemImage: "square.and.arrow.down.on.square")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ReaderTheme.accent)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(ReaderTheme.accent.opacity(0.1), in: Capsule())
                            .overlay(Capsule().strokeBorder(ReaderTheme.accent.opacity(0.35)))
                    }
                    .buttonStyle(.plain)
                    .help("一键排队下载并导入本轮全部未入库候选论文")
                }
                if comparePaperIDs.count >= 2 && !agent.isRunning {
                    Button {
                        agent.sendComparisonNoteRequest(paperIDs: comparePaperIDs)
                    } label: {
                        Label("对比并记笔记（\(comparePaperIDs.count) 篇）", systemImage: "tablecells.badge.ellipsis")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ReaderTheme.ink)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(ReaderTheme.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(ReaderTheme.line))
                    }
                    .buttonStyle(.plain)
                    .help("核对这几篇已入库论文的原文，生成对比矩阵并保存为可定位出处的阅读笔记")
                }
                Spacer(minLength: 0)
            }
        }
    }

}

struct JumpToLatest: ViewModifier {
    struct Target: Equatable {
        let turn: UUID?
        let awaitsReply: Bool
    }

    let target: Target
    let jump: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasMoreBelow = false
    @State private var readerScrolled = false

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .tracking { readerScrolled = true }
            }
            .onChange(of: target) { previous, current in
                guard current.turn != nil else { return }
                if previous.turn != current.turn {
                    readerScrolled = false
                    jump()
                } else if current.awaitsReply && !readerScrolled {
                    jump()
                }
            }
            // A lazy answer can replace its estimated height after the clarification is inserted.
            // Re-anchor on subsequent layout passes only until the reader takes over.
            .task(id: target) {
                guard target.awaitsReply else { return }
                for delay in [30, 90, 180, 320] {
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                    guard !readerScrolled else { return }
                    jump()
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) {
                $0.contentSize.height
            } action: { _, _ in
                if target.awaitsReply && !readerScrolled { jump() }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY > 48
            } action: { _, hasMore in
                hasMoreBelow = hasMore
            }
            .overlay(alignment: .bottomTrailing) {
                Button {
                    readerScrolled = false
                    withAnimation(ReaderMotion.navigation(reduceMotion), jump)
                } label: {
                    Label {
                        Text("前往最新消息")
                    } icon: {
                        ReaderActionSymbol("arrow.down")
                    }
                }
                .labelStyle(.iconOnly).readerFloatingButton(.circle)
                .help("前往最新消息")
                .opacity(hasMoreBelow ? 1 : 0)
                .animation(ReaderMotion.feedback(reduceMotion), value: hasMoreBelow)
                .disabled(!hasMoreBelow).allowsHitTesting(hasMoreBelow).accessibilityHidden(!hasMoreBelow)
                .padding(.trailing, 15).padding(.bottom, 6)
            }
    }
}

extension View {
    func agentCopyMenu(_ text: String) -> some View {
        readerContextMenu(
            "文本操作",
            items: [
                .action("复制") { ReaderClipboard.copy(text) }
            ])
    }
}
