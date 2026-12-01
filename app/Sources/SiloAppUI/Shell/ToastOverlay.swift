import AppKit
import SiloAppCore
import SwiftUI

/// The general pasteboard, for text the person copies: a placeholder, a host, a command. Never
/// a secret's value.
enum Clipboard {
    @MainActor
    static func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

/// The store's notices, newest at the bottom, at the bottom-trailing corner of the window.
struct ToastOverlay: View {
    let store: SiloStore

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.palette) private var palette
    @Namespace private var toastGlassNamespace

    var body: some View {
        let items = store.toasts.items

        Group {
            if #available(macOS 26, *), SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) {
                // One container, so the notices' glass is drawn together and each one comes
                // and goes as glass.
                GlassEffectContainer(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 8) {
                        ForEach(items) { item in
                            ToastCard(store: store, item: item)
                                .glassEffectID(item.id, in: toastGlassNamespace)
                                .glassEffectTransition(.materialize)
                                .transition(.opacity.combined(with: .offset(y: 6)))
                        }
                    }
                }
            } else {
                VStack(alignment: .trailing, spacing: 8) {
                    ForEach(items) { item in
                        ToastCard(store: store, item: item)
                            .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                }
            }
        }
        .padding(16)
        .siloAnimation(Motion.select, value: items.map(\.id))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(SiloAccessibilityID.toastOverlay)
        .accessibilityLabel("Notices")
    }
}

/// One notice: its mark, its text, a text to copy or a button when it has one, and a close
/// button. A notice that only informs goes on its own after a while; one with something to
/// copy, a button or a failure stays until it is closed, and none goes while the pointer is on it.
private struct ToastCard: View {
    let store: SiloStore
    let item: ToastItem

    @State private var copied = false
    @State private var hovering = false
    @Environment(\.palette) private var palette

    private static let width: CGFloat = 360
    private static let lifetime: Duration = .seconds(6)

    private var goesOnItsOwn: Bool {
        (item.kind == .info || item.kind == .success) && item.detail == nil && item.action == nil
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 16, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(item.message)
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let detail = item.detail {
                    detailRow(detail)
                }
                if let action = item.action {
                    ActionButton(title: action.title, size: .compact) {
                        store.dismissToast(item.id)
                        Task { await store.performRevert(action) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            IconButton(symbol: "xmark", title: "Close", compact: true) {
                store.dismissToast(item.id)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .frame(width: Self.width)
        .siloFloatingPanel(.toast)
        .accessibilityElement(children: .contain)
        .onHover { hovering = $0 }
        // The wait starts again each time the pointer leaves.
        .task(id: hovering) {
            guard goesOnItsOwn, !hovering else { return }
            try? await Task.sleep(for: Self.lifetime)
            guard !Task.isCancelled else { return }
            store.dismissToast(item.id)
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    @ViewBuilder
    private func detailRow(_ detail: ToastItem.CopyableDetail) -> some View {
        if #available(macOS 26, *) {
            // Concentric with the card, never rounder than a control.
            detailRow(detail, shape: ConcentricRectangle(corners: .concentric(minimum: .fixed(Metrics.Radius.control)), isUniform: true))
        } else {
            detailRow(detail, shape: RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
        }
    }

    private func detailRow<S: Shape>(_ detail: ToastItem.CopyableDetail, shape: S) -> some View {
        HStack(spacing: 6) {
            Text(detail.text)
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 6)
            ActionButton(title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc", size: .compact) {
                Clipboard.copy(detail.text)
                copied = true
            }
            .help("Copy \(detail.title.lowercased())")
            .accessibilityLabel("Copy \(detail.title.lowercased())")
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .frame(height: Metrics.regularHeight)
        .background(shape.fill(palette.hover))
    }

    private var symbol: String {
        switch item.kind {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch item.kind {
        case .info, .warning: palette.ink2
        case .success: palette.emerald
        case .error: palette.crimson
        }
    }
}
