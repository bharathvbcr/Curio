import Foundation
import Testing
@testable import Curio

/// "Exact" is the only duplicate class the desk merges without review, so it has to mean one
/// source, not "some edge in the group scored 1".
@Suite struct DuplicateExactnessTests {
    private static let longText = "the quick brown fox jumps over the lazy dog while a curious cat watches from the fence and a bird sings loudly above everything near the old barn today"

    private func report(_ marks: [Bookmark]) -> DuplicateReport {
        DuplicateDetector.detect(marks.map { DuplicateItem(bookmark: $0, embedding: nil) })
    }

    @Test func transitiveChainWithAWeakLinkIsNotExact() throws {
        let a = Bookmark(id: "a", text: "alpha notes about gardens", createdAt: 1, userId: "u",
                         sourceType: .ARXIV, sourceId: "2401.00001")
        let b = Bookmark(id: "b", text: Self.longText, createdAt: 2, userId: "u",
                         sourceType: .ARXIV, sourceId: "2401.00001")
        let c = Bookmark(id: "c", text: Self.longText + " again", createdAt: 3, userId: "u")
        let cluster = try #require(report([a, b, c]).clusters.first)
        #expect(cluster.memberIds == ["a", "b", "c"])
        #expect(cluster.weakestLink < 0.999)
        #expect(cluster.weakestLink >= 0.8)
        #expect(cluster.isExact == false)
    }

    @Test func twoTweetsLinkingTheSameArticleAreNearNotExact() throws {
        let a = Bookmark(id: "a", text: "great read on compilers", createdAt: 1, userId: "u",
                         url: "https://blog.example.com/post?utm_source=x")
        let b = Bookmark(id: "b", text: "you should see this scheduler writeup", createdAt: 2, userId: "u",
                         url: "https://blog.example.com/post")
        let cluster = try #require(report([a, b]).clusters.first)
        #expect(cluster.reasons.contains { $0.detail == "Same link" })
        #expect(cluster.score >= 0.9)
        #expect(cluster.score < 0.999)
        #expect(cluster.isExact == false)
    }

    @Test func sameLinkPlusOtherWeakSignalsStillDoesNotReachExact() throws {
        let a = Bookmark(id: "a", text: Self.longText, createdAt: 1, userId: "u",
                         url: "https://blog.example.com/post")
        let b = Bookmark(id: "b", text: Self.longText + " again", createdAt: 2, userId: "u",
                         url: "https://blog.example.com/post")
        let cluster = try #require(report([a, b]).clusters.first)
        #expect(cluster.reasons.map(\.signal).contains("text"))
        #expect(cluster.isExact == false)
        #expect(cluster.score < 0.999)
    }

    /// Distinct one-hot embeddings: dissimilar (no semantic signal) but present, so the detector's
    /// exhaustive embedded pass compares every pair, the way a real embedded library is examined.
    private func embeddedReport(_ marks: [Bookmark]) -> DuplicateReport {
        DuplicateDetector.detect(marks.enumerated().map { index, mark in
            var vector = [Float](repeating: 0, count: 8)
            vector[index % 8] = 1
            return DuplicateItem(bookmark: mark, embedding: vector)
        })
    }

    @Test func aQuoteTweetAndItsOriginalAreNearNotExact() throws {
        // The quote's expanded link is the original's permalink; merging would drop the quoter's text.
        let original = Bookmark(id: "1790000000001", text: "original thoughts on schedulers", createdAt: 1, userId: "u")
        let quote = Bookmark(id: "1790000000002", text: "strong disagree, here is why", createdAt: 2, userId: "u",
                             url: "https://x.com/someone/status/1790000000001")
        let cluster = try #require(embeddedReport([original, quote]).clusters.first)
        #expect(cluster.memberIds == ["1790000000001", "1790000000002"])
        #expect(cluster.reasons.contains { $0.signal == "quote" })
        #expect(cluster.score < 0.999)
        #expect(cluster.isExact == false)
    }

