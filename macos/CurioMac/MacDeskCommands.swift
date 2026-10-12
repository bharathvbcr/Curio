import SwiftUI

/// Menu actions for the focused desk window. The login screen publishes nothing,
/// so Library commands stay disabled until someone is signed in.
struct MacDeskCommands {
    var selectionCount: Int
    var canOpen: Bool
    var canExport: Bool
    var isSyncing: Bool
    var sort: DeskSort
    var sync: @MainActor () -> Void
    var loadOlder: @MainActor () -> Void
    var newBookmark: @MainActor () -> Void
    var openLink: @MainActor () -> Void
    var toggleFavorite: @MainActor () -> Void
    var toggleLater: @MainActor () -> Void
    var deleteBookmark: @MainActor () -> Void
    var copyBibtex: @MainActor () -> Void
    var copyLinks: @MainActor () -> Void
    var export: @MainActor (DeskExportFormat) -> Void
    var setSort: @MainActor (DeskSort) -> Void
    var newSpace: @MainActor () -> Void
    var research: @MainActor () -> Void
    var moveToSpace: @MainActor (Int) -> Void
    var openPalette: @MainActor () -> Void
    var signOut: @MainActor () -> Void
}

private struct MacDeskCommandsKey: FocusedValueKey {
    typealias Value = MacDeskCommands
}

extension FocusedValues {
    var macDeskCommands: MacDeskCommands? {
        get { self[MacDeskCommandsKey.self] }
        set { self[MacDeskCommandsKey.self] = newValue }
    }
}

struct DeskActionSpec: Identifiable {
    var id: String
    var title: String
    var group: String
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    var destructive = false
    var isEnabled: @MainActor (MacDeskCommands) -> Bool
    var isCurrent: @MainActor (MacDeskCommands) -> Bool = { _ in false }
    var perform: @MainActor (MacDeskCommands) -> Void
}

/// The only list of desk commands. The menu bar and the command palette both read it.
enum DeskActionTable {
    @MainActor
    static func actions(for desk: MacDeskCommands) -> [DeskActionSpec] {
        var actions: [DeskActionSpec] = [
            spec("new-bookmark", "New Bookmark…", "new", "n", .command, { $0.newBookmark() }, enabled: { $0.present }),
            spec("new-space", "New Space…", "new", "n", [.command, .shift], { $0.newSpace() }, enabled: { $0.present }),
            spec("sync", "Sync from X", "library", "r", .command, { $0.sync() }, enabled: { $0.present && !$0.isSyncing }),
            spec("older", "Load Older from X", "library", "r", [.command, .shift], { $0.loadOlder() }, enabled: { $0.present && !$0.isSyncing }),
            spec("open", "Open Link", "library", "o", .command, { $0.openLink() }, enabled: { $0.canOpen }),
            spec("links", "Copy Links", "library", "c", [.command, .option], { $0.copyLinks() }, enabled: { $0.selectionCount > 0 }),
            spec("bibtex", "Copy BibTeX Citation", "library", "c", [.command, .shift], { $0.copyBibtex() }, enabled: { $0.selectionCount > 0 }),
            spec("star", "Star", "library", "s", [.command, .shift], { $0.toggleFavorite() }, enabled: { $0.selectionCount > 0 }),
            spec("later", "Read Later", "library", "l", [.command, .shift], { $0.toggleLater() }, enabled: { $0.selectionCount > 0 }),
            spec("delete", desk.selectionCount > 1 ? "Delete Bookmarks…" : "Delete Bookmark…", "library", .delete, .command, { $0.deleteBookmark() }, enabled: { $0.selectionCount > 0 }, destructive: true),
            spec("research", "Research", "library", "r", [.command, .option], { $0.research() }, enabled: { $0.present }),
            spec("palette", "Command Palette", "library", "k", .command, { $0.openPalette() }, enabled: { $0.present }),
            spec("sign-out", "Sign Out", "library", nil, .command, { $0.signOut() }, enabled: { $0.present })
        ]
        for format in DeskExportFormat.allCases {
            actions.append(spec(
                "export-\(format.rawValue)", "Export \(format.label)", "export", nil, .command,
                { $0.export(format) },
                enabled: { $0.canExport }
            ))
        }
        for sort in DeskSort.allCases {
            actions.append(spec(
                "sort-\(sort.rawValue)", sort.label, "sort", nil, .command,
                { $0.setSort(sort) },
                enabled: { $0.present },
                current: { $0.sort == sort }
            ))
        }
        for index in 0..<9 {
            let number = index + 1
            actions.append(spec(
                "space-\(number)", "Move to Space \(number)", "move",
                KeyEquivalent(Character("\(number)")), .control,
                { $0.moveToSpace(index) },
                enabled: { $0.selectionCount > 0 }
            ))
        }
        return actions
    }

