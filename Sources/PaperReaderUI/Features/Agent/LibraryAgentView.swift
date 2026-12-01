import PaperReaderKit
import SwiftUI

struct LibraryAgentView: View {
    @Bindable var agent: LibraryAgent
    @Bindable var model: ReaderModel
    @Binding var draft: String
    let openSettings: ((@MainActor () -> Void)?) -> Void
    let didNavigate: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var composerFocused: Bool
    @State private var choicesContentHeight: CGFloat?

    private var isConfigured: Bool {
        model.isModelReadyForRequests
    }

    private var clarificationTurn: AgentTurn? {
        guard agent.pendingClarificationTurnID != nil, agent.followUpCardID == nil else { return nil }
        return agent.turns.last
    }

    var body: some View {
        let pending = clarificationTurn
        return GeometryReader { area in
            VStack(spacing: 0) {
                if agent.turns.isEmpty {
                    ScrollView { welcome.padding(20) }
                } else {
                    AgentTranscriptView(
                        agent: agent, activeQuestionID: pending?.id, didNavigate: didNavigate,
                        followUp: prepareFollowUp,
                        retry: { turn in
                            agent.clearFollowUp()
                            if let id = turn.referencedCardID { _ = agent.prepareFollowUp(cardID: id) }
                            draft = turn.question
                            composerFocused = true
                        })
                }
                composer(prompt: pending?.clarification, choicesHeight: max(76, area.size.height * 0.43)).padding(12)
            }
        }
        .background(ReaderTheme.canvas).foregroundStyle(ReaderTheme.ink)
        .paperDeletionConfirmation()
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !isConfigured {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(ReaderTheme.accent)
                    Text("配置模型服务后即可使用科研助理").font(.caption).foregroundStyle(ReaderTheme.muted)
                    Spacer(minLength: 4)
                    Button("去设置") { openSettings(nil) }
                        .buttonStyle(.borderless).font(.caption.weight(.medium))
                }
                .padding(11)
                .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ReaderTheme.line))
            }
            VStack(spacing: 0) {
                suggestion("按主题整理书库", icon: "books.vertical", prompt: "帮我把未分类的论文按研究主题归到合适的书架。")
                suggestion("检索阅读笔记", icon: "note.text", prompt: "我之前在哪些笔记里讨论过注意力机制？")
                suggestion("在线查找论文", icon: "globe", prompt: "帮我在线查找 Attention Is All You Need")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func suggestion(_ label: String, icon: String, prompt: String) -> some View {
        AssistantSuggestion(title: label, systemImage: icon) {
            draft = prompt
            composerFocused = true
        }
    }

    private func prepareFollowUp(_ card: AgentCard) {
        let prepared = withAnimation(ReaderMotion.disclosure(reduceMotion)) { agent.prepareFollowUp(cardID: card.id) }
        guard prepared else { return }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if card.readingNoteID != nil {
                draft = "这条阅读笔记和上面的判断有什么联系？"
            } else {
                draft = card.kind == .evidence ? "这段原文如何支持上面的回答？" : "这篇论文与我的问题有什么关联？"
            }
        }
        composerFocused = true
    }

    private func composer(prompt: AgentClarification?, choicesHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let prompt {
                ScrollView {
                    choices(prompt)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: {
                            choicesContentHeight = $0
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(choicesContentHeight ?? choicesHeight, choicesHeight))
                Divider()
            }
            PinnedPaperChips(
                pinnedIDs: agent.pinnedPaperIDs, papers: model.state.papers,
                onRemove: { agent.togglePinnedPaper($0) })
            if agent.pinnedPaperIDs.count >= 2 && !agent.isRunning {
                Button {
                    let comparePrompt =
                        "请基于我通过 @ 选定的这几篇论文，分别核对原文后生成一张结构化 Markdown 对比矩阵表，列明：研究问题、核心方法、数据集与实验设置、关键量化指标、主要局限与适用边界，最后总结它们之间的联系与分歧。"
                    guard isConfigured else {
                        openSettings {
                            agent.send(comparePrompt)
                        }
                        return
                    }
                    agent.send(comparePrompt)
                } label: {
                    Label("生成多篇对比矩阵", systemImage: "tablecells")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ReaderTheme.accent)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(ReaderTheme.accent.opacity(0.1), in: Capsule())
                        .overlay(Capsule().strokeBorder(ReaderTheme.accent.opacity(0.35)))
                }
                .buttonStyle(.plain)
                .help("基于已选中的多篇论文生成结构化 Markdown 对比表")
            }
            if let source = agent.followUpCard {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote").foregroundStyle(ReaderTheme.accent).accessibilityHidden(true)
                    Text(source.displayTitle).lineLimit(1)
                    Spacer(minLength: 2)
                    Button {
                        withAnimation(ReaderMotion.disclosure(reduceMotion)) { agent.clearFollowUp() }
                    } label: {
                        ReaderIcon(.close, size: 13).readerIconTarget(macOS: 22)
                    }
                    .readerPlainButton(cornerRadius: 6).accessibilityLabel("移除追问来源").help("移除追问来源")
                }
                .font(.caption).foregroundStyle(ReaderTheme.muted)
                .padding(.vertical, 5).padding(.horizontal, 8).background(ReaderTheme.elevated, in: Capsule())
            }
            TextField(
                prompt == nil ? "问一个问题，或找一篇论文…" : "写下你的回答…", text: $draft, axis: .vertical
            )
            .textFieldStyle(.plain).font(.body).lineLimit(3...5)
            .frame(minHeight: prompt == nil ? 52 : 40, alignment: .top)
            .focused($composerFocused).onSubmit(send)
            .accessibilityLabel(prompt == nil ? "向书库 Agent 提问" : "自定义回答")
            HStack {
                if !agent.turns.isEmpty {
                    Button {
                        agent.reset()
                        draft = ""
                        composerFocused = true
                    } label: {
                        ReaderActionSymbol("square.and.pencil").frame(minWidth: 30, minHeight: 30)
                    }.readerIconButtonStyle(.plain).foregroundStyle(ReaderTheme.muted)
                        .help("新对话").accessibilityLabel("新对话")
                }
                PaperMentionPickerButton(
                    papers: model.state.papers, pinnedIDs: agent.pinnedPaperIDs, maxSelection: 6,
                    isDisabled: agent.isRunning, onToggle: { agent.togglePinnedPaper($0) },
                    onClear: { agent.clearPinnedPapers() })
                Spacer(minLength: 6)
                Button {
                    if agent.isRunning { agent.cancel() } else { send() }
                } label: {
                    ReaderActionSymbol(agent.isRunning ? "stop.fill" : "arrow.up")
                        .font(agent.isRunning ? .system(size: 11) : .body.weight(.semibold))
                        .contentTransition(reduceMotion ? .identity : .opacity)
                        .animation(ReaderMotion.feedback(reduceMotion), value: agent.isRunning)
                }
                .readerIconButtonStyle(AssistantSendButtonStyle())
                .disabled(!agent.isRunning && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(agent.isRunning ? "停止生成" : "发送问题（Return 发送，Option+Return 换行）")
                .accessibilityLabel(agent.isRunning ? "停止 Agent" : "发送给 Agent")
            }
        }
        .assistantComposerSurface(emphasized: composerFocused || prompt != nil)
    }

    private func choices(_ prompt: AgentClarification) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.bubble.fill")
                    .foregroundStyle(ReaderTheme.accent).accessibilityHidden(true)
                Text(prompt.question).font(.headline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            }.padding(.bottom, 9)
            ForEach(prompt.options, id: \.self) { option in
                Button {
                    draft = option
                    send()
                } label: {
                    HStack {
                        Text(option).font(.body)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        ReaderActionSymbol("arrow.up.right").font(.caption.weight(.semibold))
                            .foregroundStyle(ReaderTheme.accent).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).contentShape(Rectangle())
                }
                .readerIconButtonStyle(AssistantToolButtonStyle(embedded: true))
                if option != prompt.options.last { Divider() }
            }
        }
    }

    private func send() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !agent.isRunning else { return }
        let followUpID = agent.followUpCard?.id
        guard isConfigured else {
            openSettings {
                guard !agent.isRunning else { return }
                agent.send(question, referencing: followUpID)
                if agent.isRunning { draft = "" }
            }
            return
        }
        agent.send(question, referencing: followUpID)
        if agent.isRunning { draft = "" }
    }
}
