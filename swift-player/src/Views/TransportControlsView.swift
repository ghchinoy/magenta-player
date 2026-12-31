import SwiftUI

struct MainPlaybackButton: View {
    let state: PlayerState
    var isEnabled: Bool = true
    let action: () -> Void

    private var icon: String {
        if state.isPaused { return "play.fill" }
        if state.isPlaying { return "pause.fill" }
        return "play.fill"
    }

    private var label: String {
        if state.isPaused { return "Resume" }
        if state.isPlaying { return "Pause" }
        return "Play"
    }

    private var tintColor: Color {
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
            Label(label, systemImage: icon)
                .font(.headline)
                .frame(minWidth: 96)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(tintColor)
        .disabled(!isEnabled)
        .accessibilityHint(helpText)
        .help(helpText)
    }
}

struct StopButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text("Stop")
                    .foregroundStyle(.primary)
            } icon: {
                Image(systemName: "stop.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
            }
            .font(.headline)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(.red)
        .accessibilityLabel("Stop")
        .accessibilityHint("Stop generation and clear audio context")
        .help("Stop generation and clear context (⌘.)")
    }
}

struct ResetContextButton: View {
    let action: () -> Void
    @State private var didFlash = false

    var body: some View {
        Button {
            action()
            withAnimation(.easeOut(duration: 0.12)) { didFlash = true }
            Task {
                try? await Task.sleep(nanoseconds: 250_000_000)
                withAnimation(.easeOut(duration: 0.2)) { didFlash = false }
            }
        } label: {
            Label("Reset", systemImage: "arrow.counterclockwise")
                .font(.headline)
                .foregroundStyle(didFlash ? .orange : .primary)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .tint(didFlash ? .orange : nil)
        .accessibilityLabel("Reset Context")
        .accessibilityHint("Re-anchors generation to the current style prompt")
        .help("Reset audio context — re-anchors generation to the current prompt (⌘R)")
    }
}
