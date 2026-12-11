import SwiftUI

/// App commands share a printed treatment across toolbar buttons and context clicks.
enum ReaderMenuItem {
    case action(
        _ title: String, icon: ReaderIcon.Glyph? = nil, selected: Bool = false, enabled: Bool = true,
        destructive: Bool = false, run: @MainActor () -> Void)
    case submenu(_ title: String, icon: ReaderIcon.Glyph? = nil, items: [ReaderMenuItem])
    case section(String)
    case divider

    var selectable: Bool {
        switch self {
        case .action(_, _, _, let enabled, _, _): enabled
        case .submenu(_, _, let children): !children.isEmpty
        default: false
        }
    }

    var selected: Bool {
        if case .action(_, _, let selected, _, _, _) = self { return selected }
        return false
    }
}

struct ReaderMenuValueLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1)
            ReaderIcon(.chevron, size: 10).rotationEffect(.degrees(90))
        }
    }
}

struct ReaderPopupMenu<Label: View>: View {
    let title: String
    let items: () -> [ReaderMenuItem]
    let width: CGFloat
    @ViewBuilder let label: () -> Label
    let isPresented: Binding<Bool>?
    @State private var open = false

    init(
        _ title: String, items: @autoclosure @escaping () -> [ReaderMenuItem], width: CGFloat = 208,
        isPresented: Binding<Bool>? = nil, @ViewBuilder label: @escaping () -> Label
    ) {
        self.title = title
        self.items = items
        self.width = width
        self.label = label
        self.isPresented = isPresented
    }

    var body: some View {
        let presented = isPresented ?? $open
        Button {
            presented.wrappedValue.toggle()
        } label: {
            label().contentShape(Rectangle())
        }
        .readerIconButtonStyle(.plain)
        .accessibilityLabel(Text(title))
        .background { ReaderMenuAnchor(open: presented, title: title, items: items, width: width, location: nil) }
    }
}

extension View {
    func readerContextMenu(_ title: String, items: @autoclosure @escaping () -> [ReaderMenuItem], width: CGFloat = 218)
        -> some View
    {
        modifier(ReaderContextMenu(title: title, items: items, width: width))
    }

    func readerPopupSurface() -> some View {
        foregroundStyle(ReaderTheme.ink)
            .background(ReaderTheme.surface)
            .presentationBackground(ReaderTheme.surface)
            .presentationCompactAdaptation(.popover)
    }
}

private struct ReaderContextMenu: ViewModifier {
    let title: String
    let items: () -> [ReaderMenuItem]
    let width: CGFloat
    @State private var location: ReaderMenuLocation?
    @State private var open = false

    func body(content: Content) -> some View {
        content
            .overlay {
                ReaderSecondaryClick {
                    location = $0
                    open = true
                }
                .accessibilityHidden(true)
            }
            .accessibilityAction(named: Text(title)) {
                location = nil
                open = true
            }
            .background { ReaderMenuAnchor(open: $open, title: title, items: items, width: width, location: location) }
    }
}

