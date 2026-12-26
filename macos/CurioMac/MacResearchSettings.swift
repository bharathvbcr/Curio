import Observation
import SwiftUI

/// Shared tab and action routing between the desk window and the macOS Settings scene.
@MainActor
@Observable
final class MacSettingsNavigation {
    var selectedTab: MacSettingsTab = .research
    /// Monotonic counter incremented when a recovery button asks the Research & AI tab to start indexing.
    var pendingIndexRequestID: Int = 0

    func select(_ tab: MacSettingsTab) {
        selectedTab = tab
    }

    func openResearchAndIndex() {
        selectedTab = .research
        pendingIndexRequestID += 1
    }
}

/// Holds live indexing progress on the main actor so `EmbeddingIndexer`'s `@Sendable` callback can
/// update the UI without capturing a non-Sendable SwiftUI `View` struct.
@MainActor
@Observable
private final class MacResearchIndexProgress {
    var completed = 0
    var total = 0
}

/// Tabbed macOS Settings window: Research & AI setup, library upkeep and quick capture, and agent access.
struct MacSettingsView: View {
    @Environment(MacSettingsNavigation.self) private var navigation

    var body: some View {
        @Bindable var navigation = navigation
        TabView(selection: $navigation.selectedTab) {
            MacResearchSettings()
                .tabItem {
                    Label("Research & AI", systemImage: "sparkles")
                }
                .tag(MacSettingsTab.research)

            MacIntelligenceSettings()
                .tabItem {
                    Label("Library", systemImage: "books.vertical")
                }
                .tag(MacSettingsTab.library)

            MacAgentSettings()
                .tabItem {
                    Label("Agents", systemImage: "cpu")
                }
                .tag(MacSettingsTab.agent)
        }
    }
}

