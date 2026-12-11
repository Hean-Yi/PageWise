import SwiftUI

enum ReaderIconInteraction: Equatable, Sendable { case idle, hovered, pressed }

extension EnvironmentValues {
    @Entry var calendarIconTurns = 0
    @Entry var readerIconInteraction: ReaderIconInteraction = .idle
}

extension View {
    func readerIconButtonStyle(_ style: PlainButtonStyle) -> some View {
        buttonStyle(ReaderIconActionStyle { $0.buttonStyle(PlainInkLabel()) })
    }
    func readerIconButtonStyle(_ style: some PrimitiveButtonStyle) -> some View {
        buttonStyle(ReaderIconActionStyle { $0.buttonStyle(style) })
    }
    func readerIconButtonStyle(_ style: some ButtonStyle) -> some View {
        buttonStyle(ReaderIconActionStyle { $0.buttonStyle(style) })
    }
}

private struct PlainInkLabel: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.transformEnvironment(\.readerIconInteraction) {
            if configuration.isPressed { $0 = .pressed }
        }
    }
}

/// Give a completed click enough time to register in the ink. The button still owns
/// pointer tracking, keyboard shortcuts, accessibility actions, and cancellation.
private struct ReaderIconActionStyle<Styled: View>: PrimitiveButtonStyle {
    let chrome: (Button<Configuration.Label>) -> Styled

    func makeBody(configuration: Configuration) -> some View { Action(configuration: configuration, chrome: chrome) }

    private struct Action: View {
        let configuration: PrimitiveButtonStyleConfiguration
        let chrome: (Button<PrimitiveButtonStyleConfiguration.Label>) -> Styled
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false
        @State private var release: Task<Void, Never>?

        var body: some View {
            chrome(Button(role: configuration.role, action: activate) { configuration.label })
                .environment(\.readerIconInteraction, interaction)
                .onHover { hovered = $0 }
                .onDisappear {
                    release?.cancel()
                    release = nil
                    hovered = false
                }
        }

        private func activate() {
            guard enabled else { return }
            if !reduceMotion {
                release?.cancel()
                release = Task {
                    do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                    if !Task.isCancelled { release = nil }
                }
            }
            configuration.trigger()
        }

        private var interaction: ReaderIconInteraction {
            guard enabled, !reduceMotion else { return .idle }
            return release != nil ? .pressed : (hovered ? .hovered : .idle)
        }
    }
}

/// Two printing plates on a shared 24-point grid. The outline follows the control's ink.
struct ReaderIcon: View {
    enum Glyph: Int, CaseIterable {
        case library, read, favorite, calendar, notebook, paper, source
        case export, citation, delete, annotation, openNote, chevron, discussion, close, add
        case play, pause
    }

