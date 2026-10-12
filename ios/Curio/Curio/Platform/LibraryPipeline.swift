import Foundation

struct LibraryPipelineReport: Equatable, Sendable {
    var resolved: Int = 0
    var embedded: Int = 0
    var filed: Int = 0
    var cancelled: Bool = false
    var modelMissing: Bool = false
    var keyMissing: Bool = false
    var failures: Int = 0
    var stage: String = ""

    var subtitle: String {
        if cancelled { return "Library update cancelled." }
        var parts: [String] = []
        if resolved > 0 { parts.append("\(resolved) sources") }
        if embedded > 0 { parts.append("\(embedded) embeddings") }
        if filed > 0 { parts.append("\(filed) filed") }
        if parts.isEmpty { return stage.isEmpty ? "Library is up to date." : stage }
        return parts.joined(separator: " · ")
    }
}

/// One owner for the work that used to live only inside the iOS bookmark view model:
/// resolve sources, embed what is missing, apply smart-space rules, organize, and exact-source merge.
enum LibraryPipeline {
    static func run(
        userId: String,
        repository: BookmarkRepository,
        bookmarks: [Bookmark],
        resolve: @escaping @Sendable (Bookmark) async -> SourceInfo?,
        embed: @escaping @Sendable (Bookmark) async -> [Float]?,
        modelReady: Bool,
        cloudKeySet: Bool,
        limit: Int = 25,
        onStage: (@Sendable (String) -> Void)? = nil
    ) async -> LibraryPipelineReport {
        var report = LibraryPipelineReport()
        var live = bookmarks
        let cap = max(0, limit)
        do {
            try Task.checkCancellation()
            onStage?("Resolving sources")
            report.stage = "Resolving sources"
            let unresolved = live.filter { $0.sourceType == nil && nonempty($0.url) }
            for bookmark in unresolved.prefix(cap) {
                try Task.checkCancellation()
                guard let info = await resolve(bookmark) else { continue }
                if let existing = live.first(where: { $0.id != bookmark.id && $0.sourceId == info.sourceId }) {
                    _ = await repository.mergeDuplicates(keeperId: existing.id, duplicateIds: [bookmark.id])
                    live.removeAll { $0.id == bookmark.id }
                } else {
                    await repository.updateSourceInfo(
                        id: bookmark.id,
                        sourceType: info.sourceType,
                        sourceId: info.sourceId,
                        sourceTitle: info.sourceTitle,
                        sourceAuthors: info.sourceAuthors,
                        sourceAbstract: info.sourceAbstract,
                        sourceExtra: info.sourceExtra
                    )
                }
                report.resolved += 1
            }

            try Task.checkCancellation()
            if !modelReady && !cloudKeySet {
                report.modelMissing = !modelReady
                report.keyMissing = !cloudKeySet
                report.stage = "On-device model is not installed"
            } else {
                onStage?("Embedding")
                report.stage = "Embedding"
                let pending = await repository.getAllUnembedded(userId: userId)
                for bookmark in pending.prefix(cap) {
                    try Task.checkCancellation()
                    guard let vector = await embed(bookmark) else {
                        report.failures += 1
                        continue
                    }
                    await repository.updateEmbedding(id: bookmark.id, embedding: VectorSearch.floatArrayToData(vector))
                    report.embedded += 1
                }
            }

            try Task.checkCancellation()
            onStage?("Applying space rules")
            report.stage = "Applying space rules"
            report.filed = await repository.applyRulesToLibrary(userId: userId)
            try Task.checkCancellation()
            onStage?("Organizing")
            _ = await repository.organizeByEmbedding(userId: userId)
            try Task.checkCancellation()
            onStage?("Merging exact sources")
            await repository.deduplicateBySource(userId: userId)
            report.stage = report.subtitle
        } catch is CancellationError {
            report.cancelled = true
        } catch {
            report.failures += 1
            report.stage = "Library update stopped"
        }
        return report
    }

    private static func nonempty(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
