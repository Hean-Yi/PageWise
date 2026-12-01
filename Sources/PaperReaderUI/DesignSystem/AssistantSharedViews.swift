import SwiftUI

/// Compact inline prompt shown in empty assistant views when model credentials are not configured.
struct ModelSetupBanner: View {
    let message: String
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "slider.horizontal.3").foregroundStyle(ReaderTheme.accent)
            Text(message).font(.caption).foregroundStyle(ReaderTheme.muted)
            Spacer(minLength: 4)
            Button("去设置", action: onOpenSettings)
                .buttonStyle(.borderless).font(.caption.weight(.medium))
        }
        .padding(11)
        .background(ReaderTheme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ReaderTheme.line))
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
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .font(.caption).padding(.vertical, 3).contentShape(Rectangle())
            }
            .readerIconButtonStyle(.plain)
            .accessibilityValue(isExpanded ? "已展开" : "已收起")
            if isExpanded || showsBodyWhenCollapsed {
                content()
                    .font(.caption)
                    .padding(.leading, 11)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(ReaderTheme.line).frame(width: 1)
                    }
                    .padding(.leading, 7)
            }
        }
        .foregroundStyle(ReaderTheme.muted)
    }
}
