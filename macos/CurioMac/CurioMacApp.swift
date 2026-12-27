import SwiftUI

@main
struct CurioMacApp: App {
    @State private var environment = AppEnvironment()
    @State private var settingsNavigation = MacSettingsNavigation()

    var body: some Scene {
        WindowGroup {
            MacDeskView()
                .environment(environment)
                .environment(settingsNavigation)
                .curioTheme()
                .frame(minWidth: 1080, minHeight: 680)
        }
        .defaultSize(width: 1240, height: 800)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            MacDeskMenuCommands()
        }

        MenuBarExtra("Curio", systemImage: "bookmark") {
            MacMenuBarCapture()
                .environment(environment)
        }

        Settings {
            MacSettingsView()
                .environment(environment)
                .environment(settingsNavigation)
                .curioTheme()
        }
    }
}
