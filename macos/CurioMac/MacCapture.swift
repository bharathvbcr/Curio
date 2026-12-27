import AppKit
import SwiftUI
import Synchronization

struct MacMenuBarCapture: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var recent: [Bookmark] = []
    @State private var note: String?

    var body: some View {
        Button("Save Clipboard Link") { Task { await saveClipboard() } }
        if let note {
            Text(note)
        }
        Divider()
        if recent.isEmpty {
            Text("No recent saves")
        } else {
            ForEach(recent.prefix(5)) { bookmark in
                Button(MacDeskLibrary.title(bookmark)) { open(bookmark) }
            }
        }
        Divider()
        Button("Open Curio") {
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.windows.first(where: { $0.canBecomeMain }) { window.makeKeyAndOrderFront(nil) }
        }
        .task { await loadRecent() }
    }

    private func saveClipboard() async {
        note = nil
        guard let userId = await environment.tokenStore.getUserId(), !userId.isEmpty else {
            recent = []
            note = "Sign in to Curio to save."
            return
        }
        // The menu opened with whatever was saved then; the desk may have added the link since.
        recent = await environment.bookmarkRepository.searchBookmarks(userId: userId, query: "")
        switch MacDeskLibrary.clipboardDecision(NSPasteboard.general.string(forType: .string), recent: recent) {
        case .empty:
            note = "The clipboard has no text to save."
        case .tooLong:
            note = "The clipboard text is over \(MacDeskLibrary.maxNewBookmarkLength) characters."
        case let .alreadySaved(id):
            if let match = recent.first(where: { $0.id == id }) {
                recent = [match] + recent.filter { $0.id != id }
            }
            note = "That link is already saved."
        case let .save(text):
            do {
                recent.insert(try await environment.bookmarkRepository.addBookmark(userId: userId, text: text), at: 0)
            } catch {
                let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                note = message.isEmpty ? "Couldn’t save the clipboard." : message
            }
        }
    }

    private func loadRecent() async {
        guard let userId = await environment.tokenStore.getUserId(), !userId.isEmpty else {
            // Signing out removes this account's rows, so the menu must not keep showing them.
            recent = []
            note = nil
            return
        }
        recent = await environment.bookmarkRepository.searchBookmarks(userId: userId, query: "")
    }

    private func open(_ bookmark: Bookmark) {
        CurioFormat.openUrl(MacDeskLibrary.link(bookmark))
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// One Reindex at a time. `begin` flips the flag with no await so a second button task,
/// which cannot run until the first suspends, sees it and does not start another pipeline.
final class LibraryReindexFlight: @unchecked Sendable {
    private let inFlight = Mutex(false)

    func begin() -> Bool {
        inFlight.withLock { flying in
            if flying { return false }
            flying = true
            return true
        }
    }

    func end() {
        inFlight.withLock { $0 = false }
    }

    var isInFlight: Bool { inFlight.withLock { $0 } }
}

/// Runs one library update. The flight flag is set before `userId` is awaited and cleared when
/// this function returns, including when the task is cancelled.
@MainActor
func runLibraryReindex(
    flight: LibraryReindexFlight,
    userId: @MainActor () async -> String?,
    note: @MainActor (String) -> Void,
    pipeline: @MainActor (String) async -> LibraryPipelineReport
) async {
    guard flight.begin() else { return }
    defer { flight.end() }
    guard let userId = await userId() else { return }
    note("Reindexing…")
    let report = await pipeline(userId)
    note(report.subtitle)
}

struct MacIntelligenceSettings: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(MacSettingsNavigation.self) private var settingsNavigation
    @Environment(\.curioColors) private var colors
    @AppStorage(MacHotKeyController.preferenceKey) private var hotkey = false
    @State private var reindexNote = ""
    @State private var reindexFlight = LibraryReindexFlight()

    private var modelLine: String {
        switch environment.embeddingModelManager.state {
        case .absent: return "Not installed"
        case .ready: return "Installed"
        case .downloading(let fraction, let label):
            return "\(label) — \(Int(fraction * 100))%"
        case .failed(let message): return message
        }
    }

    var body: some View {
        Form {
            Section("On-device model") {
                Text(modelLine)
                if case let .downloading(fraction, _) = environment.embeddingModelManager.state {
                    ProgressView(value: fraction)
                }
                if !reindexNote.isEmpty {
                    Text(reindexNote).font(.caption)
                }
                // Downloading lives in Research & AI, next to the token the gated model can need.
                Button("Manage model…") { settingsNavigation.select(.research) }
                Button("Reindex") { Task { await reindex() } }
                Button("Apply all space rules") { Task { await applyRules() } }
            }
            Section("Quick capture") {
                Toggle("Save clipboard with ⌥⌘V", isOn: $hotkey)
                if let lastError = MacHotKeyController.shared.lastError {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(colors.error)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 580)
        .frame(minHeight: 520)
        .padding(.vertical, 8)
        .onChange(of: hotkey) { _, enabled in
            MacHotKeyController.shared.setEnabled(enabled)
        }
    }

    private func reindex() async {
        await runLibraryReindex(
            flight: reindexFlight,
            userId: { await environment.tokenStore.getUserId() },
            note: { reindexNote = $0 }
        ) { userId in
            let bookmarks = await environment.bookmarkRepository.searchBookmarks(userId: userId, query: "")
            return await LibraryPipeline.run(
                userId: userId,
                repository: environment.bookmarkRepository,
                bookmarks: bookmarks,
                resolve: { await environment.sourceResolver.resolve(text: $0.text, url: $0.url) },
                embed: { await environment.embeddingProvider.embedDocument($0) },
                modelReady: environment.embeddingProvider.isOnDevice(),
                cloudKeySet: environment.xaiKeyStore.isConfigured(),
                limit: 200
            )
        }
    }

    private func applyRules() async {
        guard let userId = await environment.tokenStore.getUserId() else { return }
        _ = await environment.bookmarkRepository.applyRulesToLibrary(userId: userId)
    }
}