    let glyph: Glyph
    var filled: Bool
    let sidebarSelected: Bool?
    @ScaledMetric private var size: CGFloat
    @Environment(\.isEnabled) private var enabled
    @Environment(\.backgroundProminence) private var backgroundProminence
    @Environment(\.readerIconInteraction) private var interaction
    @Environment(\.calendarIconTurns) private var calendarTurns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ glyph: Glyph, size: CGFloat = 16, filled: Bool = false, sidebarSelected: Bool? = nil) {
        self.glyph = glyph
        self.filled = filled
        self.sidebarSelected = sidebarSelected
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    var body: some View {
        let state = enabled && !reduceMotion ? interaction : .idle
        let hasPageAction = glyph == .calendar || glyph == .notebook
        let outline = ReaderIconLayer(glyph: glyph, ink: .outline, state: state)
        ZStack {
            if let sidebarSelected, glyph != .favorite {
                sidebarInk(selected: sidebarSelected, state: state, outline: outline)
            } else {
                if glyph == .favorite {
                    favoriteInk(marked: sidebarSelected ?? filled, state: state)
                } else {
                    ReaderIconLayer(glyph: glyph, ink: filled ? .reversed : .spot, state: state)
                        .fill(filled ? AnyShapeStyle(.foreground) : plateStyle, style: FillStyle(eoFill: filled))
                }
                outline.stroke(sidebarLineStyle, style: outlineStroke(weight: 1.7))
            }
            if hasPageAction {
                let progress: CGFloat =
                    switch state {
                    case .idle: 0
                    case .hovered: ReaderIconPageAction.hoverProgress
                    case .pressed: 1
                    }
                ReaderIconPageAction(glyph: glyph, progress: progress, calendarTurns: CGFloat(calendarTurns))
                    .animation(reduceMotion ? nil : .linear(duration: 0.36), value: calendarTurns)
                    .foregroundStyle(sidebarLineStyle)
                    .opacity(enabled ? 1 : 0.5)
            }
        }
        .frame(width: size, height: size)
        .animation(
            reduceMotion
                ? nil
                : state == .pressed
                    ? .easeOut(duration: 0.18)
                    : hasPageAction ? .easeInOut(duration: 0.24) : .smooth(duration: 0.26),
            value: state
        )
        .accessibilityHidden(true)
    }

    @ViewBuilder private func favoriteInk(marked: Bool, state: ReaderIconInteraction) -> some View {
        // A click continues the two preview strokes from the hover pose.
        FavoritePencilFill(progress: marked ? 1 : state == .idle ? 0 : 0.14)
            .fill(plateStyle)
            .animation(reduceMotion ? nil : .easeInOut(duration: marked ? 0.58 : 0.25), value: marked)
            .mask {
                ReaderIconLayer(glyph: .favorite, ink: .reversed, state: state).fill(style: FillStyle(eoFill: true))
            }
        ReaderIconLayer(glyph: .favorite, ink: .spot, state: state)
            .fill(plateStyle).opacity(!marked && state != .idle ? 1 : 0)
    }

    @ViewBuilder private func sidebarInk(
        selected: Bool, state: ReaderIconInteraction, outline: ReaderIconLayer
    ) -> some View {
        let plate = ReaderIconLayer(glyph: glyph, ink: .spot, state: state)
        outline.stroke(ReaderTheme.muted, style: outlineStroke(weight: 1.4))
        plate.stroke(ReaderTheme.muted, lineWidth: size / 24)
        ZStack {
            plate.fill(plateStyle)
            plate.stroke(plateStyle, lineWidth: size / 24)
            outline.stroke(plateStyle, style: outlineStroke(weight: glyph == .calendar ? 1.4 : 2.1))
        }
        .mask {
            SidebarIconFill(glyph: glyph, progress: selected ? 1 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: selected ? 0.36 : 0.2), value: selected)
        }
    }

    private var sidebarLineStyle: AnyShapeStyle {
        guard let sidebarSelected else { return AnyShapeStyle(.foreground) }
        return sidebarSelected && glyph == .favorite ? plateStyle : AnyShapeStyle(ReaderTheme.muted)
    }

    private func outlineStroke(weight: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: weight * size / 24, lineCap: .square, lineJoin: .round)
    }

    private var plateStyle: AnyShapeStyle {
        if !enabled { return AnyShapeStyle(.foreground.opacity(0.5)) }
        return backgroundProminence == .increased ? AnyShapeStyle(.foreground) : AnyShapeStyle(ReaderTheme.accent)
    }
}

extension Label where Title == Text, Icon == ReaderIcon {
    @MainActor init(_ title: LocalizedStringKey, readerIcon: ReaderIcon.Glyph, size: CGFloat = 16) {
        self.init {
            Text(title)
        } icon: {
            ReaderIcon(readerIcon, size: size)
        }
    }
}

// MARK: - Glyph Artwork & Ink Motion

/// Translation and pivot use the same 24-point grid as the drawings and SVG viewBox.
struct ReaderIconInkPose {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var degrees: CGFloat = 0
    var scaleX: CGFloat = 1
    var scaleY: CGFloat = 1
    var pivotX: CGFloat = 12
    var pivotY: CGFloat = 12
}

extension ReaderIcon.Glyph {
    static let wastebasketRim: CGFloat = 9.1
    var drawing: Path { Self.artwork[rawValue].outline }
    var inkPlate: Path { Self.artwork[rawValue].spot }

    private struct Artwork { var outline = Path(), spot = Path() }
    private static let artwork = allCases.map { $0.engrave() }

