import PaperReaderKit
import SwiftUI

extension View {
    func assistantComposerSurface(emphasized: Bool) -> some View {
        modifier(AssistantComposerSurface(emphasized: emphasized))
    }

    func assistantToolSurface(highlighted: Bool = false, pressed: Bool = false) -> some View {
        modifier(AssistantToolSurface(highlighted: highlighted, pressed: pressed))
    }
}

private struct AssistantComposerSurface: ViewModifier {
    let emphasized: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content.padding(16).frame(maxWidth: .infinity, alignment: .leading).readerGlassSurface(in: shape)
            .overlay {
                shape.strokeBorder(
                    emphasized ? ReaderTheme.accent : ReaderTheme.muted.opacity(0.55),
                    lineWidth: emphasized ? 1.5 : 1
                )
                .animation(ReaderMotion.feedback(reduceMotion), value: emphasized).allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
    }
}

extension View {
    fileprivate func readerCardSurface(
        fill: Color, radius: CGFloat, stroke: Color = ReaderTheme.line, lineWidth: CGFloat = 1
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(fill, in: shape)
            .overlay { shape.strokeBorder(stroke, lineWidth: lineWidth).allowsHitTesting(false) }
    }
}

private struct AssistantToolSurface: ViewModifier {
    let highlighted: Bool
    let pressed: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let active = highlighted || pressed
        let stroke = active ? ReaderTheme.accent : (contrast == .increased ? ReaderTheme.muted : ReaderTheme.line)
        content.readerCardSurface(fill: active ? ReaderTheme.elevated : ReaderTheme.surface, radius: 11, stroke: stroke)
    }
}

private struct AssistantSendButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .transformEnvironment(\.readerIconInteraction) { if configuration.isPressed { $0 = .pressed } }
            .font(.body.weight(.semibold))
            .foregroundStyle(enabled ? ReaderTheme.surface : ReaderTheme.muted)
            .frame(width: 40, height: 40)
            .background(enabled ? ReaderTheme.accent : ReaderTheme.elevated, in: Circle())
            .contentShape(Circle())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(ReaderMotion.feedback(reduceMotion), value: configuration.isPressed)
            .animation(ReaderMotion.feedback(reduceMotion), value: enabled)
    }
}

/// Compact inline prompt shown in empty assistant views when model credentials are not configured.
struct ModelSetupBanner: View {
    let message: String
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "slider.horizontal.3").foregroundStyle(ReaderTheme.accent)
            Text(message).font(.caption).foregroundStyle(ReaderTheme.muted)
            Spacer(minLength: 4)
            Button("去设置", action: onOpenSettings).buttonStyle(.borderless).font(.caption.weight(.medium))
        }
        .padding(11)
        .readerCardSurface(fill: ReaderTheme.surface, radius: 10)
    }
}

/// Unified circular send/stop composer button shared by Paper Assistant and Library Agent.
struct AssistantSendButton: View {
    let isRunning: Bool
    let isEmpty: Bool
    var runningLabel: String = "停止生成"
    var idleLabel: String = "发送问题"
    let onSend: () -> Void
    let onStop: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if isRunning { onStop() } else { onSend() }
        } label: {
            ReaderActionSymbol(isRunning ? "stop.fill" : "arrow.up")
                .font(isRunning ? .system(size: 11) : .body.weight(.semibold))
                .contentTransition(reduceMotion ? .identity : .opacity)
                .animation(ReaderMotion.feedback(reduceMotion), value: isRunning)
        }
        .readerIconButtonStyle(AssistantSendButtonStyle())
        .disabled(!isRunning && isEmpty)
        .help(isRunning ? "停止生成" : "发送问题（Return 发送，Option+Return 换行）")
        .accessibilityLabel(isRunning ? runningLabel : idleLabel)
    }
}

/// Collapsible muted disclosure section with a 1pt left hairline rule, used for reasoning and tool traces.
struct AssistantDisclosureSection<Content: View>: View {
    let icon: String
    let title: String
    let isExpanded: Bool
    var showsBodyWhenCollapsed: Bool = false
    let onToggle: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(ReaderMotion.disclosure(reduceMotion)) { onToggle() }
            } label: {
                HStack(spacing: 7) {
                    ReaderActionSymbol(icon).frame(width: 15)
                    Text(title).fontWeight(.medium)
                    Spacer(minLength: 4)
                    ReaderActionSymbol("chevron.right").font(.caption2)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0)).accessibilityHidden(true)
                }
                .font(.caption).padding(.vertical, 3).contentShape(Rectangle())
            }
            .readerIconButtonStyle(.plain)
            .accessibilityValue(isExpanded ? "已展开" : "已收起")
            if isExpanded || showsBodyWhenCollapsed {
                content().font(.caption).padding(.leading, 11)
                    .overlay(alignment: .leading) { Rectangle().fill(ReaderTheme.line).frame(width: 1) }
                    .padding(.leading, 7)
            }
        }
        .foregroundStyle(ReaderTheme.muted)
    }
}

