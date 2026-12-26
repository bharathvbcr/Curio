import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Three-column research desk. This Mac keeps its own library, filled by signing in to X.
/// Notes and stars made on the phone stay on the phone.
struct MacDeskView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(MacSettingsNavigation.self) private var settingsNavigation
    @Environment(\.openSettings) private var openSettings
    @Environment(\.curioColors) private var colors
    @AppStorage(MacAgentPreferences.accessKey) private var agentAccess = false
    @AppStorage(MacAgentPreferences.writesKey) private var agentWrites = false
    @AppStorage(MacAgentPreferences.liveKey) private var liveResearch = false
    @State private var model: MacDeskModel?
    @State private var authModel: AuthViewModel?
    @State private var spaceEditor: DeskSpaceEditor?
    @State private var showingNewBookmark = false
    @State private var pendingDeletion: [Bookmark] = []
    @State private var spaceToDelete: Space?
    @State private var showSignOutConfirm = false
    @State private var showingPalette = false
    @State private var relatedBookmarks: [Bookmark] = []
    @AppStorage(MacHotKeyController.preferenceKey) private var hotkeyEnabled = false

    private var bookmarks: [Bookmark] { model?.bookmarks ?? [] }
    private var spaces: [Space] { model?.spaces ?? [] }
    private var selection: Set<String> {
        get { model?.selection ?? [] }
        nonmutating set { model?.selection = newValue }
    }
    private var scope: DeskScope { model?.scope ?? .library }
    private var query: String {
        get { model?.query ?? "" }
        nonmutating set { model?.setQuery(newValue) }
    }
    private var researchQuestion: String {
        get { model?.researchQuestion ?? "" }
        nonmutating set { model?.researchQuestion = newValue }
    }
    private var researchResult: DeskResearchPresentation? { model?.researchResult }
    private var notesDraft: String {
        get { model?.notesDraft ?? "" }
        nonmutating set { model?.notesDraft = newValue }
    }
    private var statusNote: String? { model?.statusNote }
    private var statusIsError: Bool { model?.statusIsError ?? false }
    private var isSyncing: Bool { model?.isSyncing ?? false }
    private var isResearching: Bool { model?.isResearching ?? false }
    private var sort: DeskSort { model?.sort ?? .added }
    private var direction: DeskSortDirection { model?.direction ?? .descending }

    private var queryBinding: Binding<String> {
        Binding(get: { query }, set: { query = $0 })
    }
    private var notesBinding: Binding<String> {
        Binding(get: { notesDraft }, set: { notesDraft = $0 })
    }
    private var questionBinding: Binding<String> {
        Binding(get: { researchQuestion }, set: { researchQuestion = $0 })
    }
    private var selectionBinding: Binding<Set<String>> {
        Binding(get: { selection }, set: { selection = $0 })
    }

    private var signedInId: String {
        if case let .signedIn(userId, _, _) = authModel?.authState { return userId }
        return ""
    }

    private var accountLabel: String {
        guard let authModel else { return "Account" }
        if case let .signedIn(_, username, name) = authModel.authState {
            if let handle = MacDeskLibrary.nonempty(username) {
                return handle.hasPrefix("@") ? handle : "@\(handle)"
            }
            if let name = MacDeskLibrary.nonempty(name) { return name }
        }
        return "Account"
    }

    /// Cached derivations. Filtering or counting here would scan the library on every redraw.
    private var orderedSpaces: [Space] { model?.derived.orderedSpaces ?? [] }
    private var spacesById: [String: Space] { model?.derived.spacesById ?? [:] }
    private var visible: [Bookmark] { model?.visibleBookmarks ?? [] }

    /// Selected bookmarks in list order.
    private var selectedBookmarks: [Bookmark] {
        guard !selection.isEmpty else { return [] }
        return MacDeskLibrary.sorted(bookmarks.filter { selection.contains($0.id) }, by: sort, direction: direction)
    }

    /// The one bookmark in the reader, when exactly one is selected.
    private var selected: Bookmark? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return bookmarks.first { $0.id == id }
    }

    private var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var subtitle: String {
        if let model { return model.deskSubtitle() }
        return MacDeskLibrary.counted(0, "bookmark")
    }

    var body: some View {
        Group {
            if let authModel {
                if signedInId.isEmpty {
                    login(authModel)
                } else {
                    desk
                }
            } else {
                launching
            }
        }
        .task {
            if model == nil {
                model = MacDeskModel(
                    repository: environment.bookmarkRepository,
                    hooks: makeHooks(),
                    derived: MacDeskStore(mode: .background)
                )
            }
            let storedKey = await environment.tokenStore.getXaiKey()
            XaiKeyStore.setRuntimeKey(storedKey)
            if authModel == nil { authModel = environment.makeAuthViewModel() }
            startAgentListener()
            let controller = MacHotKeyController.shared
            controller.setOnFire { [model] in
                let text = NSPasteboard.general.string(forType: .string) ?? ""
                model?.beginSave(text)
            }
            controller.setEnabled(hotkeyEnabled)
        }
        .onChange(of: hotkeyEnabled) { _, enabled in
            MacHotKeyController.shared.setEnabled(enabled)
        }
        .task(id: signedInId) {
            guard let model else { return }
            // An empty id clears whatever the last account left on screen.
            model.start(userId: signedInId)
            guard !signedInId.isEmpty else { return }
            for await newBookmarks in environment.bookmarkRepository.getBookmarksFlow(userId: signedInId).values {
                model.acceptBookmarkStream(newBookmarks)
            }
        }
        .task(id: signedInId) {
            guard !signedInId.isEmpty, let model else { return }
            for await newSpaces in environment.bookmarkRepository.getSpacesFlow(userId: signedInId).values {
                model.acceptSpaceStream(newSpaces)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            model?.dayChanged()
        }
        .onDisappear {
            model?.suspendDerivations()
        }
        .onChange(of: authModel?.loginError) { _, message in
            // The Keychain refused the sign-out, so this account is still signed in with its library.
            guard let message, !signedInId.isEmpty, let model, model.signedInId.isEmpty else { return }
            model.start(userId: signedInId)
            setStatus(message, error: true)
        }
        .task(id: statusNote) {
            guard let note = statusNote, !statusIsError else { return }
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if model?.statusNote == note && model?.statusIsError == false {
                model?.statusNote = nil
                model?.toast = nil
            }
        }
        .sheet(item: $spaceEditor) { editor in
            DeskSpaceSheet(editor: editor, spaces: spaces, bookmarks: bookmarks) { name, color, icon, description, rules in
                Task { await saveSpace(editor, name: name, color: color, icon: icon, description: description, rules: rules) }
            }
            .curioTheme()
        }
        .sheet(isPresented: $showingNewBookmark) {
            DeskNewBookmarkSheet { text in
                model?.beginSave(text)
            }
            .curioTheme()
        }
        .confirmationDialog(
            pendingDeletion.count > 1 ? "Delete \(pendingDeletion.count) Bookmarks?" : "Delete Bookmark?",
            isPresented: Binding(get: { !pendingDeletion.isEmpty }, set: { if !$0 { pendingDeletion = [] } }),
            titleVisibility: .visible
        ) {
            Button(pendingDeletion.count > 1 ? "Delete \(pendingDeletion.count) Bookmarks" : "Delete Bookmark", role: .destructive) {
                let doomed = pendingDeletion
                pendingDeletion = []
                Task { await deleteBookmarks(doomed) }
            }
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            if pendingDeletion.count == 1, let only = pendingDeletion.first {
                Text("“\(MacDeskLibrary.title(only))” will be removed from this Mac. You can undo it.")
            } else {
                Text("They will be removed from this Mac. You can undo it.")
            }
        }
        .confirmationDialog(
            "Delete Space?",
            isPresented: Binding(get: { spaceToDelete != nil }, set: { if !$0 { spaceToDelete = nil } }),
            titleVisibility: .visible,
            presenting: spaceToDelete
        ) { space in
            Button("Delete Space", role: .destructive) {
                Task { await deleteSpace(space) }
            }
            Button("Cancel", role: .cancel) { spaceToDelete = nil }
        } message: { space in
            Text("“\(space.name)” will be deleted. Its bookmarks become unfiled.")
        }
        .confirmationDialog(
            "Sign out?",
            isPresented: $showSignOutConfirm,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive) {
                signOut()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Signing out removes local bookmarks, spaces, saved research cards, personal notes, and any unsynced manual bookmarks from this Mac. Your bookmarks on X will re-sync when you sign back in, and your API keys and appearance preferences will be kept.")
        }
    }

    private var launching: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text("Opening Curio")
                .curioText(CurioFont.labelLarge)
                .foregroundStyle(colors.onSurfaceVariant)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Curio")
    }

    private func login(_ authModel: AuthViewModel) -> some View {
        LoginView(
            state: authModel.authState,
            tier: .full,
            onLoginClick: { authModel.onLoginClick() },
            errorMessage: authModel.loginError,
            onDismissError: { authModel.clearLoginError() }
        )
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Curio")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SettingsLink {
                    Label("Agents", systemImage: "cpu")
                }
                .help("Agent access for this Mac")
            }
        }
    }

    private var desk: some View {
        NavigationSplitView {
            sidebar
        } content: {
            contentColumn
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
        .searchable(text: queryBinding, placement: .toolbar, prompt: "Search bookmarks")
        .toolbar { deskToolbar }
        .focusedSceneValue(\.macDeskCommands, commandBridge)
        .sheet(isPresented: $showingPalette) {
            if let commands = Optional(commandBridge) {
                DeskCommandPalette(
                    commands: commands,
                    spaces: orderedSpaces,
                    bookmarks: bookmarks,
                    onJumpSpace: { space in model?.setScope(.space(space.id)) },
                    onJumpBookmark: { bookmark in model?.reveal(bookmark.id) },
                    onClose: { showingPalette = false }
                )
                .curioTheme()
            }
        }
        .onChange(of: agentAccess) { _, enabled in
            if enabled { _ = try? MacAgentPreferences.enableAccess() }
            startAgentListener()
        }
        .onChange(of: selection) { old, new in
            flushNote(leaving: old, for: new)
            notesDraft = singleBookmark(in: new)?.notes ?? ""
        }
        .onChange(of: spaces.map(\.id)) { _, ids in
            if case let .space(id) = scope, !ids.contains(id) { model?.setScope(.library) }
        }
        .task(id: noteAutosaveKey) {
            // Autosave a paused note so closing the window never loses it.
            guard let bookmark = selected,
                  MacDeskLibrary.notesChanged(draft: notesDraft, saved: bookmark.notes) else { return }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await persistNote(notesDraft, for: bookmark.id)
        }
    }

    private var noteAutosaveKey: String {
        "\(selected?.id ?? "")|\(notesDraft)"
    }

    private var commandBridge: MacDeskCommands {
        MacDeskCommands(
            selectionCount: selection.count,
            canOpen: selectedBookmarks.contains { MacDeskLibrary.link($0) != nil },
            canExport: !bookmarks.isEmpty,
            isSyncing: isSyncing,
            sort: sort,
            sync: { Task { await sync(older: false) } },
            loadOlder: { Task { await sync(older: true) } },
            newBookmark: { showingNewBookmark = true },
            openLink: { openSelection() },
            toggleFavorite: { Task { await setFavorite(selectedBookmarks, next: MacDeskLibrary.bulkFavoriteTarget(selectedBookmarks)) } },
            toggleLater: { Task { await setLater(selectedBookmarks, next: MacDeskLibrary.bulkLaterTarget(selectedBookmarks)) } },
            deleteBookmark: { pendingDeletion = selectedBookmarks },
            copyBibtex: { copyBibtex(selectedBookmarks) },
            copyLinks: { copyLinks(selectedBookmarks) },
            export: { format in export(format) },
            setSort: { model?.setSort($0) },
            newSpace: { spaceEditor = .new },
            research: { Task { await research() } },
            moveToSpace: { index in Task { await model?.moveSelectionToSpace(index: index) } },
            openPalette: { showingPalette = true },
            signOut: { showSignOutConfirm = true }
        )
    }

    @ToolbarContentBuilder
    private var deskToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                showingNewBookmark = true
            } label: {
                Label("New Bookmark", systemImage: "plus")
            }
            .help("Save a link or a note (⌘N)")
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                Task { await sync(older: false) }
            } label: {
                if isSyncing {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(isSyncing)
            .help("Pull new bookmarks from X (⌘R)")
            .accessibilityIdentifier("mac_sync_button")
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Sort By", selection: Binding(get: { sort.rawValue }, set: { raw in
                    if let next = DeskSort(rawValue: raw) { model?.setSort(next) }
                })) {
                    ForEach(DeskSort.allCases) { sort in
                        Text(sort.label).tag(sort.rawValue)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Menu("Export \(selection.count > 1 ? "Selection" : MacDeskLibrary.scopeTitle(scope, spacesById: spacesById))") {
                    ForEach(DeskExportFormat.allCases) { format in
                        Button(format.label + "…") { export(format) }
                    }
                }
                .disabled(bookmarks.isEmpty)
                Button("Load Older from X") { Task { await sync(older: true) } }
                    .disabled(isSyncing)
            } label: {
                Label("View", systemImage: "line.3.horizontal.decrease.circle")
            }
            .help("Sort, export, and load more")
        }
        ToolbarItem(placement: .primaryAction) {
            SettingsLink {
                Label("Agents", systemImage: "cpu")
            }
            .help("Agent access for this Mac")
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Text(accountLabel)
                Divider()
                Button("Sign Out", role: .destructive) { showSignOutConfirm = true }
                    .accessibilityIdentifier("mac_sign_out_button")
            } label: {
                Label(accountLabel, systemImage: "person.crop.circle")
            }
            .help(accountLabel)
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: Binding<DeskScope?>(get: { scope }, set: { if let next = $0 { model?.setScope(next) } })) {
            Section {
                HStack(spacing: 8) {
                    CurioLogoMark(tint: colors.primary)
                        .frame(width: 20, height: 20)
                    Text("Curio")
                        .font(.headline)
                        .fontWeight(.bold)
                    Spacer()
                }
                .padding(.vertical, 2)
                .selectionDisabled()
            }
            Section("Library") {
                ForEach(DeskScope.sidebar, id: \.self) { item in
                    Label(MacDeskLibrary.scopeTitle(item, spacesById: spacesById), systemImage: MacDeskLibrary.scopeSymbol(item, spacesById: spacesById))
                        .badge(model?.count(item) ?? 0)
                        .tag(item)
                        .dropDestination(for: String.self) { ids, _ in
                            return dropped(ids, on: item)
                        }
                }
            }
            Section {
                ForEach(orderedSpaces.filter(\.isPinned)) { space in
                    spaceRow(space)
                        .tag(DeskScope.space(space.id))
                        .contextMenu { spaceMenu(space) }
                        .dropDestination(for: String.self) { ids, _ in dropped(ids, on: .space(space.id)) }
                }
                .onMove { from, to in moveSpaces(orderedSpaces.filter(\.isPinned), from: from, to: to) }
            }
            Section {
                if orderedSpaces.filter({ !$0.isPinned }).isEmpty && orderedSpaces.filter(\.isPinned).isEmpty {
                    Text("No spaces yet. Click + or drag bookmarks here after creating one.")
                        .font(.caption)
                        .foregroundStyle(colors.onSurfaceVariant)
                        .selectionDisabled()
                }
                ForEach(orderedSpaces.filter { !$0.isPinned }) { space in
                    spaceRow(space)
                        .tag(DeskScope.space(space.id))
                        .contextMenu { spaceMenu(space) }
                        .dropDestination(for: String.self) { ids, _ in dropped(ids, on: .space(space.id)) }
                }
                .onMove { from, to in moveSpaces(orderedSpaces.filter { !$0.isPinned }, from: from, to: to) }
            } header: {
                HStack {
                    Text("Spaces")
                    Spacer()
                    Button {
                        spaceEditor = .new
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                    }
                    .buttonStyle(.plain)
                    .help("Create a new Space")
                    .accessibilityLabel("Create Space")
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Curio")
        .navigationSplitViewColumnWidth(min: 200, ideal: 228, max: 280)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(accountLabel)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(colors.onSurface)
                    .lineLimit(1)
                Text(agentAccess ? (agentWrites ? "Agents can edit" : "Agents can read") : "Agents off")
                    .font(.caption)
                    .foregroundStyle(colors.onSurfaceVariant)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func spaceRow(_ space: Space) -> some View {
        Label {
            HStack(spacing: 6) {
                Text(space.name)
                    .lineLimit(1)
                if space.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(colors.onSurfaceVariant)
                        .accessibilityLabel("Pinned")
                }
                if space.isSmart {
                    Text("Smart")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(colors.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(colors.secondary.opacity(0.16), in: Capsule())
                }
            }
        } icon: {
            Image(systemName: spaceIcon(space.icon))
                .foregroundStyle(spaceColor(space))
        }
        .badge(model?.count(.space(space.id)) ?? 0)
    }

    @ViewBuilder
    private func spaceMenu(_ space: Space) -> some View {
        Button("Edit Space…") { spaceEditor = .edit(space) }
        Button(space.isPinned ? "Unpin Space" : "Pin Space") {
            Task { await togglePinSpace(space) }
        }
        Divider()
        Menu("Export Space") {
            ForEach(DeskExportFormat.allCases) { format in
                Button(format.label + "…") {
                    let members = MacDeskLibrary.visible(bookmarks, scope: .space(space.id), query: "", sort: sort, direction: direction)
                    export(members, format: format, title: space.name)
                }
            }
        }
        Divider()
        if space.isSmart {
            Button("Apply Rules Now") { Task { await model?.applyRules(space: space) } }
        }
        Menu("Merge into") {
            ForEach(orderedSpaces.filter { $0.id != space.id }) { other in
                Button(other.name) { Task { await model?.mergeSpaces(source: space, into: other) } }
            }
        }
        .disabled(orderedSpaces.count < 2)
        Divider()
        Button("Delete Space…", role: .destructive) {
            spaceToDelete = space
        }
    }

    // MARK: - List

    private var contentColumn: some View {
        let shown = visible
        return VStack(spacing: 0) {
            deskHeader
            filterChips
            if case let .space(id) = scope, let space = spaces.first(where: { $0.id == id }) {
                spaceHeader(space)
            }
            Group {
                if scope == .duplicates {
                    duplicateReview
                } else if shown.isEmpty {
                    ContentUnavailableView {
                        Label(emptyTitle, systemImage: emptySymbol)
                    } description: {
                        Text(emptyMessage)
                    } actions: {
                        if bookmarks.isEmpty {
                            Button("Sync from X") { Task { await sync(older: false) } }
                                .disabled(isSyncing)
                            Button("New Bookmark…") { showingNewBookmark = true }
                        } else if hasQuery {
                            Button("Clear Search") { query = "" }
                        }
                    }
                } else {
                    List(selection: selectionBinding) {
                        ForEach(model?.sections ?? []) { section in
                            Section {
                                ForEach(section.bookmarks) { bookmark in
                                    DeskBookmarkRow(
                                        bookmark: bookmark,
                                        spaceName: spaceName(bookmark.spaceId),
                                        tint: spaceTint(bookmark),
                                        query: query,
                                        comfortable: (model?.density ?? .comfortable) == .comfortable
                                    )
                                    .tag(bookmark.id)
                                    .draggable(bookmark.id)
                                    .accessibilityIdentifier("bookmark_row_\(bookmark.id)")
                                }
                            } header: {
                                if !section.title.isEmpty { Text(section.title) }
                            }
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    .contextMenu(forSelectionType: String.self) { ids in
                        rowMenu(ids)
                    } primaryAction: { ids in
                        for bookmark in bookmarks where ids.contains(bookmark.id) { open(bookmark) }
                    }
                    .copyable(selectedBookmarks.compactMap(MacDeskLibrary.link))
                    .onDeleteCommand { pendingDeletion = selectedBookmarks }
                }
            }
        }
        .navigationTitle(MacDeskLibrary.scopeTitle(scope, spacesById: spacesById))
        .navigationSubtitle(subtitle)
        .navigationSplitViewColumnWidth(min: 300, ideal: 380, max: 520)
        .overlay(alignment: .bottom) {
            if let toast = model?.toast {
                HStack {
                    Text(toast.message).lineLimit(2)
                    Spacer()
                    if toast.offersUndo {
                        Button("Undo") { model?.requestUndo() }
                    }
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .padding()
            }
        }
    }

    private var deskHeader: some View {
        HStack {
            Menu(sort.label) {
                ForEach(DeskSort.allCases) { item in
                    Button(item.label) { model?.setSort(item) }
                }
            }
            Button(direction == .descending ? "Descending" : "Ascending") { model?.toggleDirection() }
            Spacer()
            Button((model?.density ?? .comfortable) == .compact ? "Comfortable" : "Compact") {
                model?.setDensity((model?.density ?? .comfortable) == .compact ? .comfortable : .compact)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var filterChips: some View {
        let parsed = DeskQuery.parse(query)
        return ScrollView(.horizontal) {
            HStack {
                chip("Starred", on: parsed.starred) { query = parsed.togglingStarred() }
                chip("Read Later", on: parsed.later) { query = parsed.togglingLater() }
                chip("Notes", on: parsed.hasNote) { query = parsed.togglingNote() }
                chip("Links", on: parsed.hasLink) { query = parsed.togglingLink() }
                ForEach(["arxiv", "github", "doi", "hf", "post"], id: \.self) { source in
                    chip(source, on: parsed.sources.contains(source)) { query = parsed.togglingSource(source) }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .tint(on ? colors.primary : colors.onSurfaceVariant)
    }

    private var duplicateReview: some View {
        let clusters = model?.duplicateReport.clusters ?? []
        return List {
            if clusters.isEmpty {
                Text(model?.duplicateReport.cutShort == true ? "Scan stopped early. Nothing certain yet." : "No duplicate groups.")
            }
            ForEach(clusters) { cluster in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(cluster.memberIds.count) bookmarks · \(Int(cluster.score * 100))%")
                        .font(.headline)
                    Text(cluster.reasons.map(\.detail).joined(separator: " · "))
                        .font(.caption)
                    Text("Weakest link \(Int(cluster.weakestLink * 100))%")
                        .font(.caption2)
                    HStack {
                        Button("Merge") {
                            let members = bookmarks.filter { cluster.memberIds.contains($0.id) }
                            if let keeper = DuplicateDetector.keeperId(in: members) {
                                Task { await model?.mergeCluster(cluster, keeperId: keeper) }
                            }
                        }
                        Button("Not duplicates") { model?.dismissCluster(cluster) }
                    }
                }
            }
            Button("Merge all exact") { Task { await model?.mergeAllExact() } }
        }
    }

    private var emptyTitle: String {
        if bookmarks.isEmpty { return "No bookmarks yet" }
        if hasQuery { return "No matches" }
        return "Nothing here"
    }

    private var emptySymbol: String {
        if bookmarks.isEmpty { return "books.vertical" }
        if hasQuery { return "magnifyingglass" }
        return MacDeskLibrary.scopeSymbol(scope, spacesById: spacesById)
    }

    private var emptyMessage: String {
        let phrase = MacDeskLibrary.scopePhrase(scope, spacesById: spacesById)
        if bookmarks.isEmpty {
            return "Sync from X to fill this Mac, or save a link yourself. Notes and stars on your iPhone stay on the phone."
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return "Nothing in \(phrase) matches “\(trimmed)”."
        }
        if case .space = scope {
            return "No bookmarks in \(phrase). Drag bookmarks onto it in the sidebar to file them."
        }
        return "No bookmarks in \(phrase)."
    }

    @ViewBuilder
    private func spaceHeader(_ space: Space) -> some View {
        let members = bookmarks.filter { $0.spaceId == space.id }
        let stats = MacDeskLibrary.spaceStats(members)
        SpaceScopeHeader(
            space: space,
            stats: stats,
            onDescription: { text in Task { await saveDescription(space, text) } },
            onApplyRules: { Task { await model?.applyRules(space: space) } }
        )
    }

    private func saveDescription(_ space: Space, _ text: String) async {
        await environment.bookmarkRepository.updateSpace(
            id: space.id, name: space.name, color: space.color, icon: space.icon,
            description: text, rules: space.rules, isPinned: space.isPinned
        )
        await refresh()
    }

    private func moveSpaces(_ group: [Space], from: IndexSet, to: Int) {
        var ids = group.map(\.id)
        ids.move(fromOffsets: from, toOffset: to)
        Task { await model?.reorder(spaceIds: ids) }
    }

    @ViewBuilder
    private func rowMenu(_ ids: Set<String>) -> some View {
        let targets = MacDeskLibrary.sorted(bookmarks.filter { ids.contains($0.id) }, by: sort, direction: direction)
        if !targets.isEmpty {
            let many = targets.count > 1
            Button(many ? "Open \(targets.count) Links" : "Open") { targets.forEach(open) }
                .disabled(!targets.contains { MacDeskLibrary.link($0) != nil })
            Button(many ? "Copy Links" : "Copy Link") { copyLinks(targets) }
            if !many, let only = targets.first {
                Button("Share…") { _ = CurioFormat.shareBookmark(MacDeskLibrary.shareText(only)) }
            }
            Divider()
            let star = MacDeskLibrary.bulkFavoriteTarget(targets)
            Button(star ? "Star" : "Unstar") { Task { await setFavorite(targets, next: star) } }
            let later = MacDeskLibrary.bulkLaterTarget(targets)
            Button(later ? "Read Later" : "Remove from Read Later") { Task { await setLater(targets, next: later) } }
            Divider()
            Menu("File into") {
                Button("Unfiled") { Task { await file(targets, into: nil) } }
                if !orderedSpaces.isEmpty { Divider() }
                ForEach(orderedSpaces) { space in
                    Button(space.name) { Task { await file(targets, into: space.id) } }
                }
                Divider()
                Button("New Space…") { spaceEditor = .newFiling(targets.map(\.id)) }
            }
            Divider()
            Button("Copy BibTeX Citation\(many ? "s" : "")") { copyBibtex(targets) }
                .disabled(!targets.contains { MacDeskLibrary.bibtexCitation($0) != nil })
            Menu("Export") {
                ForEach(DeskExportFormat.allCases) { format in
                    Button(format.label + "…") { export(targets, format: format, title: many ? "Selection" : MacDeskLibrary.title(targets[0])) }
                }
            }
            Divider()
            Button(many ? "Delete \(targets.count) Bookmarks…" : "Delete Bookmark…", role: .destructive) {
                pendingDeletion = targets
            }
        }
    }

    // MARK: - Detail

    private var detailColumn: some View {
        VStack(spacing: 0) {
            if statusIsError, let statusNote {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(statusNote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Button("Dismiss") {
                        model?.statusNote = nil
                        model?.statusIsError = false
                    }
                    .buttonStyle(.borderless)
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(colors.errorContainer)
                .foregroundStyle(colors.onErrorContainer)
            }
            if selection.count > 1 {
                DeskBulkPanel(
                    bookmarks: selectedBookmarks,
                    spaces: orderedSpaces,
                    onFavorite: { next in Task { await setFavorite(selectedBookmarks, next: next) } },
                    onLater: { next in Task { await setLater(selectedBookmarks, next: next) } },
                    onFile: { spaceId in Task { await file(selectedBookmarks, into: spaceId) } },
                    onCopyLinks: { copyLinks(selectedBookmarks) },
                    onCopyBibtex: { copyBibtex(selectedBookmarks) },
                    onExport: { format in export(format) },
                    onDelete: { pendingDeletion = selectedBookmarks },
                    onClear: { selection = [] }
                )
            } else if let bookmark = selected {
                DeskReader(
                    bookmark: bookmark,
                    spaceName: spaceName(bookmark.spaceId),
                    spaces: orderedSpaces,
                    notesDraft: notesBinding,
                    question: questionBinding,
                    research: researchResult,
                    isResearching: isResearching,
                    liveResearch: liveResearch,
                    notesDirty: MacDeskLibrary.notesChanged(draft: notesDraft, saved: bookmark.notes),
                    onOpen: { open(bookmark) },
                    onCopy: { copy(bookmark) },
                    onShare: { _ = CurioFormat.shareBookmark(MacDeskLibrary.shareText(bookmark)) },
                    onFavorite: { Task { await setFavorite([bookmark], next: !bookmark.isFavorite) } },
                    onLater: { Task { await setLater([bookmark], next: !bookmark.isSavedForLater) } },
                    onFile: { spaceId in Task { await file([bookmark], into: spaceId) } },
                    onSaveNotes: { Task { await persistNote(notesDraft, for: bookmark.id) } },
                    onResearch: { Task { await research() } },
                    onRecovery: { handleResearchRecovery($0) },
                    onCopyBibtex: { copyBibtex([bookmark]) },
                    onDelete: { pendingDeletion = [bookmark] },
                    related: relatedBookmarks,
                    onTag: { tag in
                        model?.setQuery(DeskQuery.parse(query).replacingTag(tag))
                    },
                    onSelectRelated: { item in model?.reveal(item.id) }
                )
                .task(id: bookmark.id) {
                    relatedBookmarks = await model?.related(to: bookmark) ?? []
                }
            } else {
                DeskWelcome(
                    title: MacDeskLibrary.scopeTitle(scope, spacesById: spacesById),
                    message: welcomeMessage,
                    summary: MacDeskLibrary.librarySummary(
                        scopeCounts: model?.derived.scopeCounts ?? .empty, spaceCount: spaces.count
                    ),
                    question: questionBinding,
                    research: researchResult,
                    isResearching: isResearching,
                    liveResearch: liveResearch,
                    health: model?.health ?? MacDeskLibrary.healthCounts(bookmarks: [], duplicateGroups: 0, embeddedIds: []),
                    onResearch: { Task { await research() } },
                    onRecovery: { handleResearchRecovery($0) },
                    onUnfiled: { model?.setScope(.unfiled) },
                    onDuplicates: { model?.setScope(.duplicates) },
                    onUnresolved: { model?.runPipeline() },
                    onUnembedded: { model?.runPipeline() }
                )
            }
        }
        .background(colors.background)
    }

    private var welcomeMessage: String {
        if bookmarks.isEmpty {
            return "This Mac keeps its own library. Sync to pull bookmarks from your X account, or press ⌘N to save a link. Notes, stars, and embeddings on your iPhone do not come along."
        }
        return "Select a bookmark to read it, or several to star, file, or export them together. Research below stays on this Mac unless live web is turned on in Agent settings."
    }

    // MARK: - Helpers

    private func singleBookmark(in ids: Set<String>) -> Bookmark? {
        guard ids.count == 1, let id = ids.first else { return nil }
        return bookmarks.first { $0.id == id }
    }

    private func spaceName(_ id: String?) -> String? {
        guard let id else { return nil }
        return spacesById[id]?.name
    }

    private func spaceColor(_ space: Space) -> Color {
        (space.color >> 24) & 0xFF == 0 ? colors.primary : Color(packedARGB: space.color)
    }

    private func spaceTint(_ bookmark: Bookmark) -> Color {
        guard let id = bookmark.spaceId, let space = spacesById[id] else {
            return colors.primary
        }
        return spaceColor(space)
    }

    private func startAgentListener() {
        if agentAccess { _ = try? MacAgentPreferences.enableAccess() }
        MacAgentHost.shared.start(environment: environment)
    }

    private func setStatus(_ note: String, error: Bool = false) {
        model?.statusNote = note
        model?.statusIsError = error
    }

    private func makeHooks() -> DeskHooks {
        let environment = environment
        return DeskHooks(
            currentUserId: { await environment.tokenStore.getUserId() },
            research: { question, live in
                let api = environment.makeLibraryAgentAPI()
                let result = await api.research(question: question, privateMode: !live, sources: live ? ["web"] : [], limit: 8)
                return (result.ok, result.code, result.payload)
            },
            pipeline: { bookmarks, userId in
                await LibraryPipeline.run(
                    userId: userId,
                    repository: environment.bookmarkRepository,
                    bookmarks: bookmarks,
                    resolve: { bookmark in
                        await environment.sourceResolver.resolve(text: bookmark.text, url: bookmark.url)
                    },
                    embed: { bookmark in
                        await environment.embeddingProvider.embedDocument(bookmark)
                    },
                    modelReady: environment.embeddingProvider.isOnDevice(),
                    cloudKeySet: environment.xaiKeyStore.isConfigured(),
                    limit: 25
                )
            },
            embeddings: { userId in await environment.bookmarkRepository.getBookmarksWithEmbeddings(userId: userId) },
            title: { url in await PageTitleFetcher.title(for: url) },
            copy: { text in CurioFormat.copyToClipboard(text, label: "Curio") },
            open: { url in
                guard CurioFormat.safeWebURL(url.absoluteString) != nil else { return false }
                return NSWorkspace.shared.open(url)
            },
            save: { _, _ in },
            liveResearch: { self.liveResearch },
            loadSpaces: { userId in await environment.spaceStore.getSpaces(userId: userId) }
        )
    }

    private func sync(older: Bool) async { model?.sync(older: older) }
    private func research() async { model?.research() }
    private func refresh() async { await model?.reload() }

    private func setFavorite(_ targets: [Bookmark], next: Bool) async { await model?.setFavorite(targets, next: next) }
    private func setLater(_ targets: [Bookmark], next: Bool) async { await model?.setLater(targets, next: next) }
    private func file(_ targets: [Bookmark], into spaceId: String?) async { await model?.file(targets, into: spaceId) }
    private func deleteBookmarks(_ targets: [Bookmark]) async { await model?.deleteBookmarks(targets) }
    private func persistNote(_ draft: String, for id: String) async { await model?.persistNote(draft, for: id) }
    private func deleteSpace(_ space: Space) async { await model?.deleteSpace(space) }

    private func flushNote(leaving old: Set<String>, for new: Set<String>) {
        guard old.count == 1, let previousId = old.first, new != old,
              let previous = bookmarks.first(where: { $0.id == previousId }),
              MacDeskLibrary.notesChanged(draft: notesDraft, saved: previous.notes) else { return }
        let pending = notesDraft
        Task { await persistNote(pending, for: previousId) }
    }

    private func saveSpace(_ editor: DeskSpaceEditor, name: String, color: Int64, icon: String, description: String, rules: SpaceRules) async {
        guard !signedInId.isEmpty else { return }
        if let problem = MacDeskLibrary.spaceNameProblem(name, existing: spaces, excluding: editor.existing?.id) {
            setStatus(problem, error: true)
            return
        }
        guard let clean = MacDeskLibrary.normalizedSpaceName(name) else { return }
        switch editor {
        case .edit(let space):
            await environment.bookmarkRepository.updateSpace(
                id: space.id, name: clean, color: color, icon: icon,
                description: description, rules: rules, isPinned: space.isPinned
            )
            await refresh()
            if rules.isActive { await model?.applyRules(space: space) }
            setStatus("Updated “\(clean)”.")
        case .new, .newFiling:
            let created = await environment.bookmarkRepository.createSpace(
                userId: signedInId, name: clean, color: color, icon: icon,
                description: description, rules: rules, isPinned: false
            )
            if case .newFiling(let ids) = editor, !ids.isEmpty {
                await environment.bookmarkRepository.assignToSpace(ids: ids, spaceId: created.id)
            }
            await refresh()
            if rules.isActive, let fresh = spaces.first(where: { $0.id == created.id }) ?? Optional(created) {
                await model?.applyRules(space: fresh)
            }
            setStatus("Created “\(clean)”.")
            model?.setScope(.space(created.id))
        }
    }

    private func togglePinSpace(_ space: Space) async {
        await environment.bookmarkRepository.setSpacePinned(id: space.id, pinned: !space.isPinned)
        await refresh()
    }

    private func handleResearchRecovery(_ action: DeskResearchRecoveryAction) {
        switch action {
        case .configureXaiKey, .installEmbeddingModel:
            settingsNavigation.select(action.settingsTab)
            openSettings()
        case .indexLibrary:
            settingsNavigation.openResearchAndIndex()
            openSettings()
        case .enableLiveWebResearch:
            liveResearch = true
            model?.researchResult = nil
            model?.statusIsError = false
            if environment.xaiKeyStore.isConfigured() {
                setStatus("Live web research enabled. Try your question again.")
            } else {
                setStatus("Live web research enabled. Add an xAI key in Research & AI settings.")
                settingsNavigation.select(.research)
                openSettings()
            }
        }
    }

    private func signOut() {
        // The model drops its session before the first suspension, then flushes the open note.
        Task { await model?.signOut() }
        authModel?.onLogout()
        pendingDeletion = []
        spaceEditor = nil
    }

    private func openSelection() { selectedBookmarks.forEach(open) }

    private func open(_ bookmark: Bookmark) {
        switch CurioFormat.openUrl(MacDeskLibrary.link(bookmark)) {
        case .opened: break
        case .noLink: setStatus("No link on “\(MacDeskLibrary.title(bookmark))”.", error: true)
        case .failed: setStatus("Couldn’t open the link.", error: true)
        }
    }

    private func copy(_ bookmark: Bookmark) {
        if let link = MacDeskLibrary.link(bookmark) {
            let ok = model?.hooks.copy(link) ?? false
            setStatus(ok ? "Copied the link." : "Couldn’t copy the link.", error: !ok)
        } else {
            let text = bookmark.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { setStatus("Nothing to copy.", error: true); return }
            let ok = model?.hooks.copy(text) ?? false
            setStatus(ok ? "Copied the text." : "Couldn’t copy the text.", error: !ok)
        }
    }

    private func copyLinks(_ targets: [Bookmark]) {
        if targets.count == 1, let only = targets.first { copy(only); return }
        let links = targets.compactMap(MacDeskLibrary.link)
        guard !links.isEmpty else { setStatus("None of these bookmarks has a link.", error: true); return }
        let ok = model?.hooks.copy(links.joined(separator: "\n")) ?? false
        setStatus(ok ? "Copied \(MacDeskLibrary.counted(links.count, "link"))." : "Couldn’t copy the links.", error: !ok)
    }

    private func copyBibtex(_ targets: [Bookmark]) {
        let citations = targets.compactMap(MacDeskLibrary.bibtexCitation)
        guard !citations.isEmpty else {
            setStatus(targets.count > 1 ? "None of these bookmarks can be cited." : "No citation available for this bookmark.", error: true)
            return
        }
        let ok = model?.hooks.copy(citations.joined(separator: "\n\n")) ?? false
        setStatus(ok ? "Copied \(MacDeskLibrary.counted(citations.count, "citation"))." : "Couldn’t copy BibTeX.", error: !ok)
    }

    private func export(_ format: DeskExportFormat) {
        let targets = selection.isEmpty ? visible : selectedBookmarks
        guard let first = targets.first else {
            setStatus("Nothing to export.", error: true)
            return
        }
        let title = selection.isEmpty
            ? MacDeskLibrary.scopeTitle(scope, spacesById: spacesById)
            : (targets.count == 1 ? MacDeskLibrary.title(first) : "Selection")
        export(targets, format: format, title: title)
    }

    private func export(_ targets: [Bookmark], format: DeskExportFormat, title: String) {
        let usable = MacDeskLibrary.exportableCount(targets, format: format)
        guard usable > 0 else {
            let reason = format == .ris || format == .cslJson
                ? "\(format.label) needs resolved papers, repos, or DOIs. Try BibTeX or Markdown."
                : "Nothing to export."
            setStatus(reason, error: true)
            return
        }
        let text = MacDeskLibrary.exportText(targets, format: format, spaces: spaces)
        let panel = NSSavePanel()
        panel.title = "Export \(format.label)"
        panel.nameFieldStringValue = MacDeskLibrary.exportFilename(scopeTitle: title, format: format)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let type = UTType(filenameExtension: format.fileExtension) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            setStatus("Exported \(MacDeskLibrary.counted(usable, "bookmark")).")
        } catch {
            setStatus("Couldn’t write \(url.lastPathComponent): \(error.localizedDescription)", error: true)
        }
    }

    /// Drops from the list: onto a space files, onto Unfiled unfiles, onto Favorites stars, onto
    /// Read Later queues. Dragging one row of a multi-selection moves the whole selection.
    private func dropped(_ ids: [String], on target: DeskScope) -> Bool {
        let dragged = Set(ids)
        let moving = dragged.isSubset(of: selection) ? selection : dragged
        let targets = bookmarks.filter { moving.contains($0.id) }
        guard !targets.isEmpty else { return false }
        switch target {
        case .space(let id): Task { await file(targets, into: id) }
        case .unfiled: Task { await file(targets, into: nil) }
        case .favorites: Task { await setFavorite(targets, next: true) }
        case .later: Task { await setLater(targets, next: true) }
        case .library, .annotated, .duplicates: return false
        }
        return true
    }
}

/// Which space sheet is showing. `newFiling` files the given bookmarks into the new space.
enum DeskSpaceEditor: Identifiable {
    case new
    case newFiling([String])
    case edit(Space)

    var id: String {
        switch self {
        case .new: return "new"
        case .newFiling(let ids): return "new-" + ids.joined(separator: ",")
        case .edit(let space): return "edit-" + space.id
        }
    }

    var existing: Space? {
        if case .edit(let space) = self { return space }
        return nil
    }
}

private struct SpaceScopeHeader: View {
    let space: Space
    let stats: MacDeskLibrary.SpaceDeskStats
    let onDescription: (String) -> Void
    let onApplyRules: () -> Void
    @State private var descriptionText: String
    @Environment(\.curioColors) private var colors

    init(space: Space, stats: MacDeskLibrary.SpaceDeskStats, onDescription: @escaping (String) -> Void, onApplyRules: @escaping () -> Void) {
        self.space = space
        self.stats = stats
        self.onDescription = onDescription
        self.onApplyRules = onApplyRules
        _descriptionText = State(initialValue: space.description)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(stats.count) · newest \(stats.newestAdded.map { MacDeskLibrary.isoDay($0) } ?? "—")")
                .font(.caption)
                .foregroundStyle(colors.onSurfaceVariant)
            if !stats.hosts.isEmpty { Text("Hosts: \(stats.hosts.joined(separator: ", "))").font(.caption) }
            if !stats.authors.isEmpty { Text("Authors: \(stats.authors.joined(separator: ", "))").font(.caption) }
            TextField("Description", text: $descriptionText)
                .textFieldStyle(.roundedBorder)
                .onSubmit { onDescription(descriptionText) }
            if space.isSmart {
                Button("Apply Rules Now", action: onApplyRules).controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .onChange(of: space.id) { _, _ in descriptionText = space.description }
    }
}
