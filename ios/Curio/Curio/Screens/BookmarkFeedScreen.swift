//
//  BookmarkFeedScreen.swift
//  Curio
//
//  Ports: app/src/main/java/com/example/ui/BookmarkFeedScreen.kt
//         (BookmarkFeedScreen, BulkActionTile).
//
//  DESIGN §10 (Screens): the primary feed. A compact two-row header (search pill with a 3-way AI
//  toggle + Settings gear; live count + Filter pill + sync/overflow controls), a modal filter sheet
//  (quick filters, Space chips, active tag, Clear all), a single priority status banner slot, the
//  bookmark list (or empty / no-match state), a floating bulk-operations action bar (multi-select,
//  two-step delete), and five sheets: filters, export, model download, assign-to-space, new-space.
//
//  CONVENTIONS mapping:
//  - §4 "@MainActor/@Observable": the Kotlin `collectAsStateWithLifecycle()` reads collapse to
//    plain `@Bindable` property reads off the injected `BookmarkViewModel`. The Compose
//    `remember { mutableStateOf(...) }` local UI flags become `@State`.
//  - §4 "Sealed UI states": `SyncUiState` / `AnalysisUiState` / `EmbeddingModelManager.ModelState`
//    are switched over exhaustively; EXACT user-facing strings are preserved verbatim (including
//    "X Rate Limited. Resume syncing in {n}s", "Synchronizing bookmarks feed from X.com...").
//  - §8 "Theme": colors via `@Environment(\.curioColors)`; glass via `glassSurface(tier:...)`;
//    press feedback via `.curioPressBounce`; non-hit-testing selection bounce via `.bounceScale`.
//  - §10 "stable id keys": the list iterates `bookmark.id`; the bulk selection is a `Set<String>`.
//  - The Compose `PullToRefreshBox` becomes SwiftUI `.refreshable`; the `DropdownMenu` overflow
//    becomes a SwiftUI `Menu`; the `LazyColumn` header items collapse into a single `ScrollView`
//    + `LazyVStack`. The merged search `TextField`'s AI toggle keeps the EXACT 3-way logic:
//    turning AI off is always allowed; turning it on requires the on-device model (else prompt).
//
//  The leaf widgets this screen composes (`CurioPostCard`, `CurioCardActions`, `QuickFilterPill`,
//  `CurioEmptyState`, `SlideUpCard`, `AssignToSpaceDialog`, `SpaceEditorDialog`,
//  `spaceIcon`, `CurioFormat.*`) live in the Components / Screens modules and are treated as the
//  documented API surface (DESIGN "Notes for implementers").
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - BookmarkFeedView

/// The flagship bookmarks feed. Direct port of `@Composable fun BookmarkFeedScreen(...)`.
struct BookmarkFeedView: View {
    /// Central library view model. Injected, owned upstream; `@Bindable` so its derived feed /
    /// sync / analysis state drives the view reactively.
    @Bindable var viewModel: BookmarkViewModel
    let tier: GlassTier
    let onBookmarkClick: (Bookmark) -> Void
    /// Opens the Settings screen (search-row gear + BYOK setup banner tap target). Port of `onNavigateToSettings`.
    var onNavigateToSettings: () -> Void = {}
    var loginSuccessMessage: String? = nil
    var onDismissLoginSuccess: () -> Void = {}

    @Environment(\.curioColors) private var colors
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - Local UI state (Compose `remember { mutableStateOf(...) }`)

    /// Multi-select set (bulk operations). Port of `var selectedIds by remember { … emptySet() }`.
    @State private var selectedIds: Set<String> = []
    @State private var showBulkSpaceDialog = false
    @State private var showBulkNewSpace = false
    @State private var isReorderMode = false
    @State private var showFilterSheet = false
    @State private var showExportDialog = false
    @State private var showModelDialog = false
    /// Two-step bulk-delete arming. Port of `var confirmingBulkDelete by remember { … false }`.
    @State private var confirmingBulkDelete = false
    /// Collapses the compact control row (count · Filter · Sync · overflow) while scrolling down;
    /// the search row stays pinned.
    @State private var isHeaderCollapsed = false

    /// Number of active scope filters (quick filter, Space, tag) — drives the Filter pill badge.
    private var activeFilterCount: Int {
        (quickFilter != .all ? 1 : 0) +
        (selectedSpaceId != nil ? 1 : 0) +
        (selectedTag != nil ? 1 : 0)
    }

    private struct FeedScrollMetrics: Equatable, Sendable {
        let offsetY: CGFloat
        let canCollapse: Bool
    }

    // MARK: - Derived reads (mirror the Kotlin `collectAsState` snapshots)

    private var bookmarks: [Bookmark] { viewModel.bookmarks }
    private var stats: CurioStats { viewModel.stats }
    private var spaces: [Space] { viewModel.spaces }
    private var searchQuery: String { viewModel.searchQuery }
    private var selectedTag: String? { viewModel.selectedTag }
    private var searchMode: SearchMode { viewModel.searchMode }
    private var quickFilter: QuickFilter { viewModel.quickFilter }
    private var selectedSpaceId: String? { viewModel.selectedSpaceId }
    private var forceLocalNano: Bool { viewModel.forceLocalNano }
    private var isSemanticLoading: Bool { viewModel.isSemanticLoading }
    private var embeddingModelState: EmbeddingModelManager.ModelState { viewModel.embeddingModelState }

    /// `spaces.firstOrNull { it.id == selectedSpaceId }`.
    private var activeSpace: Space? {
        guard let id = selectedSpaceId else { return nil }
        return spaces.first { $0.id == id }
    }

    /// `syncState is SyncUiState.Loading`.
    private var isSyncing: Bool {
        if case .loading = viewModel.syncState { return true }
        return false
    }

