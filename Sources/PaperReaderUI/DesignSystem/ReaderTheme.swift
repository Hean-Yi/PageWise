import AppKit
import CoreText
import SwiftUI

enum ReaderTheme {
    static let accent = adaptive(light: 0x9F503A, dark: 0xE8A086)
    static let canvas = adaptive(light: 0xF9F8F3, dark: 0x23221E)
    static let surface = adaptive(light: 0xFFFDF8, dark: 0x2C2B26)
    static let sidebar = adaptive(light: 0xF1EFE8, dark: 0x1E1D1A)
    static let elevated = adaptive(light: 0xEDE8DD, dark: 0x35322B)
    static let ink = adaptive(light: 0x292822, dark: 0xF0EEE7)
    static let muted = adaptive(light: 0x69665E, dark: 0xB6B2A7)
    static let line = adaptive(light: 0xDFDDD3, dark: 0x44413A)
    static let searchHighlight = adaptive(light: 0xF5DFA5, dark: 0x66502B)

    private struct EditorialFontKey: Hashable {
        let sizeTenths: Int
        let weight: Font.Weight
    }

    @MainActor private static var editorialCache: [EditorialFontKey: Font] = [:]

    @MainActor static func editorial(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let key = EditorialFontKey(sizeTenths: Int((size * 10).rounded()), weight: weight)
        if let cached = editorialCache[key] { return cached }
        let font = Font(CTFontCreateWithFontDescriptor(editorialDescriptor, size, nil)).weight(weight)
        editorialCache[key] = font
        return font
    }

    @MainActor private static let editorialDescriptor: CTFontDescriptor = {
        let system = NSFont.systemFont(ofSize: 17).fontDescriptor
        let serif = (system.withDesign(.serif) ?? system) as CTFontDescriptor
        let songti = CTFontDescriptorCreateWithNameAndSize("STSongti-SC-Regular" as CFString, 0)
        return CTFontDescriptorCreateCopyWithAttributes(serif, [kCTFontCascadeListAttribute: [songti]] as CFDictionary)
    }()

    static func iconTarget(_ desktopSize: CGFloat) -> CGFloat { desktopSize }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
            })
    }
}

enum ReaderMotion {
    static func feedback(_ reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .easeOut(duration: 0.14) }
    static func disclosure(_ reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .smooth(duration: 0.23) }
    static func navigation(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.30, extraBounce: 0)
    }
    static func sidebar(_ reduceMotion: Bool) -> Animation? { reduceMotion ? nil : .smooth(duration: 0.26) }
    static func arrival(y: CGFloat = 0) -> AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(y: y)), removal: .identity)
    }
}

// MARK: - Control Surfaces, Targets & Selection

extension View {
    func readerGlassSurface(
        in shape: some InsettableShape, fallback: Color = ReaderTheme.surface, bordered: Bool = false
    ) -> some View {
        background {
            ReaderControlBackdrop(shape: shape, fallback: fallback, bordered: bordered)
                .accessibilityHidden(true).allowsHitTesting(false)
        }
    }

    func readerFloatingButton(_ shape: ButtonBorderShape) -> some View {
        modifier(ReaderFloatingButtonStyle(shape: shape))
    }

    @ViewBuilder func readerGlassGroup() -> some View {
        if #available(macOS 26, iOS 26, *) { GlassEffectContainer(spacing: 0) { self } } else { self }
    }

    @ViewBuilder func readerSystemToolbarBackground() -> some View {
        if #available(macOS 26, *) { self } else { toolbarBackgroundVisibility(.hidden, for: .windowToolbar) }
    }

    /// Apply to a button's label so its full visual slot responds to a tap.
    func readerIconTarget(macOS desktopSize: CGFloat = 28) -> some View {
        let minimum = ReaderTheme.iconTarget(desktopSize)
        return frame(minWidth: minimum, minHeight: minimum).contentShape(Rectangle())
    }

    /// Keep the native button in the key loop and draw focus around its entire target.
    func readerPlainButton(cornerRadius: CGFloat = 7) -> some View {
        modifier(ReaderPlainButton(cornerRadius: cornerRadius))
    }

    func sidebarSelectionTarget(_ selected: Bool) -> some View {
        anchorPreference(key: SidebarSelectionBounds.self, value: .bounds) { selected ? $0 : nil }
    }

    /// Move one surface behind the controls. Labels, hit targets and keyboard focus stay in place.
    func sidebarSelectionIndicator(
        for selection: some Equatable, in shape: some InsettableShape, reduceMotion: Bool
    ) -> some View {
        backgroundPreferenceValue(SidebarSelectionBounds.self) { anchor in
            GeometryReader { geometry in
                if let anchor {
                    let rect = geometry[anchor]
                    Color.clear
                        .readerGlassSurface(in: shape, fallback: ReaderTheme.elevated)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .animation(ReaderMotion.sidebar(reduceMotion), value: selection)
                }
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct ReaderControlBackdrop<Surface: InsettableShape>: View {
    let shape: Surface
    let fallback: Color
    let bordered: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if #available(macOS 26, iOS 26, *), !reduceTransparency {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(fallback).overlay { if bordered { shape.strokeBorder(ReaderTheme.line) } }
        }
    }
}

private struct ReaderFloatingButtonStyle: ViewModifier {
    let shape: ButtonBorderShape
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26, iOS 26, *), !reduceTransparency {
            content.readerIconButtonStyle(.glass).buttonBorderShape(shape).controlSize(.large)
        } else {
            content.readerIconButtonStyle(.bordered).buttonBorderShape(shape).controlSize(.large)
                .background(ReaderTheme.surface, in: shape)
        }
    }
}

private struct ReaderPlainButton: ViewModifier {
    let cornerRadius: CGFloat
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.readerIconButtonStyle(.plain).focused($focused).focusEffectDisabled()
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(ReaderTheme.accent, lineWidth: 2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
}

private struct SidebarSelectionBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// The current page is the only mounted surface. Its offset follows the same critically damped
/// spring in either direction, including when a new destination interrupts an unfinished navigation.
struct WorkspaceArrival: ViewModifier {
    let destination: CGPoint
    let background: Color
    var usesCompactNavigation = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        // In compact columns NavigationSplitView supplies the platform transition.
        let skipArrival = reduceMotion || (usesCompactNavigation && sizeClass == .compact)
        let location = CGPoint(x: layoutDirection == .rightToLeft ? -destination.x : destination.x, y: destination.y)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transaction(value: location) {
                $0.animation = nil
                $0.disablesAnimations = true
            }
            .modifier(
                ArrivalSurface(
                    location: location, destination: location, paper: background,
                    usesClearBackground: background == .clear, moves: !skipArrival)
            )
            .animation(ReaderMotion.navigation(skipArrival), value: location)
            .background(background)
            .clipped()
    }

    private struct ArrivalSurface: AnimatableModifier {
        var location: CGPoint
        let destination: CGPoint
        let paper: Color
        let usesClearBackground: Bool
        let moves: Bool

        nonisolated var animatableData: CGPoint.AnimatableData {
            get { location.animatableData }
            set { location.animatableData = newValue }
        }

        func body(content: Content) -> some View {
            let x = moves ? destination.x - location.x : 0
            let y = moves ? destination.y - location.y : 0
            let travel = Double(abs(x) + abs(y))
            content
                .opacity(usesClearBackground ? max(0.65, 1 - travel / 24) : 1)
                .overlay {
                    paper.opacity(usesClearBackground ? 0 : min(0.42, travel / 40))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .offset(x: x, y: y)
        }
    }
}
