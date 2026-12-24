//
//  BookmarkApp.swift
//  Curio
//
//  Ports: app/src/main/java/com/example/ui/BookmarkApp.kt
//         (BookmarkApp).
//
//  DESIGN §10 (Screens): root container — auth gate, theme, routed screens, manual-add sheet,
//  reader cover, setUserId. `struct BookmarkApp`; `@State` flags; `if case .signedIn` → shell else
//  `LoginView`; `.task(id: userId){ setUserId }`; FAB on bookmarks; bottom bar hidden on keyboard
//  and on Settings; reader via `.fullScreenCover(item:)`.
//
//  CONVENTIONS mapping:
//  - §4 "@MainActor/@Observable": both view models are injected `@Bindable`/`@Observable` and read
//    directly; the Kotlin `collectAsStateWithLifecycle()` collapses to plain property reads.
//  - §8 "Theme": the System/Light/Dark setting resolves a `darkTheme: Bool?` handed to
//    `.curioTheme(darkTheme:)`. Material You / `dynamicColor` is DROPPED (the static Cosmic palette
//    is canonical), so the Android `useDynamicColor` toggle is removed — Settings keeps the same
//    control wired to a no-op-on-color theming surface (handled in `SettingsView`).
//  - §8 "Glass": the glass tier is resolved ONCE via `resolveGlassTier(override:reduceTransparency:)`
//    (replacing `rememberGlassTier(override)`) and threaded into every screen/bar/FAB, matching the
//    Kotlin `val resolvedTier = rememberGlassTier(glassTierOverride)` hoist.
//  - §4 "Async pattern": `setUserId` runs in `.task(id:)` when the signed-in user id changes,
//    mirroring the Android `LaunchedEffect(signedInState.userId) { setUserId(...) }`.
//  - Drawerless 4-tab shell: Bookmarks, Spaces, Insights and Curio AI live in the glass bottom bar;
//    Settings is reached from a trailing gear (top bar / feed search row) and returns to the prior
//    tab via Back. The connected X account identity lives in `SettingsView`.
//  - The bookmarks feed embeds its own merged search header, so the shared `GlassTopBar` is skipped
//    on the Bookmarks route exactly like the Kotlin `if (currentRoute != Bookmarks)` guard.
//
//  This file references the sibling Screens types ported alongside it (`AuthViewModel`, `LoginView`,
//  `BookmarkFeedView`, `CurioSpacesView`, `CurioInsightsView`, `CurioChatView`, `SettingsView`,
//  `ReaderView`) by their DESIGN §10-declared names/signatures.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Main application container that coordinates theme options, navigation, and high-fidelity glass
/// scaffold layouts. Direct port of the `@Composable fun BookmarkApp(authViewModel, bookmarkViewModel)`.
struct BookmarkApp: View {
    /// OAuth-PKCE controller (auth state + login/redirect/logout). Injected, owned upstream by the
    /// app scene; `@Bindable` so the auth state drives the gate reactively.
    @Bindable var authViewModel: AuthViewModel
    /// Central library view model. Injected, owned upstream; `@Bindable` for the same reason.
    @Bindable var bookmarkViewModel: BookmarkViewModel

    // MARK: - Local navigation / UI flags (Compose `remember { mutableStateOf(...) }`)

    /// The selected top-level destination. Port of `var currentRoute by remember { … Bookmarks }`.
    @State private var currentRoute: CurioDestination = .bookmarks
    /// Prior tab before opening Settings so Back returns to where the user came from.
    @State private var previousTab: CurioDestination = .bookmarks
    /// Manual `GlassTier` override from Settings (`nil` = auto). Persisted in `UserDefaults` via
    /// `GlassTierPreference` so developer overrides survive app restarts.
    @State private var glassTierOverride: GlassTier? = GlassTierPreference.get()
    /// Whether the manual "add bookmark" dialog is showing. Port of `showInputForm`.
    @State private var showInputForm: Bool = false
    /// The bookmark opened in the full-screen reader, or `nil` when closed. Port of
    /// `activeReaderBookmark`. Drives `.fullScreenCover(item:)`.
    @State private var activeReaderBookmark: Bookmark? = nil
    /// Global transient feedback (ports Android `CurioNotifier` + `SnackbarHost`).
    @State private var globalToast: String?

    // MARK: - Environment

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// System color scheme — the `isSystemInDarkTheme()` analogue for the SYSTEM theme setting.
    @Environment(\.colorScheme) private var systemColorScheme

