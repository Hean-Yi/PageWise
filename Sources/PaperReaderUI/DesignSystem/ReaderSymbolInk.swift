import SwiftUI

/// System glyphs keep their normal metrics. Only the symbol receives the action's motion.
struct ReaderActionSymbol: View {
    let name: String
    init(_ name: String) { self.name = name }
    var body: some View { Image(systemName: name).readerSymbolInk(ReaderSymbolMotion(name)) }
}

enum ReaderSymbolMotion {
    case ink, left, right, up, down, outward, upperLeft, settings, retry, lens, blink, bookmark, write

    init(_ name: String) {
        switch name {
        case "arrow.left", "chevron.left", "chevron.backward", "arrow.uturn.backward": self = .left
        case "arrow.right", "chevron.right", "chevron.forward": self = .right
        case "arrow.up": self = .up
        case "arrow.down", "chevron.down", "chevron.down.2": self = .down
        case "arrow.up.right", "arrow.up.forward", "arrow.up.right.square": self = .outward
        case "arrow.up.left": self = .upperLeft
        case "gearshape", "gearshape.fill": self = .settings
        case "arrow.clockwise": self = .retry
        case "magnifyingglass", "text.magnifyingglass", "textformat.size": self = .lens
        case "eye": self = .blink
        case "bookmark", "bookmark.fill": self = .bookmark
        case "square.and.pencil", "note.text.badge.plus", "highlighter", "pencil.tip.crop.circle": self = .write
        default: self = .ink
        }
    }
}

extension View {
    func readerSymbolInk(_ motion: ReaderSymbolMotion = .ink) -> some View { modifier(SymbolInk(motion: motion)) }
}

struct ReaderSymbolLabelStyle: LabelStyle {
    var iconOnly = false
    var motion: ReaderSymbolMotion = .ink

    func makeBody(configuration: Configuration) -> some View {
        let label = Label {
            configuration.title
        } icon: {
            configuration.icon.readerSymbolInk(motion)
        }
        if iconOnly { label.labelStyle(.iconOnly) } else { label.labelStyle(.titleAndIcon) }
    }
}