    // MARK: - Body

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                headerItem
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)

                // The Compose `PullToRefreshBox` → SwiftUI `.refreshable` on the scroll view.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        unifiedStatusBanner
                        listSection
                        // Clear LiquidGlassFab + GlassBottomBar cleanly.
                        Spacer().frame(height: 120)
                    }
                    .padding(.horizontal, 16)
                }
                .onScrollGeometryChange(for: FeedScrollMetrics.self) { geometry in
                    FeedScrollMetrics(
                        offsetY: max(0, geometry.contentOffset.y + geometry.contentInsets.top),
                        canCollapse: geometry.contentSize.height > geometry.containerSize.height + 160
                    )
                } action: { oldMetrics, newMetrics in
                    let delta = newMetrics.offsetY - oldMetrics.offsetY
                    if newMetrics.offsetY <= 4 {
                        if isHeaderCollapsed { isHeaderCollapsed = false }
                    } else if newMetrics.canCollapse && delta > 8 && newMetrics.offsetY > 32 {
                        if !isHeaderCollapsed { isHeaderCollapsed = true }
                    } else if delta < -12 {
                        if isHeaderCollapsed { isHeaderCollapsed = false }
                    }
                }
                .refreshable {
                    viewModel.syncBookmarks(fetchNextPage: false)
                }
            }

            // Floating bulk operations action bar (overlaid at the bottom).
            if !selectedIds.isEmpty {
                bulkActionBar
                    .padding(.bottom, 24)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task {
            for await message in viewModel.curationError {
                CurioNotifier.notify(message)
            }
        }
        .task(id: loginSuccessMessage) {
            guard let msg = loginSuccessMessage, !msg.isEmpty else { return }
            try? await Task.sleep(for: .seconds(5))
            if loginSuccessMessage == msg {
                onDismissLoginSuccess()
            }
        }
        .task(id: viewModel.syncState) {
            if case .success = viewModel.syncState {
                try? await Task.sleep(for: .seconds(5))
                if case .success = viewModel.syncState {
                    viewModel.dismissSyncBanner()
                }
            }
        }
        .onChange(of: bookmarks.isEmpty) { _, isEmpty in
            if isEmpty && isHeaderCollapsed { isHeaderCollapsed = false }
        }
        .animation(CurioMotion.resolved(CurioMotion.liquid, reduceMotion: reduceMotion), value: selectedIds.isEmpty)
        .animation(CurioMotion.resolved(CurioMotion.gentle, reduceMotion: reduceMotion), value: isHeaderCollapsed)
        // Reset the delete-confirm arming whenever the selection changes underneath it.
        // Port of `LaunchedEffect(selectedIds) { confirmingBulkDelete = false }`.
        .onChange(of: selectedIds) { _, _ in
            confirmingBulkDelete = false
        }
        .sheet(isPresented: $showFilterSheet) {
            filterSheet
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showExportDialog) { exportDialog }
        .sheet(isPresented: $showModelDialog) { modelDialog }
        .sheet(isPresented: $showBulkSpaceDialog) { bulkSpaceDialog }
        .sheet(isPresented: $showBulkNewSpace) { bulkNewSpaceDialog }
        .sheet(item: Binding(
            get: { viewModel.reminderNotificationPrompt },
            set: { newValue in
                if newValue == nil {
                    if viewModel.reminderNotificationPrompt == .rationale {
                        viewModel.dismissReminderNotificationRationale()
                    } else {
                        viewModel.dismissReminderNotificationPrompt()
                    }
                }
            }
        )) { prompt in
            ReminderNotificationPromptSheet(
                prompt: prompt,
                tier: tier,
                onAllow: { viewModel.confirmReminderNotificationRationale() },
                onNotNow: { viewModel.dismissReminderNotificationRationale() },
                onDismiss: { viewModel.dismissReminderNotificationPrompt() }
            )
        }
    }

    // ========================================================================
    // 0. COMPACT TWO-ROW HEADER — search row (pinned) + single control row (collapses on scroll)
    // ========================================================================

    private var headerItem: some View {
        VStack(alignment: .leading, spacing: 10) {
            searchRow          // Row 1 (always visible)
            if !isHeaderCollapsed {
                statControlStrip   // Row 2
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        // `Modifier.statusBarsPadding().padding(top = 6.dp)` — the status-bar inset is provided by
        // the scroll view's safe area; the explicit top padding is carried.
        .padding(.top, 6)
    }

    // ── Row 1: merged search pill (with AI toggle) · Settings gear ──

    private var searchRow: some View {
        HStack(spacing: 8) {
            // Merged search pill (search field + clear + AI toggle).
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                    .foregroundStyle(colors.onSurface.opacity(0.5))
                    .accessibilityHidden(true)

                TextField(
                    "",
                    text: Binding(
                        get: { searchQuery },
                        set: { viewModel.updateSearchQuery($0) }
                    )
                )
                .curioText(CurioFont.bodyMedium.with(tracking: 0))
                .foregroundStyle(colors.onSurface)
                .submitLabel(.search)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled(true)
                .overlay(alignment: .leading) {
                    if searchQuery.isEmpty {
                        Text("Search your index…")
                            .curioText(CurioFont.bodyMedium.with(tracking: 0))
                            .foregroundStyle(colors.onSurface.opacity(0.6))
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("search_field_input")

                if !searchQuery.isEmpty {
                    Button {
                        viewModel.updateSearchQuery("")
                    } label: {
                        Image(systemName: "xmark")
                            .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                            .foregroundStyle(colors.onSurface.opacity(0.5))
                            .frame(width: 18, height: 18)
                            .minTouchTarget(44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear raw query")
                }

                aiToggle
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .frame(maxWidth: .infinity)
            .glassSurface(tier: tier, shape: RoundedRectangle(cornerRadius: 26, style: .continuous))

            // Settings gear button (one-tap access to Settings).
            Button {
                onNavigateToSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                    .foregroundStyle(colors.onSurface)
                    .frame(width: 44, height: 44)
                    .glassSurface(tier: tier, shape: Circle())
            }
            .buttonStyle(.curioPressBounce)
            .accessibilityLabel("Open settings")
            .accessibilityIdentifier("feed_settings_button")
        }
        .frame(maxWidth: .infinity)
    }

    /// The 3-way AI search toggle. Tapping it: turning AI OFF is always allowed; turning it ON
    /// needs the on-device model (else the model-download dialog is prompted).
    private var aiToggle: some View {
        let isSemantic = searchMode == .semantic
        return Button {
            // when { semantic -> KEYWORD; ready -> SEMANTIC; else -> prompt }.
            if isSemantic {
                viewModel.setSearchMode(.keyword)
            } else if case .ready = embeddingModelState {
                viewModel.setSearchMode(.semantic)
            } else {
                showModelDialog = true
            }
        } label: {
            Group {
                if isSemanticLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(isSemantic ? colors.onPrimary : colors.primary)
                        .frame(width: 13, height: 13)
                } else {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles")
                            .curioSymbol(size: 12, weight: .semibold, relativeTo: .caption)
                            .foregroundStyle(isSemantic ? colors.onPrimary : colors.onSurface.opacity(0.6))
                        Text("AI")
                            .curioText(CurioFont.captionBlack)
                            .foregroundStyle(isSemantic ? colors.onPrimary : colors.onSurface.opacity(0.6))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                if isSemantic {
                    curioAccentBrush(primary: colors.primary, tertiary: colors.tertiary)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    colors.onSurface.opacity(0.08)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
        }
        .buttonStyle(.plain)
        .bounceScale(active: isSemantic)
        .accessibilityLabel(isSemantic ? "Disable AI semantic search" : "Enable AI semantic search")
    }

    // ── Row 2: single compact action row (count · Filter pill · Sync · overflow) ──

    private var statControlStrip: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(bookmarks.count)")
                    .curioText(CurioFont.titleMedium.with(size: 17, tracking: 0))
                    .foregroundStyle(colors.onSurface)
                Text(bookmarks.count == 1 ? "bookmark" : "bookmarks")
                    .curioText(CurioFont.bodySmallBold.with(weight: .semibold))
                    .foregroundStyle(colors.onSurface.opacity(0.6))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                filterPill
                syncPill
                overflowMenu
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .glassSurface(tier: tier, shape: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// Compact Filter pill with active-filter count badge — opens the modal filter sheet.
    private var filterPill: some View {
        let hasActive = activeFilterCount > 0
        return Button {
            showFilterSheet = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease")
                    .curioSymbol(size: 13, weight: .semibold, relativeTo: .footnote)
                    .foregroundStyle(hasActive ? colors.primary : colors.onSurface.opacity(0.75))
                Text("Filter")
                    .curioText(CurioFont.bodySmallBold)
                    .foregroundStyle(hasActive ? colors.primary : colors.onSurface.opacity(0.8))
                if hasActive {
                    Text("\(activeFilterCount)")
                        .curioText(CurioFont.microBlack)
                        .foregroundStyle(colors.onPrimary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(colors.primary, in: Capsule())
                        .accessibilityIdentifier("active_filter_badge")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                hasActive ? colors.primary.opacity(0.16) : colors.onSurface.opacity(0.06),
                in: Capsule()
            )
            .overlay {
                if hasActive {
                    Capsule().stroke(colors.primary.opacity(0.45), lineWidth: 1)
                }
            }
        }
        .buttonStyle(.curioPressBounce)
        .accessibilityLabel(hasActive ? "Filter, \(activeFilterCount) active" : "Filter")
        .accessibilityIdentifier("feed_filter_button")
    }

    /// Primary "Sync" labeled pill.
    private var syncPill: some View {
        Button {
            if !isSyncing { viewModel.syncBookmarks(fetchNextPage: false) }
        } label: {
            HStack(spacing: 6) {
                if isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(colors.primary)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .curioSymbol(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(colors.primary)
                }
                Text(isSyncing ? "Syncing…" : "Sync")
                    .curioText(CurioFont.bodySmall.with(weight: .black))
                    .foregroundStyle(colors.primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(colors.primary.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.curioPressBounce)
        .accessibilityIdentifier("sync_button")
    }

    /// The overflow `Menu` — load older, AI engine switch, reorder. Port of the Compose
    /// `DropdownMenu` opened from the `MoreVert` icon button.
    private var overflowMenu: some View {
        Menu {
            Button {
                viewModel.syncBookmarks(fetchNextPage: true)
            } label: {
                Label("Load older bookmarks", systemImage: "arrow.triangle.2.circlepath.icloud")
            }
            // The engine switch is meaningless without a cloud key (BYOK) — hidden until one is
            // configured, mirroring the Android `if (xaiKeyConfigured)` gate.
            if viewModel.xaiKeyConfigured {
                Button {
                    viewModel.setForceLocalNano(!forceLocalNano)
                } label: {
                    Label(
                        forceLocalNano ? "AI engine: On-device" : "AI engine: Cloud",
                        systemImage: forceLocalNano ? "brain.head.profile" : "sparkles"
                    )
                }
            }
            Button {
                isReorderMode.toggle()
            } label: {
                Label(
                    isReorderMode ? "Done reordering" : "Reorder bookmarks",
                    systemImage: isReorderMode ? "checkmark" : "arrow.up.arrow.down"
                )
            }
        } label: {
            Image(systemName: "ellipsis")
                .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                .foregroundStyle(colors.onSurface.opacity(0.7))
                .frame(width: 38, height: 38)
                .background(colors.onSurface.opacity(0.06), in: Circle())
        }
        .accessibilityLabel("More actions")
    }

    // ========================================================================
    // MODAL FILTER SHEET — Quick filters · Spaces · Active tag · Clear all
    // ========================================================================

    private var filterSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Header: title · Clear all · Done
                HStack {
                    Text("Filters")
                        .curioText(CurioFont.titleLarge.with(size: 20, tracking: 0))
                        .foregroundStyle(colors.onSurface)
                    Spacer(minLength: 0)
                    HStack(spacing: 8) {
                        if activeFilterCount > 0 || !searchQuery.isBlank {
                            Button {
                                viewModel.clearAllFilters()
                            } label: {
                                Text("Clear all")
                                    .curioText(CurioFont.footnoteBold.with(weight: .bold))
                                    .foregroundStyle(colors.error)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(colors.error.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.curioPressBounce)
                            .accessibilityIdentifier("filter_sheet_clear_all")
                        }
                        Button {
                            showFilterSheet = false
                        } label: {
                            Text("Done")
                                .curioText(CurioFont.footnoteBold.with(weight: .bold))
                                .foregroundStyle(colors.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(colors.primary.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.curioPressBounce)
                        .accessibilityIdentifier("filter_sheet_done")
                    }
                }

                // Quick filters (All · Favorites · Read later)
                VStack(alignment: .leading, spacing: 10) {
                    Text("QUICK FILTERS")
                        .curioText(CurioFont.labelSmall)
                        .foregroundStyle(colors.onSurface.opacity(0.55))

                    FlowLayout(spacing: 8) {
                        QuickFilterPill(
                            label: "All",
                            systemImage: "bookmark.fill",
                            count: stats.totalCount > 0 ? stats.totalCount : nil,
                            active: quickFilter == .all,
                            color: colors.primary
                        ) { viewModel.setQuickFilter(.all) }

                        QuickFilterPill(
                            label: "Favorites",
                            systemImage: "heart.fill",
                            count: stats.favoriteCount,
                            active: quickFilter == .favorites,
                            color: CurioColors.favorite(isDark: colors.isDark)
                        ) { viewModel.setQuickFilter(.favorites) }

                        // The Kotlin `READ_LATER` pill maps to the Swift enum's `.saved`.
                        QuickFilterPill(
                            label: "Read later",
                            systemImage: "clock.fill",
                            count: stats.readLaterCount,
                            active: quickFilter == .saved,
                            color: colors.secondary
                        ) { viewModel.setQuickFilter(.saved) }
                    }
                }

                // Spaces
                if !spaces.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("SPACES")
                            .curioText(CurioFont.labelSmall)
                            .foregroundStyle(colors.onSurface.opacity(0.55))

                        FlowLayout(spacing: 8) {
                            let allActive = selectedSpaceId == nil
                            Button {
                                viewModel.selectSpace(nil)
                            } label: {
                                Text("ALL SPACES")
                                    .curioText(CurioFont.captionBold)
                                    .foregroundStyle(allActive ? colors.primary : colors.onSurface.opacity(0.7))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(
                                        (allActive ? colors.primary.opacity(0.2) : colors.onSurface.opacity(0.06)),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(allActive ? colors.primary : .clear, lineWidth: 1)
                                    }
                            }
                            .buttonStyle(.plain)
                            .bounceScale(active: allActive)

                            ForEach(spaces) { space in
                                spaceChip(space)
                            }
                        }

                        if let desc = activeSpace?.description, !desc.isBlank {
                            Text(desc)
                                .curioText(CurioFont.caption)
                                .foregroundStyle(colors.onSurface.opacity(0.6))
                        }
                    }
                }

                // Active tag chip with clear action
                if let tag = selectedTag {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("ACTIVE TAG")
                            .curioText(CurioFont.labelSmall)
                            .foregroundStyle(colors.onSurface.opacity(0.55))

                        Button {
                            viewModel.selectTag(nil)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "tag.fill")
                                    .curioSymbol(size: 12, weight: .semibold, relativeTo: .caption)
                                Text("#\(tag)")
                                    .curioText(CurioFont.bodySmallBold)
                                Image(systemName: "xmark")
                                    .curioSymbol(size: 11, weight: .bold, relativeTo: .caption2)
                            }
                            .foregroundStyle(colors.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(colors.primary.opacity(0.14), in: Capsule())
                            .overlay {
                                Capsule().stroke(colors.primary.opacity(0.4), lineWidth: 1)
                            }
                        }
                        .buttonStyle(.curioPressBounce)
                        .accessibilityLabel("Clear tag filter \(tag)")
                        .accessibilityIdentifier("filter_sheet_clear_tag")
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(colors.surface.ignoresSafeArea())
        .accessibilityIdentifier("feed_filter_sheet")
    }

    private func spaceChip(_ space: Space) -> some View {
        let active = selectedSpaceId == space.id
        let chipColor = Color(packedARGB: space.color)
        return Button {
            viewModel.selectSpace(active ? nil : space.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: spaceIcon(space.icon))
                    .curioSymbol(size: 13, weight: .semibold, relativeTo: .footnote)
                    .foregroundStyle(chipColor)
                Text(space.name)
                    .curioText(CurioFont.captionBold)
                    .foregroundStyle(active ? chipColor : colors.onSurface.opacity(0.8))
                if space.count > 0 {
                    Text("\(space.count)")
                        .curioText(CurioFont.microBlack)
                        .foregroundStyle((active ? chipColor : colors.onSurface).opacity(0.5))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                (active ? chipColor.opacity(0.2) : colors.onSurface.opacity(0.06)),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(active ? chipColor : .clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .bounceScale(active: active)
    }

    // ========================================================================
    // CONSOLIDATED STATUS SLOT — at most one banner renders above listSection
    // Priority: syncError > analysisError > rateLimited > syncLoading >
    //           syncSuccess > loginSuccess > byokSetup
    // ========================================================================

    private enum FeedStatusSlot {
        case syncError
        case analysisError
        case rateLimited
        case syncLoading
        case syncSuccess
        case loginSuccess
        case byokSetup
    }

    private var hasGlobalAnalysisError: Bool {
        if case let .error(_, bookmarkId) = viewModel.analysisState {
            return bookmarkId == nil || !bookmarks.contains(where: { $0.id == bookmarkId })
        }
        return false
    }

    private var activeStatusSlot: FeedStatusSlot? {
        if case .error = viewModel.syncState { return .syncError }
        if hasGlobalAnalysisError { return .analysisError }
        if case .rateLimited = viewModel.syncState { return .rateLimited }
        if case .loading = viewModel.syncState { return .syncLoading }
        if case .success = viewModel.syncState { return .syncSuccess }
        if let msg = loginSuccessMessage, !msg.isEmpty { return .loginSuccess }
        if !viewModel.xaiKeyConfigured { return .byokSetup }
        return nil
    }

    @ViewBuilder
    private var unifiedStatusBanner: some View {
        switch activeStatusSlot {
        case .syncError, .rateLimited, .syncLoading, .syncSuccess:
            syncStatusBanner
        case .analysisError:
            analysisErrorBanner
        case .loginSuccess:
            loginSuccessBanner
        case .byokSetup:
            byokSetupBanner
        case nil:
            EmptyView()
        }
    }

    // ========================================================================
    // 0b. BYOK SETUP NOTICE — compact single-line prompt until an xAI key is saved
    // ========================================================================

    @ViewBuilder
    private var byokSetupBanner: some View {
        if !viewModel.xaiKeyConfigured {
            HStack(alignment: .center, spacing: 8) {
                Button(action: onNavigateToSettings) {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "gearshape.fill")
                            .curioSymbol(size: 14, weight: .semibold, relativeTo: .footnote)
                            .foregroundStyle(colors.tertiary)
                            .accessibilityHidden(true)
                        Text("Add xAI API key for AI features")
                            .curioText(CurioFont.bodySmallBold.with(weight: .semibold))
                            .foregroundStyle(colors.onSurface)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text("Set up")
                            .curioText(CurioFont.captionBold)
                            .foregroundStyle(colors.primary)
                        Image(systemName: "chevron.right")
                            .curioSymbol(size: 11, weight: .bold, relativeTo: .caption2)
                            .foregroundStyle(colors.primary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.curioPressBounce)
                .accessibilityLabel("Open Settings to add xAI API key")
                .accessibilityIdentifier("byok_open_settings_button")

                if let consoleUrl = URL(string: "https://console.x.ai") {
                    Link(destination: consoleUrl) {
                        Image(systemName: "arrow.up.forward.square")
                            .curioSymbol(size: 14, weight: .semibold, relativeTo: .footnote)
                            .foregroundStyle(colors.primary)
                            .minTouchTarget(44)
                    }
                    .accessibilityLabel("Get an API key at console.x.ai")
                    .accessibilityIdentifier("byok_console_link")
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassSurface(tier: tier, tint: colors.tertiaryContainer.opacity(0.35))
            .accessibilityIdentifier("byok_setup_banner")
        }
    }

    // ========================================================================
    // 0.5 LOGIN SUCCESS BANNER
    // ========================================================================

    @ViewBuilder
    private var loginSuccessBanner: some View {
        if let loginSuccessMessage, !loginSuccessMessage.isEmpty {
            CurioStatusBanner(
                tier: tier,
                announcement: loginSuccessMessage,
                tint: colors.primaryContainer.opacity(0.25),
                verticalPadding: 4
            ) {
                Image(systemName: "checkmark.circle.fill")
                    .curioSymbol(size: 18, relativeTo: .headline)
                    .foregroundStyle(colors.primary)
                    .accessibilityHidden(true)
                Text(loginSuccessMessage)
                    .curioText(CurioFont.bodySmallBold)
                    .foregroundStyle(colors.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: onDismissLoginSuccess) {
                    Image(systemName: "xmark")
                        .curioSymbol(size: 14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(colors.onSurface.opacity(0.6))
                        .minTouchTarget(44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
    }

    // ========================================================================
    // 1. SYNC STATUS BANNER
    // ========================================================================

    @ViewBuilder
    private var syncStatusBanner: some View {
        switch viewModel.syncState {
        case let .loading(message):
            let statusText = message ?? "Synchronizing bookmarks feed from X.com..."
            CurioStatusBanner(
                tier: tier,
                announcement: statusText,
                tint: colors.primaryContainer.opacity(0.2),
                spacing: 10
            ) {
                ProgressView().controlSize(.small)
                Text(statusText)
                    .curioText(CurioFont.titleSmall)
                    .foregroundStyle(colors.onSurface)
            }

        case let .success(message):
            CurioStatusBanner(
                tier: tier,
                announcement: message,
                tint: colors.primaryContainer.opacity(0.2),
                verticalPadding: 4
            ) {
                Image(systemName: "checkmark.circle.fill")
                    .curioSymbol(size: 16, relativeTo: .body)
                    .foregroundStyle(colors.primary)
                    .accessibilityHidden(true)
                Text(message)
                    .curioText(CurioFont.bodySmallBold)
                    .foregroundStyle(colors.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    viewModel.dismissSyncBanner()
                } label: {
                    Image(systemName: "xmark")
                        .curioSymbol(size: 14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(colors.onSurface.opacity(0.6))
                        .minTouchTarget(44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }

        case let .rateLimited(secondsLeft):
            let rateLimitText = "X Rate Limited. Resume syncing in \(secondsLeft)s"
            CurioStatusBanner(
                tier: tier,
                announcement: rateLimitText,
                tint: colors.errorContainer.opacity(0.25),
                spacing: 10,
                announcementThrottleKey: "sync_rate_limited",
                announcementMinInterval: 15
            ) {
                Image(systemName: "timer")
                    .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                    .foregroundStyle(colors.error)
                    .accessibilityLabel("Rate limited lockout")
                Text(rateLimitText)
                    .curioText(CurioFont.titleSmall.with(weight: .black))
                    .foregroundStyle(colors.error)
            }

        case let .error(message):
            CurioStatusBanner(
                tier: tier,
                announcement: message,
                tint: colors.errorContainer.opacity(0.15),
                verticalPadding: 4
            ) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .curioSymbol(size: 16, relativeTo: .body)
                    .foregroundStyle(colors.error)
                    .accessibilityHidden(true)
                Text(message)
                    .curioText(CurioFont.bodySmallBold)
                    .foregroundStyle(colors.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    viewModel.syncBookmarks(fetchNextPage: false)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .curioSymbol(size: 16, weight: .semibold, relativeTo: .body)
                        .foregroundStyle(colors.primary)
                        .minTouchTarget(44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry sync")
                Button {
                    viewModel.dismissSyncBanner()
                } label: {
                    Image(systemName: "xmark")
                        .curioSymbol(size: 14, weight: .semibold, relativeTo: .subheadline)
                        .foregroundStyle(colors.onSurface.opacity(0.6))
                        .minTouchTarget(44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var analysisErrorBanner: some View {
        if case let .error(message, _) = viewModel.analysisState {
            if hasGlobalAnalysisError {
                let errorText = "AI analysis failed: \(message)"
                CurioStatusBanner(
                    tier: tier,
                    announcement: errorText,
                    tint: colors.errorContainer.opacity(0.15),
                    verticalPadding: 4
                ) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .curioSymbol(size: 16, relativeTo: .body)
                        .foregroundStyle(colors.error)
                        .accessibilityHidden(true)
                    Text(errorText)
                        .curioText(CurioFont.bodySmallBold)
                        .foregroundStyle(colors.error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        viewModel.clearAnalysisError()
                    } label: {
                        Image(systemName: "xmark")
                            .curioSymbol(size: 14, weight: .semibold, relativeTo: .subheadline)
                            .foregroundStyle(colors.onSurface.opacity(0.6))
                            .minTouchTarget(44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
            }
        }
    }

    // ========================================================================
    // 4. BOOKMARK ENTRY ROW LIST
    // ========================================================================

    @ViewBuilder
    private var listSection: some View {
        if bookmarks.isEmpty {
            emptyOrNoMatch
        } else {
            ForEach(bookmarks) { item in
                bookmarkRow(item)
            }
        }
    }

    /// Distinct "no matches" state vs the genuine "empty library" state — the latter's sync CTA
    /// would be the wrong action when a filter merely matched nothing.
    @ViewBuilder
    private var emptyOrNoMatch: some View {
        let isFiltering = !searchQuery.isBlank || selectedTag != nil ||
            quickFilter != .all || selectedSpaceId != nil
        if isFiltering && stats.totalCount > 0 {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .curioSymbol(size: 40, relativeTo: .largeTitle)
                    .foregroundStyle(colors.onSurface.opacity(0.5))
                Text("No matches")
                    .curioText(CurioFont.bodyLarge.with(weight: .bold, tracking: 0))
                    .foregroundStyle(colors.onSurface)
                Text("Nothing in your index matches the current search and filters.")
                    .curioText(CurioFont.titleSmall.with(weight: .regular))
                    .foregroundStyle(colors.onSurface.opacity(0.65))
                    .multilineTextAlignment(.center)
                Button {
                    viewModel.clearAllFilters()
                } label: {
                    Text("Clear filters")
                        .curioText(CurioFont.titleSmall.with(weight: .semibold))
                        .foregroundStyle(colors.primary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(colors.primary.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.curioPressBounce)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 48)
        } else {
            CurioEmptyState(
                tier: tier,
                onActionClick: { viewModel.syncBookmarks(fetchNextPage: false) }
            )
        }
    }

    private func bookmarkRow(_ item: Bookmark) -> some View {
        // `(analysisState as? AnalysisUiState.Processing)?.bookmarkId == item.id`.
        let isProcessing: Bool = {
            if case let .processing(id) = viewModel.analysisState { return id == item.id }
            return false
        }()
        let isAnalysisError: Bool = {
            if case let .error(_, bookmarkId) = viewModel.analysisState { return bookmarkId == item.id }
            return false
        }()
        let analysisErrorMessage: String? = {
            if case let .error(message, bookmarkId) = viewModel.analysisState, bookmarkId == item.id { return message }
            return nil
        }()

        // Per-card actions
        // `CurioCardActions`). Swift closures capture `item` by value, so each row gets a fresh
        // action object reflecting the current field values (no stale `isFavorite` capture).
        let cardActions = CurioCardActions(
            onProcessOcr: { data in viewModel.processOcrForBookmark(bookmarkId: item.id, imageData: data) },
            onGenerateImagen: { viewModel.generateImagenImage(bookmarkId: item.id) },
            onSelectTag: { viewModel.selectTag($0) },
            onSelectSpace: { viewModel.selectSpace($0) },
            onAcceptCategory: { viewModel.acceptCategorySuggestion(item) },
            onToggleFavorite: { viewModel.toggleFavorite(item) },
            onToggleSavedForLater: { viewModel.toggleSavedForLater(item) },
            onUpdateNotes: { viewModel.updateNotes(bookmarkId: item.id, notes: $0) },
            onAssignToSpace: { viewModel.assignBookmarksToSpace(ids: [item.id], spaceId: $0) },
            onCreateSpaceAndAssign: { name, color, icon, description, rules, isPinned in
                viewModel.createSpaceAndAssign(
                    name: name, color: color, icon: icon, ids: [item.id],
                    description: description, rules: rules, isPinned: isPinned
                )
            },
            onRunAiAnalysis: { viewModel.runAiAnalysis(item) },
            onRunDeepAnalysis: { viewModel.runDeepAnalysis(item) },
            onResolveSource: { viewModel.resolveSource(item) },
            exportBibtex: { viewModel.exportSingleBibtex(item) },
            onDelete: { viewModel.deleteBookmarks(ids: [item.id]) },
            onRemindInChronosFlow: { choice in viewModel.remindToReadLaterInChronosFlow(item, choice: choice) },
            onCaptureToChronosFlow: { viewModel.captureToChronosFlowInbox(item) },
            onCreateChronosFlowTask: { viewModel.createChronosFlowTask(item) }
        )

        return CurioPostCard(
            bookmark: item,
            actions: cardActions,
            spaces: spaces,
            isProcessing: isProcessing,
            isAnalysisError: isAnalysisError,
            analysisErrorMessage: analysisErrorMessage,
            isImagenGenerated: viewModel.imagenGeneratedIds.contains(item.id),
            imagenUrl: viewModel.imagenUrls[item.id],
            tier: tier,
            isSelected: selectedIds.contains(item.id),
            onToggleSelect: {
                if selectedIds.contains(item.id) {
                    selectedIds.remove(item.id)
                } else {
                    selectedIds.insert(item.id)
                }
            },
            inSelectionMode: !selectedIds.isEmpty,
            isReorderMode: isReorderMode,
            onMoveUp: { viewModel.moveBookmarkUp(item) },
            onMoveDown: { viewModel.moveBookmarkDown(item) },
            onBookmarkClick: { onBookmarkClick(item) },
            chronosFlowInstalled: viewModel.isChronosFlowInstalled(),
            suggestedSpace: viewModel.spaceSuggestions[item.id].flatMap { s in
                spaces.first(where: { $0.id == s.spaceId })
            }
        )
    }

    // ========================================================================
    // Floating bulk operations action bar
    // ========================================================================

    /// `allIds` = every visible bookmark id; `allSelected` = the selection covers all of them.
    private var allIds: Set<String> { Set(bookmarks.map { $0.id }) }
    private var allSelected: Bool { !allIds.isEmpty && allIds.isSubset(of: selectedIds) }

    private var bulkActionBar: some View {
        VStack(spacing: 12) {
            bulkHeader
            if confirmingBulkDelete {
                bulkDeleteConfirm
            } else {
                bulkActionTiles
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .glassSurface(
            tier: tier,
            shape: RoundedRectangle(cornerRadius: 28, style: .continuous),
            tint: colors.surface.opacity(0.94),
            borderColor: colors.primary.opacity(0.35)
        )
        .animation(CurioMotion.liquid, value: confirmingBulkDelete)
        .accessibilityIdentifier("bulk_actions_panel")
    }

    // ── HEADER: count badge · label · select-all · close ──

    private var bulkHeader: some View {
        HStack(spacing: 11) {
            ZStack {
                Circle().fill(colors.primary)
                Text("\(selectedIds.count)")
                    .curioText(CurioFont.titleSmall.with(weight: .black))
                    .foregroundStyle(colors.onPrimary)
            }
            .frame(width: 36, height: 36)
            .bounceScale(active: true)

            VStack(alignment: .leading, spacing: 0) {
                Text(selectedIds.count == 1 ? "1 selected" : "\(selectedIds.count) selected")
                    .curioText(CurioFont.bodyLarge.with(weight: .black, tracking: 0))
                    .foregroundStyle(colors.onSurface)
                Text("Bulk index operations")
                    .curioText(CurioFont.caption)
                    .foregroundStyle(colors.onSurface.opacity(0.5))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Select-all / clear-all quick toggle.
            Button {
                selectedIds = allSelected ? [] : allIds
            } label: {
                Text(allSelected ? "CLEAR" : "ALL")
                    .curioText(CurioFont.bodySmall.with(weight: .black, tracking: 0.5))
                    .foregroundStyle(colors.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(colors.primary.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.curioPressBounce)
            .accessibilityIdentifier("bulk_select_all_button")

            Button {
                selectedIds = []
            } label: {
                Image(systemName: "xmark")
                    .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                    .foregroundStyle(colors.onSurface.opacity(0.7))
                    .frame(width: 36, height: 36)
                    .background(colors.onSurface.opacity(0.06), in: Circle())
            }
            .buttonStyle(.curioPressBounce)
            .accessibilityLabel("Cancel bulk operation")
            .accessibilityIdentifier("bulk_cancel_button")
        }
        .frame(maxWidth: .infinity)
    }

    // ── ACTIONS ──

    private var bulkActionTiles: some View {
        HStack(spacing: 10) {
            BulkActionTile(
                label: "Space",
                systemImage: "square.grid.2x2.fill",
                tint: colors.tertiary,
                onClick: { showBulkSpaceDialog = true }
            )
            .accessibilityIdentifier("bulk_space_button")

            BulkActionTile(
                label: "Export",
                systemImage: "square.and.arrow.up",
                tint: colors.secondary,
                onClick: { showExportDialog = true }
            )
            .accessibilityIdentifier("bulk_export_button")

            BulkActionTile(
                label: "Delete",
                systemImage: "trash",
                tint: colors.error,
                onClick: { confirmingBulkDelete = true }
            )
            .accessibilityIdentifier("bulk_delete_button")
        }
        .frame(maxWidth: .infinity)
    }

    private var bulkDeleteConfirm: some View {
        HStack(spacing: 8) {
            Image(systemName: "trash")
                .curioSymbol(size: 18, weight: .semibold, relativeTo: .headline)
                .foregroundStyle(colors.error)
            Text("Delete \(selectedIds.count)?")
                .curioText(CurioFont.titleSmall)
                .foregroundStyle(colors.onSurface)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                confirmingBulkDelete = false
            } label: {
                Text("CANCEL")
                    .curioText(CurioFont.titleSmall.with(weight: .black))
                    .foregroundStyle(colors.onSurface.opacity(0.6))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.curioPressBounce)
            Button {
                viewModel.deleteBookmarks(ids: Array(selectedIds))
                selectedIds = []
            } label: {
                Text("DELETE")
                    .curioText(CurioFont.titleSmall.with(weight: .black))
                    .foregroundStyle(colors.error)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(colors.error.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.curioPressBounce)
            .accessibilityIdentifier("bulk_delete_confirm_button")
        }
        .padding(.init(top: 8, leading: 14, bottom: 8, trailing: 8))
        .frame(maxWidth: .infinity)
        .background(colors.error.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(colors.error.opacity(0.30), lineWidth: 1)
        }
    }

    // ========================================================================
    // Sheets — export / model / assign-space / new-space
    // ========================================================================

    /// EXPORT ARCHIVE sheet. Each format copies to the clipboard, shares, clears the selection, and
    /// dismisses. Mirrors the Compose `SlideUpCard` + the JSON/CSV/BibTeX/RIS/CSL/Markdown buttons.
    private var exportDialog: some View {
        let selectedBookmarks = bookmarks.filter { selectedIds.contains($0.id) }
        return SlideUpCard(
            tier: tier,
            spacing: 16,
            horizontalAlignment: .center
        ) {
            ExportArchiveContent(
                selectedCount: selectedIds.count,
                selectedBookmarks: selectedBookmarks,
                viewModel: viewModel,
                onCompleted: { selectedIds = [] }
            )
        }
    }

    /// AI SEMANTIC SEARCH model-download sheet. Drops into AI search + dismisses when the model
    /// finishes downloading.
    private var modelDialog: some View {
        SlideUpCard(
            tier: tier,
            spacing: 16,
            horizontalAlignment: .center
        ) {
            ModelDownloadContent(
                tier: tier,
                modelState: embeddingModelState,
                onDownload: { token in viewModel.downloadEmbeddingModel(token: token) },
                onReady: {
                    viewModel.setSearchMode(.semantic)
                    showModelDialog = false
                }
            )
        }
    }

    /// Bulk "assign to space" sheet. Highlights the common Space only when EVERY selected item
    /// shares it (`distinct().singleOrNull()`).
    private var bulkSpaceDialog: some View {
        let selected = bookmarks.filter { selectedIds.contains($0.id) }
        let distinctSpaceIds = Set(selected.map { $0.spaceId })
        let commonSpaceId: String? = distinctSpaceIds.count == 1 ? selected.first?.spaceId : nil
        return AssignToSpaceDialog(
            spaces: spaces,
            currentSpaceId: commonSpaceId,
            tier: tier,
            onAssign: { spaceId in
                viewModel.assignBookmarksToSpace(ids: Array(selectedIds), spaceId: spaceId)
                showBulkSpaceDialog = false
                selectedIds = []
            },
            onCreateSpace: {
                showBulkSpaceDialog = false
                showBulkNewSpace = true
            }
        )
    }

    /// Bulk "new space" editor — creates a Space and files the selection into it.
    private var bulkNewSpaceDialog: some View {
        SpaceEditorDialog(
            existing: nil,
            tier: tier,
            onConfirm: { name, color, icon, description, rules, isPinned in
                viewModel.createSpaceAndAssign(
                    name: name, color: color, icon: icon, ids: Array(selectedIds),
                    description: description, rules: rules, isPinned: isPinned
                )
                showBulkNewSpace = false
                selectedIds = []
            }
        )
    }
}

// MARK: - ExportArchiveContent

/// The body of the EXPORT ARCHIVE slide-up card. Uses native `@Environment(\.dismiss)` so
/// Cancel/format buttons animate the sheet closed. Every export path: build → copy → share →
/// clear selection → dismiss.
private struct ExportArchiveContent: View {
    let selectedCount: Int
    let selectedBookmarks: [Bookmark]
    let viewModel: BookmarkViewModel
    let onCompleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.curioColors) private var colors

    /// Run an export: copy to clipboard, share, clear selection, dismiss. Mirrors the Compose
    /// `copyToClipboard(...) ; shareBookmark(...) ; selectedIds = emptySet() ; dismiss()`.
    private func run(_ text: String, label: String? = nil) {
        if let label {
            CurioFormat.copyToClipboard(text, label: label)
        } else {
            CurioFormat.copyToClipboard(text)
        }
        CurioFormat.shareBookmark(text)
        CurioNotifier.notify("Copied & share sheet opened")
        onCompleted()
        dismiss()
    }

    var body: some View {
        Text("Export bookmarks")
            .curioText(CurioFont.bodyLarge.with(weight: .heavy, tracking: 0.4))
            .foregroundStyle(colors.secondary)

        Text(
            selectedCount == 1
                ? "Export 1 bookmark as JSON, CSV, BibTeX, RIS, CSL-JSON, or Markdown."
                : "Export \(selectedCount) bookmarks as JSON, CSV, BibTeX, RIS, CSL-JSON, or Markdown."
        )
            .curioText(CurioFont.bodySmall)
            .foregroundStyle(colors.onSurface.opacity(0.6))
            .multilineTextAlignment(.center)

        // Primary row: JSON · CSV · BibTeX.
        HStack(spacing: 8) {
            exportButton("JSON", background: colors.primary, foreground: colors.onPrimary, height: 48) {
                run(CurioFormat.exportBackupJson(selectedBookmarks))
            }
            exportButton("CSV", background: colors.secondary, foreground: colors.onSecondary, height: 48) {
                run(CurioFormat.exportBackupCsv(selectedBookmarks))
            }
            exportButton("BibTeX", background: Color(argb: 0xFFB71C1C), foreground: .white, height: 48) {
                run(viewModel.exportBibtex(selectedBookmarks), label: "BibTeX citations")
            }
        }
        .frame(maxWidth: .infinity)

        // Secondary row: RIS · CSL-JSON · Markdown.
        HStack(spacing: 8) {
            exportButton("RIS", background: Color(argb: 0xFF455A64), foreground: .white, height: 44, small: true) {
                run(viewModel.exportRis(selectedBookmarks), label: "RIS citations")
            }
            exportButton("CSL-JSON", background: Color(argb: 0xFF5E35B1), foreground: .white, height: 44, small: true) {
                run(viewModel.exportCslJson(selectedBookmarks), label: "CSL-JSON citations")
            }
            exportButton("Markdown", background: Color(argb: 0xFF00695C), foreground: .white, height: 44, small: true) {
                run(viewModel.exportMarkdown(selectedBookmarks), label: "Markdown citations")
            }
        }
        .frame(maxWidth: .infinity)

        // Cancel.
        Button {
            dismiss()
        } label: {
            Text("Cancel")
                .curioText(CurioFont.titleSmall)
                .foregroundStyle(colors.onSurface.opacity(0.6))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(colors.onSurface.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.curioPressBounce)
    }

    private func exportButton(
        _ label: String,
        background: Color,
        foreground: Color,
        height: CGFloat,
        small: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .curioText(small ? CurioFont.captionBlack : CurioFont.bodySmall.with(weight: .black))
                .foregroundStyle(foreground)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .frame(minHeight: height)
                .background(background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.curioPressBounce)
    }
}

// MARK: - ReminderNotificationPromptSheet

private struct ReminderNotificationPromptSheet: View {
    let prompt: ReminderNotificationPrompt
    let tier: GlassTier
    let onAllow: () -> Void
    let onNotNow: () -> Void
    let onDismiss: () -> Void

    @Environment(\.curioColors) private var colors
    @Environment(\.openURL) private var openURL

    var body: some View {
        SlideUpCard(tier: tier, spacing: 16, horizontalAlignment: .center) {
            switch prompt {
            case .rationale:
                Text("Enable reminder alerts")
                    .curioText(CurioFont.titleMedium.with(weight: .heavy, tracking: 0))
                    .foregroundStyle(colors.primary)
                    .multilineTextAlignment(.center)

                Text("Allow notifications so Curio can alert you when it's time to read your saved bookmarks.")
                    .curioText(CurioFont.footnote)
                    .foregroundStyle(colors.onSurface.opacity(0.7))
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button(action: onNotNow) {
                        Text("Not now")
                            .curioText(CurioFont.titleSmall)
                            .foregroundStyle(colors.onSurface.opacity(0.7))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 48)
                            .background(colors.onSurface.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.curioPressBounce)
                    .accessibilityIdentifier("reminder_permission_not_now")

                    Button(action: onAllow) {
                        Text("Allow notifications")
                            .curioText(CurioFont.labelLarge.with(weight: .heavy, tracking: 0))
                            .foregroundStyle(colors.onPrimary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 48)
                            .background(colors.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.curioPressBounce)
                    .accessibilityIdentifier("reminder_permission_allow")
                }
                .frame(maxWidth: .infinity)

            case .deniedSettingsTip:
                Text("Notifications are turned off")
                    .curioText(CurioFont.titleMedium.with(weight: .heavy, tracking: 0))
                    .foregroundStyle(colors.secondary)
                    .multilineTextAlignment(.center)

                Text("Saved to read later. Turn on notifications in device settings to receive timed reminder alerts.")
                    .curioText(CurioFont.footnote)
                    .foregroundStyle(colors.onSurface.opacity(0.7))
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button(action: onDismiss) {
                        Text("Done")
                            .curioText(CurioFont.titleSmall)
                            .foregroundStyle(colors.onSurface.opacity(0.7))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 48)
                            .background(colors.onSurface.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.curioPressBounce)
                    .accessibilityIdentifier("reminder_permission_done")

                    Button {
                        #if canImport(UIKit)
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            openURL(url)
                        }
                        #endif
                        onDismiss()
                    } label: {
                        Text("Open Settings")
                            .curioText(CurioFont.labelLarge.with(weight: .heavy, tracking: 0))
                            .foregroundStyle(colors.onPrimary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 48)
                            .background(colors.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.curioPressBounce)
                    .accessibilityIdentifier("reminder_permission_open_settings")
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - ModelDownloadContent

/// The body of the AI SEMANTIC SEARCH model-download slide-up card. Uses native
/// `@Environment(\.dismiss)` and hosts the local HF-token field + progress / failure states.
private struct ModelDownloadContent: View {
    let tier: GlassTier
    let modelState: EmbeddingModelManager.ModelState
    let onDownload: (String?) -> Void
    /// Invoked when the model reaches `.ready` (the caller flips to semantic + dismisses).
    let onReady: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.curioColors) private var colors

    /// Local Hugging Face token entry (the model repo is Gemma-license-gated).
    @State private var hfToken: String = ""

    private var isDownloading: Bool {
        if case .downloading = modelState { return true }
        return false
    }

    private var isFailed: Bool {
        if case .failed = modelState { return true }
        return false
    }

    var body: some View {
        Text("AI SEMANTIC SEARCH")
            .curioText(CurioFont.bodyLarge.with(weight: .heavy, tracking: 1))
            .foregroundStyle(colors.secondary)

        Text("Searches your index by meaning, not just keywords. Runs fully on-device with EmbeddingGemma — a one-time \(EmbeddingModelManager.APPROX_SIZE_LABEL) download, and nothing leaves your phone.")
            .curioText(CurioFont.bodySmall)
            .foregroundStyle(colors.onSurface.opacity(0.6))
            .multilineTextAlignment(.center)

        switch modelState {
        case let .downloading(fraction, label):
            ProgressView(value: min(max(fraction, 0), 1))
                .frame(maxWidth: .infinity)
            Text(label)
                .curioText(CurioFont.caption)
                .foregroundStyle(colors.onSurface.opacity(0.6))

        default:
            if case let .failed(message) = modelState {
                Text(message)
                    .curioText(CurioFont.caption)
                    .foregroundStyle(colors.error)
                    .multilineTextAlignment(.center)
            }
            // EmbeddingGemma is Gemma-license-gated on Hugging Face. Paste a token once (it's
            // stored encrypted and reused); tappable markdown link mirrors the Android
            // `ClickableText` annotation.
            Text(.init("Hugging Face token — get one at [huggingface.co/settings/tokens](https://huggingface.co/settings/tokens)"))
                .curioText(CurioFont.caption)
                .foregroundStyle(colors.onSurface.opacity(0.6))
                .tint(colors.primary)
                .multilineTextAlignment(.center)
            SecureField("Paste token here", text: $hfToken)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)

            Button {
                onDownload(hfToken)
            } label: {
                Text(isFailed
                    ? "RETRY DOWNLOAD"
                    : "DOWNLOAD (\(EmbeddingModelManager.APPROX_SIZE_LABEL))")
                    .curioText(CurioFont.bodySmall.with(weight: .black))
                    .foregroundStyle(colors.onPrimary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 48)
                    .background(colors.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.curioPressBounce)
        }

        // Cancel / continue-in-background.
        Button {
            dismiss()
        } label: {
            Text(isDownloading ? "CONTINUE IN BACKGROUND" : "CANCEL")
                .curioText(CurioFont.titleSmall)
                .foregroundStyle(colors.onSurface.opacity(0.6))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(colors.onSurface.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.curioPressBounce)
        // Once the download finishes, drop straight into AI search and dismiss the dialog.
        // Port of `LaunchedEffect(modelState) { if (Ready) { setSearchMode(SEMANTIC); dismiss } }`.
        .onChange(of: modelState) { _, newValue in
            if case .ready = newValue { onReady() }
        }
        .onAppear {
            if case .ready = modelState { onReady() }
        }
    }
}

// MARK: - BulkActionTile

/// A tinted, equally-weighted action tile in the bulk-selection bar (icon over label). Direct port
/// of the private `@Composable BulkActionTile(...)`.
private struct BulkActionTile: View {
    let label: String
    let systemImage: String
    let tint: Color
    let onClick: () -> Void

    var body: some View {
        Button(action: onClick) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .curioSymbol(size: 19, weight: .semibold, relativeTo: .headline)
                    .foregroundStyle(tint)
                Text(label)
                    .curioText(CurioFont.bodySmall.with(weight: .heavy))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.curioPressBounce)
    }
}
