import PaperReaderKit
import SwiftUI

/// Year-stratified scholarly lineage & cross-paper knowledge graph sheet scoped to the active
/// shelf or library view. Avoids cluttered force-directed hairballs by organizing papers along
/// chronological tiers with on-demand neighbor highlighting and grounded evidence citations.
struct ShelfKnowledgeGraphView: View {
    private enum RelationFilter: String, CaseIterable, Identifiable {
        case all = "全部关联"
        case citations = "引用与引文"
        case notes = "笔记关联"
        case semantic = "语义论断"

        var id: String { rawValue }

        var relations: Set<KnowledgeGraphEdge.Relation>? {
            switch self {
            case .all: nil
            case .citations: [.cites, .bibliographicCoupling, .sharedAuthor]
            case .notes: [.noteLinks, .comparedWith]
            case .semantic: [.improvesOver, .conflictsWith, .evaluatesOn, .extends, .reproduces, .mentions]
            }
        }
    }

    @Bindable var model: ReaderModel
    let scopeTitle: String
    let paperIDs: [UUID]
    let onOpenPaper: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var snapshot = KnowledgeGraphSnapshot()
    @State private var filter: RelationFilter = .all
    @State private var selectedPaperID: UUID?
    @State private var isExtractingSemantic = false
    @State private var statusBanner: String?

    private var paperIDSet: Set<UUID> { Set(paperIDs) }

    private var scopedPapers: [Paper] {
        paperIDs.compactMap { model.paper(byID: $0) }
    }

    private var yearBuckets: [(yearLabel: String, sortKey: Int, papers: [Paper])] {
        let grouped = Dictionary(grouping: scopedPapers) { paper -> Int in
            paper.bibliographic?.year ?? 0
        }
        return grouped.map { year, list in
            let label = year > 0 ? "\(year)" : "年份待补全"
            let ordered = list.sorted {
                $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending
            }
            return (label, year, ordered)
        }
        .sorted { lhs, rhs in
            if lhs.sortKey == 0 { return false }
            if rhs.sortKey == 0 { return true }
            return lhs.sortKey < rhs.sortKey
        }
    }

    private var selectedNeighbors: [KnowledgeGraphNeighbor] {
        guard let selectedPaperID else { return [] }
        return KnowledgeGraphEngine.neighbors(
            of: selectedPaperID, in: snapshot, allowedRelations: filter.relations, limit: 20)
    }

    private var connectedPaperIDs: Set<UUID> {
        Set(selectedNeighbors.compactMap(\.node.paperID))
    }

    private var neighborCountByPaperID: [UUID: Int] {
        let allowed = filter.relations
        let scopedSet = paperIDSet
        var dedupedByPaper: [UUID: Set<String>] = [:]
        for edge in snapshot.activeEdges {
            if let allowed, !allowed.contains(edge.relation) { continue }
            if edge.sourceID.hasPrefix("paper:"),
                let srcUUID = UUID(uuidString: String(edge.sourceID.dropFirst(6))),
                scopedSet.contains(srcUUID)
            {
                dedupedByPaper[srcUUID, default: []].insert("\(edge.targetID)|\(edge.relation.rawValue)|out")
            }
            if edge.targetID.hasPrefix("paper:"),
                let tgtUUID = UUID(uuidString: String(edge.targetID.dropFirst(6))),
                scopedSet.contains(tgtUUID)
            {
                dedupedByPaper[tgtUUID, default: []].insert("\(edge.sourceID)|\(edge.relation.rawValue)|in")
            }
        }
        return dedupedByPaper.mapValues(\.count)
    }