struct ReaderMenuPanel: View {
    let title: String
    let items: [ReaderMenuItem]
    let width: CGFloat
    var returnToParent: (() -> Void)? = nil
    let dismiss: () -> Void
    @State private var hovered: Int?
    @FocusState private var focus: Int?
    @State private var flyout: Int?
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .vertical) {
                rows(items).fixedSize(horizontal: false, vertical: true)
                ScrollView { rows(items) }.frame(height: 360)
            }
            .frame(maxHeight: 360).fixedSize(horizontal: false, vertical: true)
        }
        .padding(6).frame(width: width).readerPopupSurface()
        .accessibilityElement(children: .contain).accessibilityLabel(Text(title))
        .onAppear {
            focus =
                items.indices.first { items[$0].selectable && items[$0].selected }
                ?? items.indices.first { items[$0].selectable }
        }
        .onKeyPress(keys: [.downArrow, .upArrow, .leftArrow, .rightArrow, .return, .space, .escape]) { key in
            switch key.key {
            case .escape: (returnToParent ?? dismiss)()
            case .return, .space:
                guard let focus, items.indices.contains(focus) else { return .ignored }
                activate(items[focus], index: focus)
            case .leftArrow:
                guard let returnToParent else { return .ignored }
                returnToParent()
            case .rightArrow:
                guard let focus, items.indices.contains(focus), case .submenu = items[focus] else { return .ignored }
                activate(items[focus], index: focus)
            default:
                let indices = items.indices.filter { items[$0].selectable }
                guard !indices.isEmpty else { return .ignored }
                let position = focus.flatMap { indices.firstIndex(of: $0) }
                let next = key.key == .downArrow ? (position ?? -1) + 1 : (position ?? indices.count) - 1
                hovered = nil
                flyout = nil
                focus = indices[(next + indices.count) % indices.count]
            }
            return .handled
        }
        .task(id: hovered) {
            guard let index = hovered, items.indices.contains(index) else { return }
            let destination: Int? = if case .submenu = items[index] { index } else { nil }
            guard destination != flyout else { return }
            // A short dwell lets the pointer cross neighbouring rows on its way into the flyout.
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            if hovered == index { flyout = destination }
        }
    }

    private func rows(_ entries: [ReaderMenuItem]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(entries.indices, id: \.self) { index in
                switch entries[index] {
                case .divider:
                    Rectangle().fill(ReaderTheme.line).frame(height: 1)
                        .padding(.horizontal, 8).padding(.vertical, 4).accessibilityHidden(true)
                case .section(let name):
                    Text(name).font(.caption.weight(.semibold)).foregroundStyle(ReaderTheme.muted)
                        .padding(.horizontal, 9).padding(.top, 6).padding(.bottom, 3)
                        .accessibilityAddTraits(.isHeader)
                case .action(let name, let icon, _, _, let destructive, _):
                    row(name, icon: icon, index: index, entry: entries[index], destructive: destructive)
                case .submenu(let name, let icon, let children):
                    row(name, icon: icon, index: index, entry: entries[index], disclosure: true)
                        .popover(
                            isPresented: Binding(
                                get: { flyout == index },
                                set: { if !$0 && flyout == index { flyout = nil } }),
                            attachmentAnchor: .rect(.bounds), arrowEdge: .trailing
                        ) {
                            ReaderMenuPanel(
                                title: name, items: children, width: width,
                                returnToParent: {
                                    flyout = nil
                                    focus = index
                                },
                                dismiss: {
                                    flyout = nil
                                    dismiss()
                                }
                            )
                            .onHover { if $0 { hovered = nil } }
                        }
                }
            }
        }
    }

    private func row(
        _ name: String, icon: ReaderIcon.Glyph? = nil, index: Int, entry: ReaderMenuItem,
        destructive: Bool = false, disclosure: Bool = false
    ) -> some View {
        let active = (hovered ?? flyout ?? focus) == index
        return Button(role: destructive ? .destructive : nil) {
            activate(entry, index: index)
        } label: {
            HStack(spacing: 8) {
                if let icon { ReaderIcon(icon, size: 15).frame(width: 18) }
                Text(name).font(.callout.weight(entry.selected ? .semibold : .regular))
                    .lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 5)
                if entry.selected {
                    Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(ReaderTheme.accent)
                        .accessibilityHidden(true)
                } else if disclosure {
                    ReaderIcon(.chevron, size: 12).foregroundStyle(ReaderTheme.muted)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 3).frame(minHeight: rowHeight)
            .foregroundStyle(destructive || entry.selected ? ReaderTheme.accent : ReaderTheme.ink)
            .background(
                active && entry.selectable ? ReaderTheme.elevated : .clear, in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .readerIconButtonStyle(.plain)
        .disabled(!entry.selectable).opacity(entry.selectable ? 1 : 0.45)
        .focused($focus, equals: index).focusEffectDisabled()
        .onHover { inside in
            if inside && entry.selectable { hovered = index }
            if !inside && hovered == index { hovered = nil }
        }
        .accessibilityAddTraits(entry.selected ? .isSelected : [])
    }

    private func activate(_ entry: ReaderMenuItem, index: Int) {
        guard entry.selectable else { return }
        switch entry {
        case .action(_, _, _, _, _, let run):
            dismiss()
            run()
        case .submenu: flyout = index
        default: break
        }
    }
}
