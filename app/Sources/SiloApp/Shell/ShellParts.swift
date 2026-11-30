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
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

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

/// A dimmed backdrop with one panel on it. The panel hangs a fifth of the way down the window,
/// so its top edge stays put while its height changes. A click on the backdrop closes it.
struct FloatingPanelLayer<Panel: View>: View {
    let width: CGFloat
    let onDismiss: @MainActor () -> Void
    @ViewBuilder let panel: Panel

    @Environment(\.palette) private var palette

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                Color.black.opacity(palette.isDark ? 0.45 : 0.20)
                    .contentShape(Rectangle())
                    .onTapGesture { onDismiss() }
                    .accessibilityHidden(true)

                panel
                    .frame(width: min(width, max(proxy.size.width - 32, 0)))
                    .frame(maxHeight: max(proxy.size.height * 0.75, 0), alignment: .top)
                    .fixedSize(horizontal: false, vertical: true)
                    .siloFloatingPanel()
                    .padding(.top, (proxy.size.height * 0.16).rounded())
                    .accessibilityAddTraits(.isModal)
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

/// The title row of a floating panel, with its close button.
struct PanelHeader<Trailing: View>: View {
    let title: String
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
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 44)
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(title: String, onClose: @escaping @MainActor () -> Void) {
        self.init(title: title, onClose: onClose) { EmptyView() }
    }
}