    static func secondQuotationPose(for state: ReaderIconInteraction) -> ReaderIconInkPose {
        switch state {
        case .idle: ReaderIconInkPose()
        case .hovered: ReaderIconInkPose(x: 1.15)
        case .pressed: ReaderIconInkPose(x: -1.2, y: -1.3)
        }
    }

    func inkPose(for state: ReaderIconInteraction) -> ReaderIconInkPose {
        let motion = Self.inkMotions[rawValue]
        var pose: ReaderIconInkPose =
            switch state {
            case .idle: ReaderIconInkPose()
            case .hovered: motion.hover
            case .pressed: motion.press
            }
        pose.pivotX = motion.pivot.x
        pose.pivotY = motion.pivot.y
        return pose
    }

    private struct InkMotion {
        let pivot: CGPoint
        let hover: ReaderIconInkPose
        let press: ReaderIconInkPose
        init(_ x: CGFloat, _ y: CGFloat, hover: ReaderIconInkPose, press: ReaderIconInkPose) {
            self.pivot = CGPoint(x: x, y: y)
            self.hover = hover
            self.press = press
        }
    }

    private static let inkMotions = allCases.map { glyph -> InkMotion in
        switch glyph {
        case .library: InkMotion(10, 18.5, hover: .init(y: -1.8, degrees: -10), press: .init(y: 1.35, scaleY: 0.93))
        case .read: InkMotion(11, 15, hover: .init(y: -2, degrees: -9), press: .init(y: 0.8, scaleX: 1.2, scaleY: 0.9))
        case .favorite:
            InkMotion(
                12, 12.6, hover: .init(y: 0.3, degrees: -12, scaleX: 1.22, scaleY: 0.83),
                press: .init(x: 0.4, degrees: 32, scaleX: 0.72, scaleY: 0.55))
        case .calendar, .notebook: InkMotion(0, 0, hover: .init(), press: .init())
        case .paper: InkMotion(6.9, 7.8, hover: .init(scaleX: 1.28), press: .init(y: 4.7, scaleX: 1.32, scaleY: 0.29))
        case .source:
            InkMotion(12.4, 17.5, hover: .init(y: -0.4, degrees: -5, scaleX: 0.68), press: .init(scaleX: -0.94))
        case .export: InkMotion(9, 12, hover: .init(x: -1.6, scaleX: 0.94), press: .init(x: 5.6, scaleX: 0.68))
        case .citation:
            InkMotion(6, 17, hover: .init(x: -0.9, y: -1.6, degrees: -6), press: .init(x: 1.9, y: 1.4, degrees: 3))
        case .delete:
            InkMotion(11, 7, hover: .init(y: -1.1, degrees: -13), press: .init(x: 1, y: 6.8, degrees: 18, scaleX: 0.65))
        case .annotation:
            InkMotion(
                2.5, 21.4, hover: .init(x: 1.3, y: -0.8, degrees: -5, scaleX: 0.91, scaleY: 0.91),
                press: .init(x: 6.5, y: -0.6, degrees: -12, scaleX: 0.8, scaleY: 0.8))
        case .openNote: InkMotion(13, 12, hover: .init(x: -1.65, scaleX: 0.91), press: .init(x: 2.9, scaleX: 0.72))
        case .chevron: InkMotion(15.4, 12.1, hover: .init(x: 0.7, degrees: -9), press: .init(x: 2.4, degrees: 4))
        case .discussion:
            InkMotion(
                16, 17, hover: .init(x: -1.1, y: -1.8, degrees: -4),
                press: .init(x: -2.5, y: -3, scaleX: 1.16, scaleY: 1.14))
        case .close: InkMotion(12, 12, hover: .init(degrees: 8, scaleX: 1.12), press: .init(degrees: 45, scaleX: 0.85))
        case .add: InkMotion(12, 12, hover: .init(y: -1.3, scaleY: 0.78), press: .init(scaleX: 1.4, scaleY: 1.08))
        case .play: InkMotion(8, 12, hover: .init(x: 0.7, scaleY: 1.12), press: .init(x: 2, scaleX: 1.1, scaleY: 1.23))
        case .pause: InkMotion(16, 12, hover: .init(x: 1.5, scaleY: 1.05), press: .init(x: -3.2, scaleY: 0.92))
        }
    }