    private static func spec(
        _ id: String,
        _ title: String,
        _ group: String,
        _ key: KeyEquivalent?,
        _ modifiers: EventModifiers,
        _ perform: @escaping @MainActor (MacDeskCommands) -> Void,
        enabled: @escaping @MainActor (MacDeskCommands) -> Bool,
        current: @escaping @MainActor (MacDeskCommands) -> Bool = { _ in false },
        destructive: Bool = false
    ) -> DeskActionSpec {
        DeskActionSpec(
            id: id, title: title, group: group, key: key, modifiers: modifiers, destructive: destructive,
            isEnabled: enabled, isCurrent: current, perform: perform
        )
    }

    private static func spec(
        _ id: String,
        _ title: String,
        _ group: String,
        _ character: Character,
        _ modifiers: EventModifiers,
        _ perform: @escaping @MainActor (MacDeskCommands) -> Void,
        enabled: @escaping @MainActor (MacDeskCommands) -> Bool
    ) -> DeskActionSpec {
        spec(id, title, group, KeyEquivalent(character), modifiers, perform, enabled: enabled)
    }
}

private extension MacDeskCommands {
    var present: Bool { true }
}

struct MacDeskMenuCommands: Commands {
    @FocusedValue(\.macDeskCommands) private var desk

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            actionButtons(group: "new")
        }
        CommandGroup(after: .importExport) {
            Menu("Export") { actionButtons(group: "export") }
                .disabled(desk?.canExport != true)
        }
        CommandGroup(after: .toolbar) {
            Menu("Sort By") {
                actionButtons(group: "sort")
            }
            .disabled(desk == nil)
        }
        CommandMenu("Library") {
            actionButtons(group: "library")
            Divider()
            actionButtons(group: "move")
        }
    }

    @ViewBuilder
    private func actionButtons(group: String) -> some View {
        let rows = desk.map { DeskActionTable.actions(for: $0).filter { $0.group == group } } ?? []
        ForEach(rows) { action in
            Button(role: action.destructive ? .destructive : nil) {
                if let desk { action.perform(desk) }
            } label: {
                if action.isCurrent(desk ?? emptyCommands) {
                    Label(action.title, systemImage: "checkmark")
                } else {
                    Text(action.title)
                }
            }
            .disabled(desk == nil || action.isEnabled(desk!) == false)
            .modifier(ShortcutModifier(key: action.key, modifiers: action.modifiers))
        }
    }

    private var emptyCommands: MacDeskCommands {
        MacDeskCommands(
            selectionCount: 0, canOpen: false, canExport: false, isSyncing: false, sort: .added,
            sync: {}, loadOlder: {}, newBookmark: {}, openLink: {}, toggleFavorite: {}, toggleLater: {},
            deleteBookmark: {}, copyBibtex: {}, copyLinks: {}, export: { _ in }, setSort: { _ in },
            newSpace: {}, research: {}, moveToSpace: { _ in }, openPalette: {}, signOut: {}
        )
    }
}

private struct ShortcutModifier: ViewModifier {
    var key: KeyEquivalent?
    var modifiers: EventModifiers
    func body(content: Content) -> some View {
        if let key {
            content.keyboardShortcut(key, modifiers: modifiers)
        } else {
            content
        }
    }
}

struct DeskCommandPalette: View {
    let commands: MacDeskCommands
    let spaces: [Space]
    let bookmarks: [Bookmark]
    let onJumpSpace: (Space) -> Void
    let onJumpBookmark: (Bookmark) -> Void
    let onClose: () -> Void

    @State private var query = ""
    @Environment(\.curioColors) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Jump or run a command", text: $query)
                .textFieldStyle(.roundedBorder)
            List {
                Section("Commands") {
                    ForEach(filteredActions) { action in
                        Button(action.title) {
                            action.perform(commands)
                            if action.id != "palette" { onClose() }
                        }
                        .disabled(!action.isEnabled(commands))
                    }
                }
                if !filteredSpaces.isEmpty {
                    Section("Spaces") {
                        ForEach(filteredSpaces) { space in
                            Button(space.name) { onJumpSpace(space); onClose() }
                        }
                    }
                }
                if !filteredBookmarks.isEmpty {
                    Section("Bookmarks") {
                        ForEach(filteredBookmarks) { bookmark in
                            Button(MacDeskLibrary.title(bookmark)) { onJumpBookmark(bookmark); onClose() }
                        }
                    }
                }
            }
            .frame(minHeight: 280)
        }
        .padding(16)
        .frame(width: 480)
    }

    private var needle: String { query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    private var filteredActions: [DeskActionSpec] {
        DeskActionTable.actions(for: commands).filter { action in
            needle.isEmpty || action.title.lowercased().contains(needle)
        }
    }

    private var filteredSpaces: [Space] {
        spaces.filter { needle.isEmpty || $0.name.lowercased().contains(needle) }.prefix(8).map { $0 }
    }

    private var filteredBookmarks: [Bookmark] {
        bookmarks.filter { bookmark in
            needle.isEmpty || MacDeskLibrary.title(bookmark).lowercased().contains(needle)
        }.prefix(8).map { $0 }
    }
}