    @Test func aChainOfQuotesNeverReadsAsOneExactCluster() throws {
        let a = Bookmark(id: "1790000000011", text: "first take", createdAt: 1, userId: "u")
        let b = Bookmark(id: "1790000000012", text: "replying to the first take", createdAt: 2, userId: "u",
                         url: "https://x.com/one/status/1790000000011")
        let c = Bookmark(id: "1790000000013", text: "a third angle on the reply", createdAt: 3, userId: "u",
                         url: "https://x.com/two/status/1790000000012")
        let clusters = embeddedReport([a, b, c]).clusters
        #expect(!clusters.isEmpty)
        for cluster in clusters {
            #expect(cluster.isExact == false)
        }
    }

    @Test func identicalShortTextWithoutAnIdentityIsNotExact() throws {
        let a = Bookmark(id: "a", text: "tiny words three four five", createdAt: 1, userId: "u")
        let b = Bookmark(id: "b", text: "tiny words three four five", createdAt: 2, userId: "u")
        let cluster = try #require(report([a, b]).clusters.first)
        #expect(cluster.score < 0.999)
        #expect(cluster.isExact == false)
    }

    @Test func sameSourceTypeAndIdIsExact() throws {
        let a = Bookmark(id: "a", text: "first tweet about the paper", createdAt: 1, userId: "u",
                         sourceType: .ARXIV, sourceId: "2401.00001")
        let b = Bookmark(id: "b", text: "totally different words here", createdAt: 2, userId: "u",
                         sourceType: .ARXIV, sourceId: " 2401.00001 ")
        let cluster = try #require(report([a, b]).clusters.first)
        #expect(cluster.isExact)
        #expect(cluster.score == 1)
    }

    @Test func repostOfTheSamePostStaysExact() throws {
        let a = Bookmark(id: "a", text: "RT @someone: " + Self.longText, createdAt: 1, userId: "u")
        let b = Bookmark(id: "b", text: Self.longText, createdAt: 2, userId: "u")
        let cluster = try #require(report([a, b]).clusters.first)
        #expect(cluster.isExact)
    }

    @Test func githubAndHuggingFaceSharingAnIdAreNotClustered() {
        let gh = Bookmark(id: "gh", text: "repo launch announcement", createdAt: 1, userId: "u",
                          url: "https://github.com/acme/widget", sourceType: .GITHUB, sourceId: "acme/widget")
        let hf = Bookmark(id: "hf", text: "model weights released today", createdAt: 2, userId: "u",
                          url: "https://huggingface.co/acme/widget", sourceType: .HUGGING_FACE, sourceId: "acme/widget")
        #expect(report([gh, hf]).clusters.isEmpty)
    }

    @Test func huggingFaceDatasetAndModelSharingAnIdAreNotClustered() {
        let model = Bookmark(id: "m", text: "model weights released today", createdAt: 1, userId: "u",
                             url: "https://huggingface.co/acme/widget", sourceType: .HUGGING_FACE, sourceId: "acme/widget")
        let dataset = Bookmark(id: "d", text: "new corpus for training", createdAt: 2, userId: "u",
                               url: "https://huggingface.co/datasets/acme/widget", sourceType: .HUGGING_FACE, sourceId: "acme/widget")
        #expect(report([model, dataset]).clusters.isEmpty)
    }

    @Test func blankSourceIdsNeverLinkBookmarks() {
        let a = Bookmark(id: "a", text: "alpha notes about gardens", createdAt: 1, userId: "u",
                         sourceType: .ARXIV, sourceId: "  ")
        let b = Bookmark(id: "b", text: "unrelated sentence about rockets", createdAt: 2, userId: "u",
                         sourceType: .ARXIV, sourceId: "  ")
        #expect(report([a, b]).clusters.isEmpty)
    }
}