    private func engrave() -> Artwork {
        var art = Artwork()
        switch self {
        case .library:
            art.outline.line([(2, 18.5), (2, 6), (6, 6), (6, 18.5)])
            art.spot.line([(8, 3), (13, 2), (13, 18.5), (8, 18.5)], closed: true)
            art.outline.line([(14.7, 6.1), (18.5, 5.2), (21.4, 18), (17.7, 18.9)], closed: true)
            art.outline.line([(1.8, 21), (22, 21)])
        case .read:
            art.outline.line(
                [
                    (3.3, 7.5), (7.7, 3.4), (18.5, 3.4), (20.7, 6.3), (20.7, 16.5), (16.3, 20.6), (5.5, 20.6),
                    (3.3, 17.7),
                ],
                closed: true)
            art.spot.line([(5.9, 11.4), (8.8, 10), (11.1, 13.2), (17.6, 6.9), (19, 8.2), (10.9, 17.7)], closed: true)
        case .favorite:
            art.outline.addLines(Self.starVertices)
            art.outline.closeSubpath()
            art.spot.line([(12, 5.8), (13.8, 10.1), (16.9, 10.6), (12, 12.6)], closed: true)
        case .calendar:
            art.spot.line([(3, 5), (20.6, 5), (20.6, 9.3), (3, 9.3)], closed: true)
            art.outline.line([(3, 5), (20.6, 5), (20.6, 15.9), (15.7, 21), (3, 21)], closed: true)
            art.outline.line([(7.3, 2.5), (7.3, 6.4)])
            art.outline.line([(16.3, 2.5), (16.3, 6.4)])
        case .notebook:
            art.outline.line(
                [(3.3, 5.4), (16.9, 2.5), (20.6, 4.5), (20.6, 18.7), (7, 21.5), (3.3, 19.5)], closed: true)
            art.spot.line([(3.3, 5.4), (7, 7.3), (7, 21.5), (3.3, 19.5)], closed: true)
            art.outline.line([(3.6, 5.5), (7, 7.3), (20.3, 4.6)])
            art.outline.line([(9.5, 11), (16.7, 9.6)])
        case .paper:
            art.outline.line([(4.2, 2.7), (16.1, 2.7), (20, 6.7), (20, 21.2), (4.2, 21.2)], closed: true)
            art.spot.line([(6.9, 5.8), (14.2, 5.8), (14.2, 9.8), (6.9, 9.8)], closed: true)
            art.outline.line([(7.2, 13.3), (16.7, 13.3)])
            art.outline.line([(7.2, 17), (12.8, 17)])
        case .source:
            art.outline.line([(2.2, 5), (6.7, 5), (11.4, 7.4), (11.4, 20), (6.7, 17.8), (2.2, 17.8)], closed: true)
            art.outline.line([(11.4, 20), (17.2, 17.5), (21.6, 17.5), (21.6, 5.6), (19.5, 5.6)])
            art.spot.line([(12.4, 7.4), (18.4, 2.3), (18.4, 14.9), (12.4, 19.3)], closed: true)
        case .export:
            art.outline.line([
                (7.5, 7), (7.5, 4), (18.4, 2.8), (20.9, 4.7), (20.9, 20), (9.8, 21.3), (7.5, 19.4), (7.5, 17.3),
            ])
            art.outline.line([(18, 5.7), (18, 17.7), (9.6, 18.7)])
            art.spot.line(
                [(1.6, 10.9), (9, 10.9), (8.5, 6.7), (15.4, 12.1), (8.5, 17.6), (9, 13.5), (1.6, 13.5)], closed: true)
        case .citation:
            art.spot = Self.quotationMark
            art.outline = Self.quotationMark.applying(CGAffineTransform(translationX: 10, y: 0))
        case .delete:
            art.spot.line([(5, 5), (13, 1.6), (16.8, 7.4), (7, 7.4)], closed: true)
            art.outline.line([(3.1, Self.wastebasketRim), (21, Self.wastebasketRim)])
            art.outline.line([(4.6, 9.3), (7.1, 20.8), (17, 20.8), (19.5, 9.3)])
            art.outline.line([(9.3, 12.6), (10.1, 17.4)])
            art.outline.line([(14.8, 12.6), (14, 17.4)])
        case .annotation:
            art.outline.line([(2.5, 21.4), (5.3, 11.2), (13.1, 6.2), (17.9, 10.9), (12.9, 18.7)], closed: true)
            art.outline.line([(3.3, 20.5), (9.6, 14.2)])
            art.spot.line([(14, 4.9), (17.5, 1.5), (22.2, 6.1), (18.7, 9.6)], closed: true)
        case .openNote:
            art.outline.line([(2.3, 9.8), (2.3, 12.1), (14.5, 12.1)])
            art.spot.line([(11.9, 4.6), (22.2, 12.1), (11.9, 19.6), (15.4, 12.1)], closed: true)
        case .chevron:
            art.outline.line([(8.6, 5.6), (15.1, 12.1)])
            art.spot.line([(15.5, 10.9), (17.1, 12.3), (8.3, 19.5), (10.1, 15)], closed: true)
        case .discussion:
            art.outline.line(
                [(2.3, 3.5), (18.8, 3.5), (18.8, 12.5), (9.1, 12.5), (5, 16.3), (5, 12.5), (2.3, 12.5)], closed: true)
            art.outline.line([(5.7, 7.9), (13.6, 7.9)])
            art.spot.line([(10.8, 15), (21.6, 15), (21.6, 22.1), (17.9, 19.4), (10.8, 19.4)], closed: true)
        case .close:
            art.outline.line([(6.7, 6.7), (17.3, 17.3)])
            art.spot.line([(16.8, 5.8), (18.2, 7.2), (7.2, 18.2), (5.8, 16.8)], closed: true)
        case .add:
            art.outline.line([(4, 12), (20, 12)])
            art.spot.line([(11, 3.3), (13, 3.3), (13, 20.7), (11, 20.7)], closed: true)
        case .play:
            art.outline.line([(6, 3.8), (20.2, 12), (6, 20.2)], closed: true)
            art.spot.line([(8.3, 12.7), (16.4, 11.8), (8.3, 16.7)], closed: true)
        case .pause:
            art.outline.line([(6.1, 4.6), (8.9, 4.6), (8.9, 19.4), (6.1, 19.4)], closed: true)
            art.spot.line([(14, 4.2), (18.4, 4.2), (18.4, 19.2), (14, 19.8)], closed: true)
        }
        return art
    }

