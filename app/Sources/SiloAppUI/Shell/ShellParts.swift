import SiloAppCore
import SwiftUI

// MARK: - Rows and floating panels

/// A row that is a button: a hover fill, a stronger fill while pressed or picked by the arrow
/// keys, and the family's focus ring. It never takes the keyboard, so typing stays in a field.
struct ShellRow<Label: View>: View {
    var highlighted: Bool = false
    let action: @MainActor () -> Void
    @ViewBuilder var label: Label

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label
                .padding(.horizontal, 8)
        }
        .buttonStyle(ShellRowStyle(hovered: hovering, selected: highlighted))
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

struct ShellRowStyle: ButtonStyle {
    var hovered: Bool = false
    var selected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ShellRowBody(configuration: configuration, hovered: hovered, selected: selected)
    }
}

private struct ShellRowBody: View {
    let configuration: ButtonStyleConfiguration
    let hovered: Bool
    let selected: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        if #available(macOS 26, *) {
            // Concentric with the panel it sits in, never rounder than a control.
            styled(ConcentricRectangle(corners: .concentric(minimum: .fixed(Metrics.Radius.control)), isUniform: true))
        } else {
            styled(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        }
    }

    private func styled<S: Shape>(_ shape: S) -> some View {
        configuration.label
            .foregroundStyle(palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(fill))
            .contentShape(shape)
            .siloAnimation(Motion.hover, value: hovered)
    }

    private var fill: Color {
        if configuration.isPressed || selected { return palette.activeFill }
        return hovered ? palette.hover : .clear
    }
}

/// Holds the keyboard for a layer that has no field to put it in, so that the key handlers of
/// the views around it run. It sits beside the layer's controls and never around them.
struct KeyFocusSink: View {
    let focus: FocusState<Bool>.Binding

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .focusable()
            .focusEffectDisabled()
            .focused(focus)
            .accessibilityHidden(true)
    }
}

/// How a panel or the list of computers comes and goes: it fades, and the copy that is going
/// takes no clicks. The phase belongs to that one view, so a view that is fading out stays
/// closed to clicks even when the same panel or another one opens before it has finished.
struct PanelFade: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .allowsHitTesting(phase.isIdentity)
    }
}

/// A dimmed backdrop with one panel on it. The panel hangs near the top of the window, so its
/// top edge stays put while its height changes, and is never taller than three quarters of the
/// window: a scroll view inside it gives up height first. A click on the backdrop closes it.
struct FloatingPanelLayer<Panel: View>: View {
    let width: CGFloat
    let onDismiss: @MainActor () -> Void
    /// The panel's identifier, set on the panel as one element that contains its controls.
    var accessibilityIdentifier: String? = nil
    /// What VoiceOver calls the panel.
    var accessibilityTitle: String? = nil
    @ViewBuilder let panel: Panel

    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                // Light enough that a glass panel still reads the stage under it.
                Color.black.opacity(palette.isDark ? 0.36 : 0.16)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        AppKitTracerBridge.shared.noteBackdropTap(panel: accessibilityIdentifier)
                        onDismiss()
                    }
                    .accessibilityHidden(true)
                    .background {
                        // Lets the tracer see the backdrop from AppKit while tracing is on.
                        if AppTracer.shared.isEnabled {
                            PanelBackdropMarker(id: accessibilityIdentifier ?? "panel")
                        }
                    }

                HeightCap(cap: max((proxy.size.height * 0.75).rounded(), 0)) {
                    panel
                }
                .frame(width: min(width, max(proxy.size.width - 32, 0)))
                .siloFloatingPanel()
                .modifier(PanelIdentifier(id: accessibilityIdentifier, title: accessibilityTitle))
                    .padding(.top, (proxy.size.height * 0.16).rounded())
                    .accessibilityAddTraits(.isModal)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

/// Makes a panel one accessibility element that contains its controls, so its identifier names
/// the panel and is not passed down to each control in it.
private struct PanelIdentifier: ViewModifier {
    let id: String?
    let title: String?

    func body(content: Content) -> some View {
        if let id {
            content
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(id)
                .accessibilityLabel(title.map { Text($0) } ?? Text(""))
        } else {
            content
        }
    }
}

/// The title row of a floating panel, with its close button.
struct PanelHeader<Trailing: View>: View {
    let title: String
    /// Escape presses the close button, even while an AppKit field holds the keyboard.
    var closesOnEscape: Bool = true
    /// The close button's accessibility identifier.
    var closeAccessibilityIdentifier: String? = nil
    let onClose: @MainActor () -> Void
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing
            IconButton(symbol: "xmark", title: "Close (esc)") { onClose() }
                .accessibilityIdentifier(ifSet: closeAccessibilityIdentifier)
                .keyboardShortcut(closesOnEscape ? .cancelAction : nil)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 44)
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(
        title: String, closesOnEscape: Bool = true, closeAccessibilityIdentifier: String? = nil,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.init(
            title: title, closesOnEscape: closesOnEscape, closeAccessibilityIdentifier: closeAccessibilityIdentifier,
            onClose: onClose
        ) { EmptyView() }
    }
}

// MARK: - Size caps

/// Proposes at most `cap` of height to its one view and is as tall as that view answers, so a
/// panel is as tall as its content up to the cap.
struct HeightCap: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let height = min(proposal.height ?? cap, cap)
        let size = view.sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
        return CGSize(width: size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// As wide as its one view wants, between `min` and `max`, and never wider than it is offered:
/// a text in it is truncated at that width instead of running past it, even inside a view that
/// asks for its ideal size.
struct WidthCap: Layout {
    var min: CGFloat = 0
    let max: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let width = self.width(for: proposal, view: view)
        let size = view.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height))
        view.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY - size.height / 2), anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: size.height))
    }

    private func width(for proposal: ProposedViewSize, view: LayoutSubview) -> CGFloat {
        let ideal = view.sizeThatFits(.unspecified).width
        let offered = proposal.width ?? .infinity
        return Swift.max(Swift.min(ideal, max, offered), Swift.min(min, offered))
    }
}
