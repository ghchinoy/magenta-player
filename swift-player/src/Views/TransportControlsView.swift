import SwiftUI

struct MainPlaybackButton: View {
    let state: PlayerState
    var isEnabled: Bool = true
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var icon: String {
        if state.isPaused { return "play.circle.fill" }
        if state.isPlaying { return "pause.circle.fill" }
        return "play.circle.fill"
    }

    private var label: String {
        if state.isPaused { return "Resume" }
        if state.isPlaying { return "Pause" }
        return "Play"
    }

    private var backgroundColor: Color {
        guard isEnabled else { return Color.secondary.opacity(0.2) }
        if state.isPaused { return .green }
        if state.isPlaying { return .orange }
        return .green
    }

    private var helpText: String {
        guard isEnabled else { return "Load a model first (⌘O)" }
        if state.isPaused { return "Resume generation (⌘P or Space)" }
        if state.isPlaying { return "Pause — keeps context, silent (⌘P or Space)" }
        return "Start generation (⌘P or Space)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 28))
                Text(label).font(.title3).fontWeight(.semibold)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(backgroundColor)
            .foregroundColor(isEnabled ? .white : .secondary)
            .cornerRadius(10)
            .shadow(radius: isEnabled && isHovering ? 6 : isEnabled ? 3 : 0)
            .scaleEffect(!reduceMotion && isEnabled && isHovering ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .accessibilityLabel(label)
        .accessibilityHint(helpText)
        .help(helpText)
    }
}

struct StopButton: View {
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "stop.circle.fill").font(.system(size: 22))
                Text("Stop").font(.body).fontWeight(.semibold)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.red)
            .foregroundColor(.white)
            .cornerRadius(10)
            .shadow(radius: isHovering ? 5 : 2)
            .scaleEffect(!reduceMotion && isHovering ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Stop")
        .accessibilityHint("Stop generation and clear audio context")
        .help("Stop generation and clear context (⌘.)")
    }
}

struct ResetContextButton: View {
    let action: () -> Void
    @State private var isHovering = false
    @State private var didFlash = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            action()
            withAnimation(.easeOut(duration: 0.12)) { didFlash = true }
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                withAnimation(.easeOut(duration: 0.2)) { didFlash = false }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 16, weight: .semibold))
                Text("Reset")
                    .font(.title3).fontWeight(.semibold)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(didFlash ? Color.orange : Color.secondary.opacity(isHovering ? 0.25 : 0.15))
            .foregroundColor(didFlash ? .white : .primary)
            .cornerRadius(10)
            .shadow(radius: isHovering ? 4 : 2)
            .scaleEffect(!reduceMotion && isHovering ? 1.03 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isHovering)
            .animation(.easeOut(duration: 0.12), value: didFlash)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("Reset Context")
        .accessibilityHint("Re-anchors generation to the current style prompt")
        .help("Reset audio context — re-anchors generation to the current prompt (⌘R)")
    }
}

/// Small icon-only button, sized to sit inline with the model description
/// text under the header.
struct CompactIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(isHovering ? .accentColor : .secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
                .background(
                    Circle().fill(isHovering ? Color.secondary.opacity(0.15) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}