    static let starVertices: [CGPoint] = [
        CGPoint(x: 12, y: 2.5), CGPoint(x: 15, y: 8.55), CGPoint(x: 21.9, y: 9.6),
        CGPoint(x: 16.9, y: 14.45), CGPoint(x: 18.1, y: 21.25), CGPoint(x: 12, y: 18.05),
        CGPoint(x: 5.9, y: 21.25), CGPoint(x: 7.1, y: 14.45), CGPoint(x: 2.1, y: 9.6), CGPoint(x: 9, y: 8.55),
    ]

    private static let quotationMark = Path { path in
        path.move(to: CGPoint(x: 9.8, y: 4))
        path.addQuadCurve(to: CGPoint(x: 5.7, y: 11.6), control: CGPoint(x: 6.1, y: 8.5))
        path.line(to: [(10.2, 11.6), (9.6, 18.4), (2.8, 18.4), (3.2, 12)])
        path.addQuadCurve(to: CGPoint(x: 9.8, y: 4), control: CGPoint(x: 3.6, y: 6.9))
        path.closeSubpath()
    }
}

/// Only the engaged glyph interpolates. Its button, label and layout keep their native geometry.
struct ReaderIconLayer: Shape {
    enum Ink { case outline, spot, reversed }
    let glyph: ReaderIcon.Glyph
    let ink: Ink
    var animatableData: AnimatablePair<CGFloat, CGFloat>

    init(glyph: ReaderIcon.Glyph, ink: Ink, state: ReaderIconInteraction) {
        self.glyph = glyph
        self.ink = ink
        animatableData = AnimatablePair(state == .hovered ? 1 : 0, state == .pressed ? 1 : 0)
    }