/// Research & AI configuration for this Mac: xAI key in Keychain, live web toggle, on-device
/// EmbeddingGemma model management, and strictly local library indexing.
struct MacResearchSettings: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(MacSettingsNavigation.self) private var settingsNavigation
    @Environment(\.curioColors) private var colors

    @AppStorage(MacAgentPreferences.liveKey) private var liveResearch = false

    @State private var xaiKeyInput = ""
    @State private var xaiKeyConfigured = false
    @State private var xaiKeyMessage: String?

    @State private var hfTokenInput = ""
    @State private var hasSavedHfToken = false
    @State private var confirmingDeleteModel = false

    @State private var isSignedIn = false
    @State private var indexedCount = 0
    @State private var totalCount = 0
    @State private var isIndexing = false
    @State private var indexProgress = MacResearchIndexProgress()
    @State private var indexMessage: String?
    @State private var indexMessageIsError = false
    @State private var indexTask: Task<Void, Never>?
    @State private var handledIndexRequestID = 0

    private var trimmedXaiKeyInput: String {
        xaiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var modelState: EmbeddingModelManager.ModelState {
        environment.embeddingModelManager.state
    }

    var body: some View {
        Form {
            xaiSection
            embeddingModelSection
            indexingSection
        }
        .formStyle(.grouped)
        .frame(width: 580)
        .frame(minHeight: 520)
        .padding(.vertical, 8)
        .task {
            await loadState()
            consumePendingIndexRequestIfNeeded()
        }
        .onChange(of: settingsNavigation.pendingIndexRequestID) { _, _ in
            Task {
                await refreshIndexCounts()
                consumePendingIndexRequestIfNeeded()
            }
        }
        .confirmationDialog("Delete on-device model?", isPresented: $confirmingDeleteModel, titleVisibility: .visible) {
            Button("Delete Model", role: .destructive) {
                environment.embeddingModelManager.delete()
                indexMessage = nil
                indexMessageIsError = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the downloaded EmbeddingGemma files from this Mac. You can download them again later.")
        }
    }

    // MARK: - xAI API Key & Live Web

    private var xaiSection: some View {
        Section {
            LabeledContent("Status") {
                if xaiKeyConfigured {
                    Label("Configured", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(colors.primary)
                } else {
                    Text("Not configured")
                        .foregroundStyle(colors.onSurfaceVariant)
                }
            }

            SecureField("xai-…", text: $xaiKeyInput)
                .autocorrectionDisabled(true)
                .onSubmit {
                    guard !trimmedXaiKeyInput.isEmpty else { return }
                    Task { await saveXaiKey() }
                }
                .accessibilityIdentifier("mac_xai_key_input")

            HStack {
                Button("Save Key") {
                    Task { await saveXaiKey() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedXaiKeyInput.isEmpty)
                .accessibilityIdentifier("mac_xai_key_save")

                Spacer()

                Button("Clear Key", role: .destructive) {
                    Task { await clearXaiKey() }
                }
                .disabled(!xaiKeyConfigured)
                .accessibilityIdentifier("mac_xai_key_clear")
            }

            if let xaiKeyMessage {
                Text(xaiKeyMessage)
                    .font(.caption)
                    .foregroundStyle(colors.onSurfaceVariant)
            }

            Toggle("Let research use the live web", isOn: $liveResearch)
        } header: {
            Text("xAI API Key & Live Web")
        } footer: {
            Text("Get an API key at console.x.ai → API Keys. Your key is stored only in this Mac's Keychain and is never logged or exposed to external agents.")
        }
    }

    // MARK: - On-Device Embedding Model

    private var embeddingModelSection: some View {
        Section {
            LabeledContent("Model") {
                Text("EmbeddingGemma (\(EmbeddingModelManager.APPROX_SIZE_LABEL))")
                    .foregroundStyle(colors.onSurfaceVariant)
            }

            switch modelState {
            case .absent:
                LabeledContent("Status") {
                    Text("Not downloaded")
                        .foregroundStyle(colors.onSurfaceVariant)
                }
                hfTokenField
                HStack {
                    Button("Download Model") {
                        Task { await downloadModel() }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("mac_download_model_button")
                    Spacer()
                }

            case let .downloading(fraction, label):
                VStack(alignment: .leading, spacing: 6) {
                    Text(label)
                        .font(.callout)
                        .foregroundStyle(colors.onSurface)
                    if fraction > 0 {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }

            case .ready:
                LabeledContent("Status") {
                    Label("Ready on this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(colors.primary)
                }
                HStack {
                    Spacer()
                    Button("Delete Model…", role: .destructive) {
                        confirmingDeleteModel = true
                    }
                    .accessibilityIdentifier("mac_delete_model_button")
                }

            case let .failed(message):
                Text(message)
                    .font(.callout)
                    .foregroundStyle(colors.error)
                hfTokenField
                HStack {
                    Button("Retry Download") {
                        Task { await downloadModel() }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("mac_retry_model_button")
                    Spacer()
                }
            }
        } header: {
            Text("On-Device Embedding Model")
        } footer: {
            Text("EmbeddingGemma computes bookmark vectors locally on this Mac. Because the model is gated under the Gemma license, a free Hugging Face token from huggingface.co/settings/tokens may be required on first download. Tokens are stored only in Keychain.")
        }
    }

    @ViewBuilder
    private var hfTokenField: some View {
        SecureField(
            hasSavedHfToken ? "Hugging Face token (optional — saved token in Keychain)" : "Hugging Face token (optional)",
            text: $hfTokenInput
        )
        .autocorrectionDisabled(true)
        .accessibilityIdentifier("mac_hf_token_input")
    }

    // MARK: - Library Indexing

    private var indexingSection: some View {
        Section {
            LabeledContent("Indexed Bookmarks") {
                if !isSignedIn {
                    Text("Sign in with X first")
                        .foregroundStyle(colors.onSurfaceVariant)
                } else {
                    Text("\(indexedCount) of \(totalCount)")
                        .foregroundStyle(colors.onSurface)
                }
            }

            if isIndexing {
                VStack(alignment: .leading, spacing: 6) {
                    Text(indexProgress.total > 0
                         ? "Indexing \(indexProgress.completed) of \(indexProgress.total)…"
                         : "Preparing on-device index…")
                        .font(.callout)
                        .foregroundStyle(colors.onSurface)
                    if indexProgress.total > 0 {
                        ProgressView(
                            value: Double(min(indexProgress.completed, indexProgress.total)),
                            total: Double(indexProgress.total)
                        )
                        .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
            }

            if let indexMessage {
                Text(indexMessage)
                    .font(.caption)
                    .foregroundStyle(indexMessageIsError ? colors.error : colors.onSurfaceVariant)
            }

            HStack {
                Button(isIndexing ? "Indexing…" : "Index Bookmarks") {
                    startIndexing()
                }
                .buttonStyle(.borderedProminent)
                .disabled(isIndexing || !isSignedIn || modelState != .ready || totalCount == 0)
                .accessibilityIdentifier("mac_index_bookmarks_button")

                if isIndexing {
                    Button("Cancel") {
                        indexTask?.cancel()
                    }
                }

                Spacer()

                Button("Refresh") {
                    Task { await refreshIndexCounts() }
                }
                .disabled(isIndexing)
            }
        } header: {
            Text("Library Indexing")
        } footer: {
            Text("Indexing runs strictly on this Mac through EmbeddingGemma with no cloud fallback. Download the model above before indexing.")
        }
    }

    // MARK: - Actions

    private func loadState() async {
        let storedKey = await environment.tokenStore.getXaiKey()
        XaiKeyStore.setRuntimeKey(storedKey)
        xaiKeyConfigured = environment.xaiKeyStore.isConfigured()

        let savedHf = await environment.tokenStore.getHuggingFaceToken()
        hasSavedHfToken = !(savedHf?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        switch environment.embeddingModelManager.state {
        case .downloading, .failed:
            break
        case .absent, .ready:
            environment.embeddingModelManager.refresh()
        }

        await refreshIndexCounts()
    }

    private func saveXaiKey() async {
        let trimmed = trimmedXaiKeyInput
        guard !trimmed.isEmpty else { return }
        do {
            try await environment.tokenStore.saveXaiKey(trimmed)
        } catch {
            // Keep the typed key so it can be saved again; nothing reached the Keychain.
            xaiKeyMessage = "Couldn't save the key. \(error.localizedDescription)"
            return
        }
        XaiKeyStore.setRuntimeKey(trimmed)
        xaiKeyInput = ""
        xaiKeyConfigured = environment.xaiKeyStore.isConfigured()
        xaiKeyMessage = "xAI API key saved to Keychain."
    }

    private func clearXaiKey() async {
        do {
            try await environment.tokenStore.saveXaiKey("")
        } catch {
            xaiKeyMessage = "Couldn't remove the key. \(error.localizedDescription)"
            return
        }
        XaiKeyStore.setRuntimeKey(nil)
        xaiKeyInput = ""
        xaiKeyConfigured = environment.xaiKeyStore.isConfigured()
        xaiKeyMessage = "xAI API key removed."
    }

    private func downloadModel() async {
        let succeeded = await environment.embeddingModelManager.download(overrideToken: hfTokenInput)
        if succeeded {
            hfTokenInput = ""
            let savedHf = await environment.tokenStore.getHuggingFaceToken()
            hasSavedHfToken = !(savedHf?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            await refreshIndexCounts()
        }
    }

    private func refreshIndexCounts() async {
        guard let userId = await environment.tokenStore.getUserId(), !userId.isEmpty else {
            isSignedIn = false
            indexedCount = 0
            totalCount = 0
            return
        }
        isSignedIn = true
        let all = await environment.bookmarkRepository.searchBookmarks(userId: userId, query: "")
        let embedded = await environment.bookmarkRepository.getBookmarksWithEmbeddings(userId: userId)
        totalCount = all.count
        indexedCount = embedded.count
    }

    private func consumePendingIndexRequestIfNeeded() {
        guard settingsNavigation.pendingIndexRequestID > handledIndexRequestID else { return }
        handledIndexRequestID = settingsNavigation.pendingIndexRequestID
        if modelState == .ready && !isIndexing && isSignedIn && totalCount > 0 {
            startIndexing()
        }
    }

    private func startIndexing() {
        guard !isIndexing else { return }
        guard isSignedIn else {
            indexMessage = "Sign in with X before indexing."
            indexMessageIsError = true
            return
        }
        guard modelState == .ready else {
            indexMessage = "Download the on-device model before indexing."
            indexMessageIsError = true
            return
        }

        isIndexing = true
        indexMessage = nil
        indexMessageIsError = false
        indexProgress.completed = 0
        indexProgress.total = 0

        let indexer = EmbeddingIndexer(
            onDeviceEmbeddingProvider: environment.onDeviceEmbeddingProvider,
            bookmarkRepository: environment.bookmarkRepository,
            tokenStore: environment.tokenStore
        )
        let progress = indexProgress

        indexTask = Task {
            defer {
                isIndexing = false
                indexTask = nil
            }
            var totalIndexedThisRun = 0
            while !Task.isCancelled {
                let beforeCount = indexedCount
                let result = await indexer.run(
                    includeUnanalyzed: true,
                    isStopped: { Task.isCancelled },
                    onProgress: { completed, total in
                        Task { @MainActor in
                            progress.completed = completed + 1
                            progress.total = total
                        }
                    }
                )
                await refreshIndexCounts()
                let afterCount = indexedCount
                totalIndexedThisRun += max(0, afterCount - beforeCount)

                switch result {
                case .retry:
                    if afterCount <= beforeCount {
                        if let error = environment.onDeviceEmbeddingProvider.lastError {
                            indexMessage = error
                            indexMessageIsError = true
                        } else {
                            indexMessage = "Indexing paused with \(indexedCount) of \(totalCount) bookmarks indexed."
                            indexMessageIsError = true
                        }
                        return
                    }
                    continue
                case .success:
                    if totalIndexedThisRun > 0 {
                        indexMessage = "Indexed \(MacDeskLibrary.counted(totalIndexedThisRun, "bookmark"))."
                        indexMessageIsError = false
                    } else if indexedCount >= totalCount {
                        indexMessage = "All bookmarks are already indexed."
                        indexMessageIsError = false
                    } else if let error = environment.onDeviceEmbeddingProvider.lastError {
                        indexMessage = error
                        indexMessageIsError = true
                    } else {
                        indexMessage = "No additional bookmarks were indexed."
                        indexMessageIsError = false
                    }
                    return
                case .failure:
                    indexMessage = environment.onDeviceEmbeddingProvider.lastError ?? "On-device indexing failed."
                    indexMessageIsError = true
                    return
                }
            }
            if Task.isCancelled {
                indexMessage = "Indexing cancelled."
                indexMessageIsError = false
            }
        }
    }
}