    private var scopedActiveEdgeCount: Int {
        let allowed = filter.relations
        let scopedNodeIDs = Set(paperIDs.map(KnowledgeGraphNode.paperNodeID))
        return snapshot.activeEdges.filter { edge in
            if let allowed, !allowed.contains(edge.relation) { return false }
            return scopedNodeIDs.contains(edge.sourceID) || scopedNodeIDs.contains(edge.targetID)
        }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if let statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(ReaderTheme.accent)
                    Text(statusBanner).font(.caption).foregroundStyle(ReaderTheme.ink)
                    Spacer()
                    Button {
                        self.statusBanner = nil
                    } label: {
                        ReaderIcon(.close, size: 11)
                    }
                    .buttonStyle(.plain).foregroundStyle(ReaderTheme.muted)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(ReaderTheme.surface)
                Divider()
            }
            HStack(spacing: 0) {
                timelineCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                detailSidebar
                    .frame(width: 310)
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        .background(ReaderTheme.canvas)
        .foregroundStyle(ReaderTheme.ink)
        .task {
            snapshot = await model.refreshKnowledgeGraph()
            if selectedPaperID == nil {
                selectedPaperID = scopedPapers.first?.id
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(scopeTitle) · 关联脉络")
                    .font(ReaderTheme.editorial(19, weight: .semibold))
                Text("\(scopedPapers.count) 篇论文 · \(scopedActiveEdgeCount) 条有效关联")
                    .font(.caption).foregroundStyle(ReaderTheme.muted)
            }
            Spacer(minLength: 8)
            Picker("关联筛选", selection: $filter) {
                ForEach(RelationFilter.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 320)

            Button {
                Task { await runSemanticExtraction() }
            } label: {
                if isExtractingSemantic {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("提炼中…")
                    }
                } else {
                    Label("提炼语义关联", systemImage: "sparkles")
                }
            }
            .disabled(isExtractingSemantic || !model.isModelReadyForRequests)
            .help(model.isModelReadyForRequests ? "从当前书架已有阅读笔记中增量提炼方法/结论语义关联（使用轻量模型）" : "请先在设置中配置模型服务")

            Button {
                dismiss()
            } label: {
                ReaderIcon(.close, size: 14).readerIconTarget(macOS: 28)
            }
            .readerIconButtonStyle(.plain).foregroundStyle(ReaderTheme.muted)
            .accessibilityLabel("关闭关联脉络")
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .background(ReaderTheme.surface)
    }

    private var timelineCanvas: some View {
        let counts = neighborCountByPaperID
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if scopedActiveEdgeCount == 0 {
                    HStack(spacing: 10) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .foregroundStyle(ReaderTheme.accent)
                        Text("导入含参考文献的论文、在笔记中添加跨论文引用，或点击右上角「提炼语义关联」，即可在此按年份浏览论文脉络。")
                            .font(.caption).foregroundStyle(ReaderTheme.muted)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ReaderTheme.line))
                }
                ForEach(yearBuckets, id: \.yearLabel) { bucket in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(bucket.yearLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ReaderTheme.accent)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(ReaderTheme.accent.opacity(0.12), in: Capsule())
                            Rectangle().fill(ReaderTheme.line).frame(height: 1)
                        }
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 12)],
                            alignment: .leading, spacing: 12
                        ) {
                            ForEach(bucket.papers) { paper in
                                paperNodeCard(paper, neighborCount: counts[paper.id] ?? 0)
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
    }

    private func paperNodeCard(_ paper: Paper, neighborCount: Int) -> some View {
        let isSelected = selectedPaperID == paper.id
        let isNeighbor = connectedPaperIDs.contains(paper.id)
        return Button {
            selectedPaperID = paper.id
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(paper.displayTitle)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(ReaderTheme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    if let authors = paper.bibliographic?.formattedAuthors, !authors.isEmpty {
                        Text(authors).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if neighborCount > 0 {
                        Label("\(neighborCount)", systemImage: "link")
                            .foregroundStyle(isSelected || isNeighbor ? ReaderTheme.accent : ReaderTheme.muted)
                    }
                }
                .font(.caption2).foregroundStyle(ReaderTheme.muted)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected
                    ? ReaderTheme.accent.opacity(0.12)
                    : isNeighbor ? ReaderTheme.surface : ReaderTheme.surface.opacity(0.75),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10).strokeBorder(
                    isSelected
                        ? ReaderTheme.accent
                        : isNeighbor ? ReaderTheme.accent.opacity(0.55) : ReaderTheme.line,
                    lineWidth: isSelected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
    }

    private var detailSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let paperID = selectedPaperID, let paper = model.paper(byID: paperID) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(paper.displayTitle)
                        .font(ReaderTheme.editorial(16, weight: .semibold))
                        .lineLimit(3)
                    Button {
                        dismiss()
                        onOpenPaper(paper.id)
                    } label: {
                        Label("打开论文", systemImage: "book.pages")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ReaderTheme.accent)
                    .controlSize(.small)
                }
                .padding(16)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if selectedNeighbors.isEmpty {
                            Text("在当前筛选下暂无直接关联。")
                                .font(.caption).foregroundStyle(ReaderTheme.muted)
                                .padding(.top, 8)
                        } else {
                            ForEach(selectedNeighbors) { neighbor in
                                neighborRow(neighbor)
                            }
                        }
                    }
                    .padding(16)
                }
            } else {
                ContentUnavailableView("选择一篇论文", systemImage: "point.3.connected.trianglepath.dotted")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(ReaderTheme.surface.opacity(0.55))
    }

    private func neighborRow(_ neighbor: KnowledgeGraphNeighbor) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(neighbor.relation.displayTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(neighbor.relation == .conflictsWith ? Color.red : ReaderTheme.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(
                        (neighbor.relation == .conflictsWith ? Color.red : ReaderTheme.accent).opacity(0.1),
                        in: Capsule())
                Text(neighbor.direction == .outgoing ? "指向" : "来自")
                    .font(.caption2).foregroundStyle(ReaderTheme.muted)
                Spacer()
                if neighbor.relation.isSemantic || neighbor.relation == .mentions {
                    Button("忽略") {
                        let shelf = selectedPaperID.flatMap { model.state.paperShelfIDs[$0.uuidString] }
                        Task {
                            snapshot = await model.dismissSemanticGraphEdge(
                                id: neighbor.id, relation: neighbor.relation, shelfID: shelf)
                        }
                    }
                    .buttonStyle(.borderless).font(.caption2).foregroundStyle(ReaderTheme.muted)
                    .help("隐藏此条不准确的语义关联，后续提炼不再重复生成")
                }
                if let targetPaperID = neighbor.node.paperID {
                    Button("跳转") {
                        let shelf = selectedPaperID.flatMap { model.state.paperShelfIDs[$0.uuidString] }
                        model.recordImplicitGraphRelation(neighbor.relation, dismissed: false, shelfID: shelf)
                        if paperIDSet.contains(targetPaperID) {
                            selectedPaperID = targetPaperID
                        } else {
                            dismiss()
                            onOpenPaper(targetPaperID)
                        }
                    }
                    .buttonStyle(.borderless).font(.caption2.weight(.medium)).foregroundStyle(ReaderTheme.accent)
                }
            }
            Text(neighbor.node.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(ReaderTheme.ink)
                .lineLimit(2)
            if let quote = neighbor.evidenceQuote, !quote.isEmpty {
                Text(quote)
                    .font(.caption2).foregroundStyle(ReaderTheme.muted)
                    .lineLimit(3)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReaderTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ReaderTheme.line))
    }

    private func runSemanticExtraction() async {
        guard !isExtractingSemantic else { return }
        isExtractingSemantic = true
        defer { isExtractingSemantic = false }
        var totalAdded = 0
        for id in paperIDs.prefix(12) {
            do {
                totalAdded += try await model.extractSemanticGraphClaims(for: id)
            } catch {
                statusBanner = error.localizedDescription
                break
            }
        }
        snapshot = await model.refreshKnowledgeGraph()
        if statusBanner == nil {
            statusBanner =
                totalAdded > 0
                ? "已从当前范围的阅读笔记中新增 \(totalAdded) 条语义关联。"
                : "当前范围的笔记均已提炼，未发现新的实体论断关系。"
        }
    }
}