    func path(in rect: CGRect) -> Path {
        let hover = animatableData.first
        let press = animatableData.second
        let moving = hover != 0 || press != 0
        var path = ink != .spot ? (moving ? movingOutline(hover: hover, press: press) : glyph.drawing) : Path()
        if ink != .outline {
            var printed = moving ? glyph.inkPlate.applying(plateTransform(hover: hover, press: press)) : glyph.inkPlate
            if glyph == .delete && press > 0 {
                // Only the portion above the rim is visible as the paper drops inside.
                printed = printed.intersection(
                    Path(CGRect(x: 0, y: 0, width: 24, height: ReaderIcon.Glyph.wastebasketRim)))
            }
            path.addPath(printed)
        }
        return path.scaledTo24Grid(in: rect)
    }

    private func movingOutline(hover: CGFloat, press: CGFloat) -> Path {
        let outline = glyph.drawing
        switch glyph {
        case .annotation:
            let transform = plateTransform(hover: hover, press: press)
            var pen = outline.applying(transform)
            let start = CGPoint(x: 2.5, y: 21.4)
            pen.move(to: start)
            pen.addQuadCurve(to: start.applying(transform), control: CGPoint(x: 3 + 1.8 * press, y: 22.1))
            return pen
        case .citation:
            let spread = ReaderIcon.Glyph.secondQuotationPose(for: .hovered)
            let set = ReaderIcon.Glyph.secondQuotationPose(for: .pressed)
            return outline.applying(CGAffineTransform(translationX: spread.x * hover + set.x * press, y: set.y * press))
        case .openNote, .chevron:
            let advance = glyph == .openNote ? -1.65 * hover + 2.9 * press : 0.7 * hover + 2.4 * press
            var shaft = Path()
            shaft.move(to: glyph == .openNote ? CGPoint(x: 2.3, y: 9.8) : CGPoint(x: 8.6, y: 5.6))
            if glyph == .openNote { shaft.addLine(to: CGPoint(x: 2.3, y: 12.1)) }
            shaft.addLine(to: CGPoint(x: (glyph == .openNote ? 14.5 : 15.1) + advance, y: 12.1))
            return shaft
        case .close:
            return outline.applying(
                CGAffineTransform(translationX: 12, y: 12).rotated(by: -press * .pi / 4).translatedBy(x: -12, y: -12))
        default: return outline
        }
    }

    private func plateTransform(hover: CGFloat, press: CGFloat) -> CGAffineTransform {
        let lifted = glyph.inkPose(for: .hovered)
        let pressed = glyph.inkPose(for: .pressed)
        let x = lifted.x * hover + pressed.x * press
        let y = lifted.y * hover + pressed.y * press
        let degrees = lifted.degrees * hover + pressed.degrees * press
        let scaleX = 1 + (lifted.scaleX - 1) * hover + (pressed.scaleX - 1) * press
        let scaleY = 1 + (lifted.scaleY - 1) * hover + (pressed.scaleY - 1) * press
        return CGAffineTransform(translationX: x + lifted.pivotX, y: y + lifted.pivotY)
            .rotated(by: degrees * .pi / 180).scaledBy(x: scaleX, y: scaleY)
            .translatedBy(x: -lifted.pivotX, y: -lifted.pivotY)
    }
}

// MARK: - Animated Fill Masks

/// The first pass lays down separate pencil strokes. On the way back the pencil fills the gaps.
struct FavoritePencilFill: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private struct Mark {
        let left, right: CGPoint
        let startsAtLeft: Bool

