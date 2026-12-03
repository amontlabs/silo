import SiloClient
import SwiftUI

// MARK: - Computer state

extension ComputerState {
    /// The state in plain words, shown beside the mark and read by VoiceOver.
    var title: String {
        switch self {
        case .settingUp: "Setting up"
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running: "Running"
        case .stopping: "Stopping"
        case .pausing: "Pausing"
        case .paused: "Paused"
        case .resuming: "Resuming"
        case .dropping: "Dropping"
        case .restoring: "Restoring"
        case .notObserved: "Not observed"
        }
    }

    /// True while the computer is moving from one state to another.
    var isTransitional: Bool {
        switch self {
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: true
        case .running, .paused, .stopped, .notObserved: false
        }
    }
}

/// A mark that tells the state by shape as well as by color: a filled dot runs, two bars are
/// paused, a hollow ring is stopped, a broken ring is not observed, and a ring with a pulsing
/// center is a change in progress.
/// Under Reduce Motion the center stays lit and does not pulse.
struct ComputerStatusMark: View {
    let state: ComputerState
    /// Writes the state's name beside the mark.
    var showsTitle: Bool = false

    @Environment(\.palette) private var palette

    private let side: CGFloat = 8
    private let stroke: CGFloat = 1.5

    var body: some View {
        HStack(spacing: 6) {
            mark
                .frame(width: side, height: side)
            if showsTitle {
                Text(state.title)
                    .font(.silo(.small))
                    .foregroundStyle(state == .running ? palette.ink : palette.ink2)
                    .lineLimit(1)
            }
        }
        .help(state.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.title)
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .running:
            Circle().fill(palette.emerald)
        case .paused:
            HStack(spacing: 1.5) {
                Rectangle().fill(palette.ink2).frame(width: stroke)
                Rectangle().fill(palette.ink2).frame(width: stroke)
            }
            .padding(.horizontal, 1.5)
        case .stopped:
            Circle().strokeBorder(palette.ink2, lineWidth: stroke)
        // Whether it runs is not known: the ring of a stopped computer, broken.
        case .notObserved:
            Circle().strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: stroke, dash: [2, 2]))
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            TransitionMark()
        }
    }
}

/// The ring of a change in progress, with a center that pulses once every 1.4 seconds: it dims
/// to 55% and back. The pulse is one repeating animation that the render server plays, so the
/// view's body is not evaluated on every frame.
private struct TransitionMark: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(palette.ink2, lineWidth: 1.5)
            Circle()
                .fill(palette.ink)
                .opacity(pulsing ? 0.55 : 1)
                // Turning the pulse off lights the center at once and ends the animation.
                .animation(pulsing ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : nil, value: pulsing)
                .padding(2.25)
        }
        .onAppear { pulsing = !reduceMotion }
        .onDisappear { pulsing = false }
        .onChange(of: reduceMotion) { _, reduce in pulsing = !reduce }
    }
}

// MARK: - Network mode

extension NetworkMode {
    var title: String {
        switch self {
        case .open: "Open"
        case .limited: "Limited"
        case .closed: "Closed"
        }
    }

    var symbol: String {
        switch self {
        case .open: "globe"
        case .limited: "shield"
        case .closed: "wifi.slash"
        }
    }

    /// What the mode lets the computer reach, in six words or fewer: the tooltip. Even an open
    /// computer never reaches the local network or the Mac.
    var summary: String {
        switch self {
        case .open: "Public internet; no LAN or Mac"
        case .limited: "Only listed hosts; no LAN"
        case .closed: "No network access"
        }
    }
}

/// The network mode of a computer: a symbol and its name in a small bordered badge. The mode is
/// told by symbol and word, never by color. The badge is neutral on purpose: amber is for what
/// waits for the owner, for a gap and for a host seen for the first time.
struct NetworkModeBadge: View {
    let mode: NetworkMode
    var compact: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)

        HStack(spacing: 4) {
            Image(systemName: mode.symbol)
                .font(.system(size: compact ? 9 : 10, weight: .medium))
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(mode.title)
                .font(.silo(compact ? .caption : .small, weight: .medium))
        }
        .foregroundStyle(palette.ink)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 5)
        .frame(minHeight: compact ? 16 : 18)
        .background(shape.fill(palette.hover))
        .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
        .help(mode.summary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Network \(mode.title.lowercased())")
        .accessibilityValue(mode.summary)
    }
}

// MARK: - Engine connection

/// Whether the app is talking to Silo's engine.
enum EngineConnection: Sendable, CaseIterable {
    case connected, connecting, disconnected

    var title: String {
        switch self {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnected: "Disconnected"
        }
    }
}

/// A small mark for the engine's connection, told by shape as well as color: a filled dot is
/// connected, a dashed ring is connecting (it turns, and stands still under Reduce Motion), and a
/// ring with a slash is disconnected. Every phase keeps the same colors, so contrast never dips.
struct ConnectionDot: View {
    let connection: EngineConnection

    @Environment(\.palette) private var palette

    private let side: CGFloat = 8

    var body: some View {
        Group {
            switch connection {
            case .connected:
                Circle().fill(palette.emerald)
            case .connecting:
                TurningRing()
            case .disconnected:
                ZStack {
                    Circle().strokeBorder(palette.crimson, lineWidth: 1.5)
                    Capsule()
                        .fill(palette.crimson)
                        .frame(width: 1.5, height: side + 2)
                        .rotationEffect(.degrees(45))
                }
                .clipShape(Circle().inset(by: -1))
            }
        }
        .frame(width: side, height: side)
        .help(connection.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Engine \(connection.title.lowercased())")
    }
}

/// The dashed ring of `ConnectionDot` while connecting: one turn every two seconds, played by the
/// render server as one repeating animation. Under Reduce Motion it stands still.
private struct TurningRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.palette) private var palette
    @State private var turning = false

    var body: some View {
        Circle()
            .strokeBorder(palette.ink2, style: StrokeStyle(lineWidth: 1.5, dash: [2, 1.6]))
            .rotationEffect(.degrees(turning ? 360 : 0))
            // Turning off sets the angle back at once and ends the animation.
            .animation(turning ? .linear(duration: 2).repeatForever(autoreverses: false) : nil, value: turning)
            .onAppear { turning = !reduceMotion }
            .onDisappear { turning = false }
            .onChange(of: reduceMotion) { _, reduce in turning = !reduce }
    }
}
