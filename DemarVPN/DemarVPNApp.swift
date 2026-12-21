import SwiftUI

@main
struct DemarVPNApp: App {
    @State private var appState = AppState()
    @State private var snackBar = SnackBarController()

    init() {
        // iOS: Bundle preferredLocalizations (system per-app language). macOS: stored AppleLanguages.
        _ = AppLanguage.shared
        FontAwesomeBrands.register()
        AppTheme.configureAppearance()
        VpnHostHooks.ensureOpenFluxForReconnect = {
            try await OpenFluxHostProcess.ensureSidecarRunning()
        }
        OpenFluxHostProcess.onCarrierIPs = { ips in
            NativeVpnService.mergeCarrierExcludes(ips)
        }
    }

    var body: some Scene {
        #if os(macOS)
        macScenes
        #else
        WindowGroup { rootContent }
        #endif
    }

    #if os(macOS)
    @SceneBuilder
    private var macScenes: some Scene {
        // Reuse existing main window for demarvpn://; hide File → New Window.
        WindowGroup {
            rootContent
                .frame(minWidth: 900, minHeight: 420)
                .handlesExternalEvents(preferring: Set(arrayLiteral: "*"), allowing: Set(arrayLiteral: "*"))
        }
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: Set(arrayLiteral: "*"))
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Window(String(localized: "Custom checks"), id: CustomEgressProbesWindow.id) {
            CustomEgressProbesPanel()
                .preferredColorScheme(.dark)
                .customEgressProbesMacWindowFrame()
        }
        .defaultSize(
            width: CustomEgressProbesWindow.width,
            height: CustomEgressProbesWindow.height
        )
        .windowResizability(.contentSize)
        .windowToolbarStyle(.unified(showsTitle: true))
    }
    #endif

    @ViewBuilder
    private var rootContent: some View {
        ContentView(appState: appState, snackBar: snackBar)
            .preferredColorScheme(.dark)
            #if os(iOS)
            .demarDynamicIslandBadge()
            #endif
            .onOpenURL { url in
                Task { await appState.consumeIncomingURL(url) }
            }
    }
}