private struct SymbolInk: ViewModifier {
    let motion: ReaderSymbolMotion
    @Environment(\.readerIconInteraction) private var interaction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.backgroundProminence) private var prominence

    func body(content: Content) -> some View {
        let state = enabled && !reduceMotion ? interaction : .idle
        let amount: CGFloat = state == .pressed ? 1 : (state == .hovered ? 0.54 : 0)
        let effect = transform(amount)
        content
            .overlay {
                if state != .idle {
                    // Trace only the symbol's strokes, including for abstract commands without a direction.
                    (prominence == .increased ? Color.white : ReaderTheme.accent)
                        .mask(content).opacity(state == .pressed ? 0.95 : 0.65)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .scaleEffect(x: effect.scale.width, y: effect.scale.height)
            .rotationEffect(.degrees(effect.angle))
            .offset(effect.offset)
            .animation(reduceMotion ? nil : .easeInOut(duration: state == .pressed ? 0.11 : 0.22), value: state)
    }

    private func transform(_ amount: CGFloat) -> (offset: CGSize, scale: CGSize, angle: Double) {
        var offset = CGSize.zero
        var scale = CGSize(width: 1, height: 1)
        var angle = 0.0
        switch motion {
        case .left: offset.width = -3 * amount
        case .right: offset.width = 3 * amount
        case .up: offset.height = -3 * amount
        case .down: offset.height = 3 * amount
        case .outward: offset = CGSize(width: 2.5 * amount, height: -2.5 * amount)
        case .upperLeft: offset = CGSize(width: -2.5 * amount, height: -2.5 * amount)
        case .settings: angle = 26 * amount
        case .retry: angle = 40 * amount
        case .lens: scale = CGSize(width: 1 + 0.13 * amount, height: 1 + 0.13 * amount)
        case .blink: scale.height = 1 + (amount == 1 ? -0.32 : 0.12 * amount)
        case .bookmark: offset.height = amount == 1 ? 2.2 : -2.1 * amount
        case .write: offset = CGSize(width: 2 * amount, height: -amount)
        case .ink: break
        }
        return (offset, scale, angle)
    }
}

/// The arrow and dots move independently of the label, tray and button hit target.
struct ReaderActionGlyph: View {
    enum Mark { case download, more }

    let mark: Mark
    let size: CGFloat
    var receiving = false
    @Environment(\.readerIconInteraction) private var interaction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @State private var stroke = ReaderIconInteraction.idle
    @State private var revision = 0

    var body: some View {
        let pose: ReaderIconInteraction = enabled && !reduceMotion ? stroke : .idle
        return Color.clear.keyframeAnimator(initialValue: CGFloat(1), trigger: revision) { _, time in
            Canvas { context, _ in
                context.scaleBy(x: size / 20, y: size / 20)
                switch mark {
                case .download:
                    let pen = StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round)
                    context.stroke(Self.tray, with: .foreground, style: pen)
                    context.translateBy(x: 0, y: Self.arrowOffset(pose, time))
                    context.stroke(Self.arrow, with: .foreground, style: pen)
                case .more:
                    for index in 0..<3 {
                        let ink = Self.dotPulse(index, pose, time)
                        let pressed = pose == .pressed
                        let width = 3.5 + (pressed ? 1.6 : 0.8) * ink
                        let height = 3.5 + (pressed ? -0.55 : 0.8) * ink
                        let dot = Path(
                            ellipseIn: CGRect(
                                x: 3.3 + CGFloat(index) * 6.7 - width / 2,
                                y: 10 + (pressed ? 0.7 : -1.6) * ink - height / 2, width: width, height: height))
                        context.fill(dot, with: .foreground)
                        context.fill(dot, with: .color(ReaderTheme.accent.opacity(ink)))
                    }
                }
            }
        } keyframes: { _ in
            MoveKeyframe(CGFloat.zero)
            LinearKeyframe(CGFloat(1), duration: stroke == .hovered ? 0.64 : 0.34)
        }
        .frame(width: size, height: size).accessibilityHidden(true).allowsHitTesting(false)
        .onChange(of: interaction, initial: true) { before, after in
            guard !receiving, enabled, !reduceMotion, after != .idle else { return }
            if after == .pressed || before != .pressed { animate(after) }
        }
        .onChange(of: receiving, initial: true) { _, started in
            if started, !reduceMotion, enabled { animate(.pressed) }
        }
    }

    private func animate(_ pose: ReaderIconInteraction) {
        stroke = pose
        revision += 1
    }

    nonisolated static func arrowOffset(_ pose: ReaderIconInteraction, _ time: CGFloat) -> CGFloat {
        switch pose {
        case .idle: 0
        case .hovered: -4 * pow(sin(.pi * time), 2)
        case .pressed:
            3.8 * pow(min(time / 0.64, 1), 2) * (3 - 2 * min(time / 0.64, 1))
                - 0.9 * max((time - 0.64) / 0.36, 0) * (2 - max((time - 0.64) / 0.36, 0))
        }
    }

    nonisolated static func dotPulse(_ index: Int, _ pose: ReaderIconInteraction, _ time: CGFloat) -> CGFloat {
        guard pose != .idle else { return 0 }
        return pow(sin(.pi * min(max((time - CGFloat(index) * 0.22) / 0.56, 0), 1)), 2)
    }

    private nonisolated static let tray = Path {
        $0.addLines([
            CGPoint(x: 2.6, y: 14.6), CGPoint(x: 2.6, y: 17.8), CGPoint(x: 17.4, y: 17.8), CGPoint(x: 17.4, y: 14.6),
        ])
    }
    private nonisolated static let arrow = Path {
        $0.addLines([CGPoint(x: 10, y: 4.6), CGPoint(x: 10, y: 13)])
        $0.addLines([CGPoint(x: 6.1, y: 9.1), CGPoint(x: 10, y: 13), CGPoint(x: 13.9, y: 9.1)])
    }
}

struct ReaderDownloadLabel: View {
    let title: String
    var receiving = false
    var body: some View {
        Label {
            Text(title)
        } icon: {
            ReaderActionGlyph(mark: .download, size: 14, receiving: receiving)
        }
    }
}

struct ReflowPlaybackButton: View {
    let running: Bool
    var prominent = false
    let action: () -> Void

    var body: some View {
        let title: LocalizedStringKey = running ? "暂停生成" : "继续生成"
        let diameter: CGFloat = prominent ? 48 : 30
        Button(action: action) {
            ReaderIcon(running ? .pause : .play, size: prominent ? 24 : 17)
                .foregroundStyle(ReaderTheme.ink)
                .readerIconTarget(macOS: diameter)
                .readerGlassSurface(in: Circle(), fallback: ReaderTheme.elevated, bordered: prominent)
        }
        .readerPlainButton(cornerRadius: ReaderTheme.iconTarget(diameter) / 2)
        .accessibilityLabel(title)
        .help(title)
    }
}