        func partial(_ fraction: CGFloat) -> Path {
            func edge(at position: CGFloat, side: CGFloat) -> CGPoint {
                let pressure = startsAtLeft ? 1 - position : position
                return CGPoint(
                    x: left.x + (right.x - left.x) * position + side * 0.28,
                    y: left.y + (right.y - left.y) * position + side * (0.7 + 0.25 * pressure))
            }
            let start = startsAtLeft ? 0 : 1 - fraction
            let end = startsAtLeft ? fraction : 1
            var path = Path()
            path.addLines([
                edge(at: start, side: -1), edge(at: end, side: -1), edge(at: end, side: 1), edge(at: start, side: 1),
            ])
            path.closeSubpath()
            return path
        }
    }

    func path(in rect: CGRect) -> Path {
        guard progress > 0 else { return Path() }
        if progress >= 1 { return Path(rect) }
        let travel = progress * CGFloat(Self.marks.count)
        let complete = Int(travel)
        var ink = Path()
        for stamp in Self.stamps.prefix(complete) { ink.addPath(stamp) }
        let fraction = travel - CGFloat(complete)
        if fraction > 0, complete < Self.marks.count { ink.addPath(Self.marks[complete].partial(fraction)) }
        return ink.scaledTo24Grid(in: rect)
    }

    private static let stamps = marks.map { $0.partial(1) }
    private static let marks: [Mark] = {
        let slope: CGFloat = 0.58
        let vertices = ReaderIcon.Glyph.starVertices
        let edges = zip(vertices, vertices.dropFirst() + vertices.prefix(1))
        let leading = (0..<9).map { 9.8 + 2.7 * CGFloat($0) }
        let returning = leading.dropLast().reversed().map { $0 + 1.35 }
        return (leading + returning).enumerated().compactMap { index, intercept in
            let crossings = edges.compactMap { start, end -> CGFloat? in
                let a = start.y + slope * start.x
                let b = end.y + slope * end.x
                guard intercept >= min(a, b), intercept <= max(a, b), a != b else { return nil }
                return start.x + (end.x - start.x) * (intercept - a) / (b - a)
            }
            guard let first = crossings.min(), let last = crossings.max() else { return nil }
            let left = first - 2.4
            let right = last + 2.4
            let startsAtLeft = index.isMultiple(of: 2)
            let drift: CGFloat = startsAtLeft ? 0.13 : -0.11
            return Mark(
                left: CGPoint(x: left, y: intercept - left * slope),
                right: CGPoint(x: right, y: intercept - right * slope + drift), startsAtLeft: startsAtLeft)
        }
    }()
}

/// A moving mask inks the existing linework. The gray proof underneath stays visible until the ink reaches it.
struct SidebarIconFill: Shape {
    let glyph: ReaderIcon.Glyph
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard progress > 0 else { return Path() }
        if progress >= 1 { return Path(rect) }
        var mask = Path()
        switch glyph {
        case .library:
            let y = 31 * progress - 4
            mask.line([(-2, -5), (26, -5), (26, y - 1), (10, y + 2), (-2, y)], closed: true)
        case .read:
            let drawn = min(1, progress / 0.62)
            mask.addRect(CGRect(x: 5, y: 6.5, width: 14.5 * drawn, height: 11.7))
            let radius = 12 * max(0, (progress - 0.58) / 0.42)
            mask.addRect(CGRect(x: 12 - radius, y: 12 - radius, width: 2 * radius, height: 2 * radius))
        case .calendar:
            mask.addRect(CGRect(x: 0, y: 0, width: 24 * min(1, progress / 0.48), height: 10))
            mask.addRect(CGRect(x: 0, y: 10, width: 24, height: 14 * max(0, (progress - 0.48) / 0.52)))
        case .notebook:
            let x = 31 * progress - 4
            mask.line([(-5, -2), (x + 1, -2), (x - 2, 26), (-5, 26)], closed: true)
        default:
            mask.addRect(CGRect(x: 0, y: 0, width: 24 * progress, height: 24))
        }
        return mask.scaledTo24Grid(in: rect)
    }
}

extension Path {
    fileprivate func scaledTo24Grid(in rect: CGRect) -> Path {
        applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: rect.width / 24, y: rect.height / 24))
    }

    fileprivate mutating func line(_ points: [(CGFloat, CGFloat)], closed: Bool = false) {
        guard let (x, y) = points.first else { return }
        move(to: CGPoint(x: x, y: y))
        line(to: points.dropFirst())
        if closed { closeSubpath() }
    }

    fileprivate mutating func line(to points: some Sequence<(CGFloat, CGFloat)>) {
        for (x, y) in points { addLine(to: CGPoint(x: x, y: y)) }
    }
}
