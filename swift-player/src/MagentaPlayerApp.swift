import SwiftUI

// Notification names used to bridge menu-bar commands → PlayerView
extension Notification.Name {
    static let magentaLoadModel     = Notification.Name("MagentaLoadModel")
    static let magentaDownloadModel = Notification.Name("MagentaDownloadModel")
    static let magentaTogglePlay    = Notification.Name("MagentaTogglePlay")
    static let magentaStop          = Notification.Name("MagentaStop")
    static let magentaToggleMute    = Notification.Name("MagentaToggleMute")
    static let magentaResetContext  = Notification.Name("MagentaResetContext")
    static let magentaShowAbout     = Notification.Name("MagentaShowAbout")
}

@main
struct MagentaPlayerApp: App {
    var body: some Scene {
        WindowGroup {
            PlayerView()
                .frame(minWidth: 800, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            // Standard About panel replaced with our custom sheet
            CommandGroup(replacing: .appInfo) {
                Button("About Magenta Player") {
                    NotificationCenter.default.post(name: .magentaShowAbout, object: nil)
                }
            }

            // Remove "New" — this is not a document-based app
            CommandGroup(replacing: .newItem) {}

            // File > Load Model… (⌘O) & Download Model… (⇧⌘D)
            CommandGroup(after: .newItem) {
                Button("Load Model…") {
                    NotificationCenter.default.post(name: .magentaLoadModel, object: nil)
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Download Model…") {
                    NotificationCenter.default.post(name: .magentaDownloadModel, object: nil)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }

            // Player menu — uses modifier shortcuts so unmodified Space never
            // hijacks text entry in the style prompt field.
            CommandMenu("Player") {
                Button("Play / Pause / Resume") {
                    NotificationCenter.default.post(name: .magentaTogglePlay, object: nil)
                }
                .keyboardShortcut("p", modifiers: .command)

                Button("Stop") {
                    NotificationCenter.default.post(name: .magentaStop, object: nil)
                }
                .keyboardShortcut(".", modifiers: .command)

                Button("Mute / Unmute") {
                    NotificationCenter.default.post(name: .magentaToggleMute, object: nil)
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Button("Reset Context") {
                    NotificationCenter.default.post(name: .magentaResetContext, object: nil)
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}