struct AssistantSuggestion: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ReaderActionSymbol(systemImage).frame(width: 18).foregroundStyle(ReaderTheme.accent)
                Text(title).foregroundStyle(ReaderTheme.ink)
                Spacer(minLength: 8)
                ReaderActionSymbol("arrow.up.left").font(.caption2).foregroundStyle(ReaderTheme.muted)
            }
            .font(.callout).padding(.horizontal, 10).frame(minHeight: 42).contentShape(Rectangle())
        }
        .readerIconButtonStyle(AssistantToolButtonStyle(embedded: true))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Shared label for a tool result or a citation. The caller supplies the actual action.
struct AssistantToolTile: View {
    enum Icon: View {
        case reader(ReaderIcon.Glyph)
        case system(String)

        var body: some View {
            switch self {
            case .reader(let glyph): ReaderIcon(glyph, size: 14)
            case .system(let name): ReaderActionSymbol(name)
            }
        }
    }

    let tool: String
    let icon: Icon
    let title: String
    var detail: String?
    var metadata: String?
    var accessory: String?
    var accessoryRotation: Angle = .zero
    var detailLines = 2
    var searchQuery: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                icon.accessibilityHidden(true)
                Text(tool).fontWeight(.semibold)
                Spacer(minLength: 2)
                if let metadata, !metadata.isEmpty {
                    Text(metadata).monospacedDigit().foregroundStyle(ReaderTheme.muted)
                }
                if let accessory {
                    ReaderActionSymbol(accessory).font(.caption2.weight(.semibold))
                        .rotationEffect(accessoryRotation)
                        .foregroundStyle(ReaderTheme.muted).accessibilityHidden(true)
                }
            }.font(.caption).foregroundStyle(ReaderTheme.accent)
            SearchMatchText(title, query: searchQuery).font(.callout.weight(.medium)).foregroundStyle(ReaderTheme.ink)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if let detail, !detail.isEmpty {
                SearchMatchText(detail, query: searchQuery).font(.caption).foregroundStyle(ReaderTheme.muted)
                    .lineLimit(detailLines).fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading).padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct AssistantToolButtonStyle: ButtonStyle {
    var embedded = false

    func makeBody(configuration: Configuration) -> some View {
        LabelBody(configuration: configuration, embedded: embedded)
    }

    private struct LabelBody: View {
        let configuration: ButtonStyleConfiguration
        let embedded: Bool
        @State private var hovered = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let active = hovered && enabled
            Group {
                if embedded {
                    configuration.label.background(active || configuration.isPressed ? ReaderTheme.elevated : .clear)
                } else {
                    configuration.label.assistantToolSurface(highlighted: active, pressed: configuration.isPressed)
                }
            }
            .transformEnvironment(\.readerIconInteraction) {
                if enabled && !reduceMotion {
                    if configuration.isPressed { $0 = .pressed } else if hovered && $0 == .idle { $0 = .hovered }
                }
            }
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(ReaderMotion.feedback(reduceMotion), value: active)
            .animation(ReaderMotion.feedback(reduceMotion), value: configuration.isPressed)
            .onHover { hovered = $0 }
        }
    }
}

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
                                }.buttonStyle(.plain)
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
            .popover(isPresented: $isPresented) { popoverContent }
        }
    }

    private var popoverContent: some View {
        let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = papers.filter { trimmed.isEmpty || $0.displayTitle.localizedCaseInsensitiveContains(trimmed) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("选择对比论文（最多 \(maxSelection) 篇）").font(.caption.weight(.semibold))
                Spacer()
                if !pinnedIDs.isEmpty { Button("清空", action: onClear).buttonStyle(.borderless).font(.caption) }
            }
            TextField("筛选书库论文…", text: $filter)
                .textFieldStyle(.plain).font(.callout)
                .padding(.horizontal, 8).frame(height: 30)
                .readerCardSurface(fill: ReaderTheme.canvas, radius: 7)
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
        .padding(12).frame(width: 290, height: 280).readerPopupSurface()
    }
}