    // MARK: - Derived theme + tier

    /// Resolves the effective dark/light override from the in-app Theme setting, mirroring the
    /// Kotlin `when (themeSetting) { SYSTEM -> sysDark; LIGHT -> false; DARK -> true }`. Returns
    /// `nil` for SYSTEM so `.curioTheme(darkTheme: nil)` follows the system scheme.
    private var darkThemeOverride: Bool? {
        switch bookmarkViewModel.themeSetting {
        case .system: return nil
        case .light: return false
        case .dark: return true
        }
    }

    /// The effective dark flag (used by the Reader cover which forces its own theme wrapper).
    private var isDark: Bool {
        switch bookmarkViewModel.themeSetting {
        case .system: return systemColorScheme == .dark
        case .light: return false
        case .dark: return true
        }
    }

    /// The resolved glass tier (override → Reduce Transparency → native). Resolved ONCE and threaded
    /// everywhere, replacing `rememberGlassTier(glassTierOverride)`.
    private var resolvedTier: GlassTier {
        resolveGlassTier(override: glassTierOverride, reduceTransparency: reduceTransparency)
    }

    /// Binding that updates both local state and `UserDefaults` whenever the override changes.
    private var glassTierOverrideBinding: Binding<GlassTier?> {
        Binding(
            get: { glassTierOverride },
            set: { newValue in
                glassTierOverride = newValue
                GlassTierPreference.set(newValue)
            }
        )
    }

    // MARK: - Body (auth gate)

    var body: some View {
        ZStack {
            if case let .signedIn(userId, username, name) = authViewModel.authState {
                signedInShell(userId: userId, username: username, name: name)
                    // Set the user context once the signed-in user id is known (and again if it
                    // changes). Port of `LaunchedEffect(signedInState.userId) { setUserId(...) }`.
                    .task(id: userId) {
                        bookmarkViewModel.setUserId(userId)
                    }
            } else {
                // Not signed in → the login landing, themed the same way.
                LoginView(
                    state: authViewModel.authState,
                    tier: resolvedTier,
                    onLoginClick: {
                        authViewModel.clearLoginError()
                        authViewModel.onLoginClick { result in
                            switch result {
                            case .success:
                                authViewModel.reportLoginSuccess()
                            case .failure(let error):
                                authViewModel.reportLoginFailure(
                                    "Login connection failed: \(error.localizedDescription)"
                                )
                            }
                        }
                    },
                    errorMessage: authViewModel.loginError,
                    onDismissError: { authViewModel.clearLoginError() }
                )
            }
        }
        // Theme resolution: System/Light/Dark → darkTheme override (nil follows the system).
        .modifier(CurioThemeModifier(darkTheme: darkThemeOverride))
        // The full-screen reader is hosted as a cover above the whole shell, mirroring the Kotlin
        // `activeReaderBookmark?.let { ReaderViewScreen(...) }` overlay at the BookmarkApp root.
        .modifier(ReaderCover(bookmark: $activeReaderBookmark, tier: resolvedTier, darkTheme: isDark))
    }

    // MARK: - Signed-in shell

