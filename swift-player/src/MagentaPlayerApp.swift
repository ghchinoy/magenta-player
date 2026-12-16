import AppKit
import SwiftUI

/// AppKit delegate providing a native macOS Dock menu for background playback control.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var playerManager: PlayerManager?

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
    @State private var showingAbout = false
    @State private var showingDownload = false

    var body: some Scene {
        // Single-instance native macOS Window (macOS 14+)
        Window("Magenta RealTime", id: "main") {
            PlayerView(
                playerManager: playerManager,
                downloader: downloader,
                showingAbout: $showingAbout,
                showingDownload: $showingDownload
            )
            .frame(minWidth: 800, minHeight: 620)
            .onAppear {
                appDelegate.playerManager = playerManager
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            // Standard About panel replaced with our custom sheet
            CommandGroup(replacing: .appInfo) {
                Button("About Magenta Player") {
                    showingAbout = true
                }
            }

            // Remove "New" — this is a single-instance audio instrument
            CommandGroup(replacing: .newItem) {}

            // File > Load Model… (⌘O) & Download Model… (⇧⌘D)
            CommandGroup(after: .newItem) {
                Button("Load Model…") {
                    ModelFilePicker.present { path in
                        playerManager.loadModel(at: path)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(playerManager.isLoadingModel)

                Button("Download Model…") {
                    showingDownload = true
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(playerManager.isLoadingModel)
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

                Button("Reset Context") {
                    playerManager.resetContext()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!playerManager.state.isGenerating)
            }
        }
    }
}
