import AppKit
import SwiftUI

/// AppKit delegate providing regular activation for standalone SwiftPM launches
/// and a native macOS Dock menu for background playback control.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var playerManager: PlayerManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
        let requestedAppearance = env["MAGENTA_APPEARANCE"]?.lowercased()
        if args.contains("--dark") || requestedAppearance == "dark" {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        } else if args.contains("--light") || requestedAppearance == "light" {
            NSApp.appearance = NSAppearance(named: .aqua)
        }

        if let sizeSpec = env["MAGENTA_WINDOW_SIZE"] {
            let parts = sizeSpec.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2, parts[0] >= 320, parts[1] >= 320 {
                let targetSize = NSSize(width: parts[0], height: parts[1])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    NSApp.windows.first?.setContentSize(targetSize)
                }
            }
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let player = playerManager else { return nil }
        let menu = NSMenu()

        let playItem = NSMenuItem(
            title: player.primaryTransportLabel,
            action: #selector(handleTogglePlay),
            keyEquivalent: ""
        )
        playItem.target = self
        playItem.isEnabled = player.isModelLoaded && !player.isLoadingModel
        menu.addItem(playItem)

        let stopItem = NSMenuItem(
            title: "Stop",
            action: #selector(handleStop),
            keyEquivalent: ""
        )
        stopItem.target = self
        stopItem.isEnabled = player.state.isPlaying
        menu.addItem(stopItem)

        menu.addItem(.separator())

        let muteItem = NSMenuItem(
            title: player.parameters.mute ? "Unmute" : "Mute",
            action: #selector(handleToggleMute),
            keyEquivalent: ""
        )
        muteItem.target = self
        menu.addItem(muteItem)

        return menu
    }

    @objc private func handleTogglePlay() {
        playerManager?.smartToggle()
    }

    @objc private func handleStop() {
        playerManager?.stop()
    }

    @objc private func handleToggleMute() {
        playerManager?.toggleMute()
    }
}

@main
struct MagentaPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var playerManager = PlayerManager()
    @State private var downloader = ModelDownloader()
    @State private var voiceTranscriber = VoiceMemoTranscriber()
    @State private var liveMicBridge = LiveMicMIDIBridge()
    @State private var showingAbout = false
    @State private var showingDownload = false

    var body: some Scene {
        // Primary resizable macOS studio window
        WindowGroup("Magenta RealTime", id: "studio") {
            PlayerView(
                playerManager: playerManager,
                downloader: downloader,
                voiceTranscriber: voiceTranscriber,
                liveMicBridge: liveMicBridge,
                showingAbout: $showingAbout,
                showingDownload: $showingDownload
            )
            .frame(minWidth: 700, minHeight: 480)
            .onAppear {
                let manager = playerManager
                appDelegate.playerManager = manager
                liveMicBridge.onNoteOn = { [weak manager] note in
                    manager?.setNoteOn(note)
                }
                liveMicBridge.onNoteOff = { [weak manager] note in
                    manager?.setNoteOff(note)
                }
                liveMicBridge.onAllNotesOff = { [weak manager] in
                    manager?.allNotesOff()
                }
            }
            .onOpenURL { url in
                if VoiceMemoTranscriber.isSupportedAudioFile(url) {
                    voiceTranscriber.transcribe(url: url)
                }
            }
        }
        .defaultSize(width: 960, height: 560)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            // Standard About panel replaced with our custom sheet
            CommandGroup(replacing: .appInfo) {
                Button("About Magenta Player") {
                    showingAbout = true
                }
            }

            // Remove "New" — this is a single-instance audio instrument
            CommandGroup(replacing: .newItem) {}

            // File > Load Model… (⌘O), Download Model… (⇧⌘D), Transcribe Voice Memo… (⇧⌘T)
            CommandGroup(after: .newItem) {
                Button("Load Model…") {
                    ModelFilePicker.present { path in
                        playerManager.loadModel(at: path)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(playerManager.isLoadingModel)

                Button("Download Models…") {
                    showingDownload = true
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(playerManager.isLoadingModel)

                Divider()

                Button("Transcribe Voice Memo…") {
                    voiceTranscriber.pickAndTranscribe()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(voiceTranscriber.isTranscribing)
            }

            // Player menu — directly bound to @Observable PlayerManager state
            CommandMenu("Player") {
                Button(playerManager.primaryTransportLabel) {
                    playerManager.smartToggle()
                }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(!playerManager.isModelLoaded || playerManager.isLoadingModel)

                Button("Stop") {
                    playerManager.stop()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!playerManager.state.isPlaying)

                Button(playerManager.parameters.mute ? "Unmute" : "Mute") {
                    playerManager.toggleMute()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Button(liveMicBridge.isRunning ? "Stop Live Mic → CoreMIDI" : "Start Live Mic → CoreMIDI") {
                    liveMicBridge.toggle()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Divider()

                Button("Reset Context") {
                    playerManager.resetContext()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!playerManager.state.isGenerating)
            }
        }

        // Native macOS Settings scene (⌘,)
        Settings {
            MagentaSettingsView(
                voiceTranscriber: voiceTranscriber,
                earBridge: playerManager.earBridge,
                liveMicBridge: liveMicBridge
            )
        }

        // Menu bar quick-toggle so creators can toggle Live Mic -> CoreMIDI while in Logic/Ableton
        MenuBarExtra(
            "Magenta Ear",
            systemImage: liveMicBridge.isRunning ? "mic.fill" : "music.note"
        ) {
            Text(liveMicBridge.isRunning ? "Live: \(liveMicBridge.currentPitchLabel)" : "Ear Bridge Idle")
                .font(.caption)
            Divider()
            Button(liveMicBridge.isRunning ? "Stop Live Mic → CoreMIDI" : "Start Live Mic → CoreMIDI") {
                liveMicBridge.toggle()
            }
            Button("Transcribe Voice Memo…") {
                NSApplication.shared.activate(ignoringOtherApps: true)
                voiceTranscriber.pickAndTranscribe()
            }
            Divider()
            Button("Show Magenta Player") {
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
        }
    }
}