    @ViewBuilder
    private func signedInShell(userId: String, username: String?, name: String?) -> some View {
        ZStack(alignment: .leading) {
            // Aesthetic layered radial color effect for premium background depth — the Compose
            // `Brush.verticalGradient(background → inverseOnSurface@0.5)`.
            backgroundGradient
                .ignoresSafeArea()

            scaffold(userId: userId, username: username, name: name)
        }
        // The manual-add dialog is presented as a slide-up sheet (CONVENTIONS §8 dialogs). Port of
        // the Compose `if (showInputForm) ManualAddBookmarkDialog(...)`.
        .sheet(isPresented: $showInputForm) {
            ManualAddBookmarkDialog(
                tier: resolvedTier,
                onAddBookmark: { text in
                    bookmarkViewModel.addManualBookmark(text) { result in
                        if case let .success(newBookmark) = result {
                            bookmarkViewModel.runAiAnalysis(newBookmark)
                        }
                    }
                    showInputForm = false
                },
                onRequestPreview: { text, completion in
                    bookmarkViewModel.getInstantSummaryPreview(text: text) { preview in
                        completion(preview)
                    }
                }
            )
        }
        // Track keyboard visibility so the bottom bar hides while typing (the
        // `WindowInsets.isImeVisible` analogue). UIKit notifications are the portable signal.
        #if canImport(UIKit)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isKeyboardVisible = false
        }
        #endif
        .overlay(alignment: .bottom) {
            CurioToastOverlay(message: globalToast)
                .padding(.bottom, 96)
                .animation(CurioMotion.liquid, value: globalToast)
        }
        .onAppear {
            CurioNotifier.showMessage = { message in
                globalToast = message
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    if globalToast == message { globalToast = nil }
                }
            }
        }
        .onDisappear {
            if globalToast != nil { globalToast = nil }
            CurioNotifier.showMessage = nil
        }
    }

    /// The premium vertical background gradient (`background → inverseOnSurface@0.5`).
    private var backgroundGradient: some View {
        // Read the resolved scheme so the gradient tracks the active theme.
        ThemeColorsReader { colors in
            LinearGradient(
                colors: [colors.background, colors.inverseOnSurface.opacity(0.5)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    // MARK: - Scaffold (top/bottom bars + FAB + routed content)

    @ViewBuilder
    private func scaffold(userId: String, username: String?, name: String?) -> some View {
        GlassScaffold(
            topBar: { _ in
                // The bookmarks feed embeds its own merged search header (search + Settings gear),
                // so the separate title bar is skipped there to reclaim vertical space.
                if currentRoute != .bookmarks {
                    if currentRoute == .settingsMaintenance {
                        GlassTopBar(
                            title: currentRoute.title,
                            tier: resolvedTier,
                            navigationIcon: {
                                Button {
                                    currentRoute = .settings
                                } label: {
                                    Image(systemName: "chevron.backward")
                                        .curioSymbol(size: 18, weight: .semibold, relativeTo: .body)
                                        .minTouchTarget(44)
                                        .accessibilityLabel("Back to settings")
                                }
                                .buttonStyle(.curioPressBounce)
                                .tint(.primary)
                            }
                        )
                    } else if currentRoute == .settings {
                        GlassTopBar(
                            title: currentRoute.title,
                            tier: resolvedTier,
                            navigationIcon: {
                                Button {
                                    currentRoute = previousTab
                                } label: {
                                    Image(systemName: "chevron.backward")
                                        .curioSymbol(size: 18, weight: .semibold, relativeTo: .body)
                                        .minTouchTarget(44)
                                        .accessibilityLabel("Back")
                                }
                                .buttonStyle(.curioPressBounce)
                                .tint(.primary)
                                .accessibilityIdentifier("settings_back_button")
                            }
                        )
                    } else {
                        GlassTopBar(
                            title: currentRoute.title,
                            tier: resolvedTier,
                            actions: {
                                Button {
                                    openSettings()
                                } label: {
                                    Image(systemName: "gearshape.fill")
                                        .curioSymbol(size: 18, weight: .semibold, relativeTo: .body)
                                        .minTouchTarget(44)
                                        .accessibilityLabel("Open settings")
                                }
                                .buttonStyle(.curioPressBounce)
                                .tint(.primary)
                                .accessibilityIdentifier("topbar_settings_button")
                            }
                        )
                    }
                }
            },
            bottomBar: { _ in
                // Hide the bottom bar while the keyboard is up or while on Settings (including the
                // Advanced & Maintenance sub-screen), which are reached from the top-bar gear.
                if !isKeyboardVisible && !isSettingsRoute {
                    GlassBottomBar(
                        items: Self.navItems,
                        currentRoute: currentRoute.id,
                        tier: resolvedTier,
                        onNavigate: { route in
                            currentRoute = CurioDestination.fromId(route)
                        }
                    )
                }
            },
            floatingActionButton: { _ in
                if currentRoute == .bookmarks {
                    LiquidGlassFab(
                        onClick: { showInputForm = true },
                        tier: resolvedTier,
                        icon: {
                            Image(systemName: "plus")
                                .tint(.primary)
                                .accessibilityLabel("Add manual bookmark")
                                .accessibilityIdentifier("fab_add_bookmark")
                        }
                    )
                }
            },
            content: { _, _ in
                routedContent(userId: userId, username: username, name: name)
            }
        )
    }

    /// The routed screen for the current destination. Each screen receives the shared VM + tier.
    @ViewBuilder
    private func routedContent(userId: String, username: String?, name: String?) -> some View {
        switch currentRoute {
        case .bookmarks:
            BookmarkFeedView(
                viewModel: bookmarkViewModel,
                tier: resolvedTier,
                onBookmarkClick: { activeReaderBookmark = $0 },
                onNavigateToSettings: { openSettings() },
                loginSuccessMessage: authViewModel.loginSuccessMessage,
                onDismissLoginSuccess: { authViewModel.clearLoginSuccess() }
            )
        case .spaces:
            CurioSpacesView(
                viewModel: bookmarkViewModel,
                tier: resolvedTier,
                onOpenSpace: { space in
                    bookmarkViewModel.selectSpace(space.id)
                    currentRoute = .bookmarks
                }
            )
        case .insights:
            CurioInsightsView(
                viewModel: bookmarkViewModel,
                tier: resolvedTier,
                onNavigateToFeed: { currentRoute = .bookmarks },
                onNavigateToSettings: { openSettings() }
            )
        case .chat:
            CurioChatView(
                viewModel: bookmarkViewModel,
                tier: resolvedTier,
                onNavigateToBookmarks: { currentRoute = .bookmarks },
                onNavigateToSettings: { openSettings() }
            )
        case .settings:
            SettingsView(
                resolvedTier: resolvedTier,
                onLogout: { authViewModel.onLogout() },
                onOpenMaintenance: { currentRoute = .settingsMaintenance },
                viewModel: bookmarkViewModel,
                accountName: name,
                accountUsername: username,
                accountUserId: userId
            )
        case .settingsMaintenance:
            SettingsMaintenanceView(
                glassTierOverride: glassTierOverrideBinding,
                resolvedTier: resolvedTier,
                viewModel: bookmarkViewModel
            )
        }
    }

    /// True on Settings and its Advanced & Maintenance sub-screen, which hide the bottom bar and
    /// show a Back button instead of the Settings gear.
    private var isSettingsRoute: Bool {
        currentRoute == .settings || currentRoute == .settingsMaintenance
    }

    private func openSettings() {
        if !isSettingsRoute {
            previousTab = currentRoute
            currentRoute = .settings
        }
    }

    // MARK: - Keyboard visibility

    /// Tracks whether the software keyboard is showing (the `WindowInsets.isImeVisible` analogue),
    /// driving the bottom-bar hide-on-keyboard behaviour.
    @State private var isKeyboardVisible: Bool = false

    // MARK: - Bottom-nav items (Compose `navItems`)

    /// The four primary workspace tabs shown in the glass bottom bar.
    private static let navItems: [GlassNavigationItem] = [
        GlassNavigationItem(
            selectedIcon: "bookmark.fill",
            unselectedIcon: "bookmark",
            label: "Bookmarks",
            route: "bookmarks"
        ),
        GlassNavigationItem(
            selectedIcon: "square.grid.2x2.fill",
            unselectedIcon: "square.grid.2x2",
            label: "Spaces",
            route: "spaces"
        ),
        GlassNavigationItem(
            selectedIcon: "chart.bar.fill",
            unselectedIcon: "chart.bar",
            label: "Insights",
            route: "insights"
        ),
        GlassNavigationItem(
            selectedIcon: "brain.head.profile.fill",
            unselectedIcon: "brain.head.profile",
            label: "Curio AI",
            route: "chatbot"
        )
    ]
}

// MARK: - ThemeColorsReader

/// Tiny helper that reads the active `CurioColorScheme` from the environment and hands it to a
/// builder — used where a stored `let colors` would be awkward (e.g. building a background gradient
/// in a computed property). Equivalent to inlining `@Environment(\.curioColors)`.
private struct ThemeColorsReader<Content: View>: View {
    @Environment(\.curioColors) private var colors
    @ViewBuilder let content: (CurioColorScheme) -> Content
    var body: some View { content(colors) }
}

/// Full-screen reader on iOS. macOS presents the same reader as a sheet.
private struct ReaderCover: ViewModifier {
    @Binding var bookmark: Bookmark?
    let tier: GlassTier
    let darkTheme: Bool

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(item: $bookmark) { item in
            reader(item)
        }
        #else
        content.sheet(item: $bookmark) { item in
            reader(item)
        }
        #endif
    }

    private func reader(_ item: Bookmark) -> some View {
        ReaderView(
            bookmark: item,
            tier: tier,
            darkTheme: darkTheme,
            onClose: { bookmark = nil }
        )
    }
}
