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

    /// Posts under three words have no shingles. They must not share an empty minhash bucket.
    @Test func postsUnderThreeWordsDoNotSpendTheComparisonBudget() {
        let marks = (0..<20).map { index -> Bookmark in
            let text = ["", "hi", "two words"][index % 3]
            return Bookmark(id: String(format: "s%03d", index), text: text, createdAt: Int64(index), userId: "u")
        }
        let result = DuplicateDetector.detect(marks.map { DuplicateItem(bookmark: $0, embedding: nil) }, options: fixedClock())
        #expect(result.examinedPairs == 0)
        #expect(result.clusters.isEmpty)
        #expect(result.cutShort == false)
    }

    @Test func shortPostsLeaveRoomForALongNearDuplicate() throws {
        let result = DuplicateDetector.detect(shortsPlusLongPair(), options: tightComparisonBudget())
        #expect(result.examinedPairs == 1)
        #expect(result.examinedPairs < 190)
        #expect(result.cutShort == false)
        let cluster = try #require(result.clusters.first { $0.memberIds == ["z-long-a", "z-long-b"] })
        #expect(cluster.memberIds == ["z-long-a", "z-long-b"])
    }

    @Test func detectIsStableAcrossTwoRuns() {
        let items = shortsPlusLongPair()
        let options = tightComparisonBudget()
        let first = DuplicateDetector.detect(items, options: options)
        let second = DuplicateDetector.detect(items, options: options)
        #expect(first == second)
        #expect(first.clusters.isEmpty == false)
    }

    @Test func twoShortPostsWithTheSameSourceAreStillExact() throws {
        let a = Bookmark(id: "a", text: "hi", createdAt: 1, userId: "u", sourceType: .ARXIV, sourceId: "2401.9")
        let b = Bookmark(id: "b", text: "yo", createdAt: 2, userId: "u", sourceType: .ARXIV, sourceId: "2401.9")
        let result = report([a, b])
        let cluster = try #require(result.clusters.first)
        #expect(cluster.isExact)
        #expect(result.examinedPairs == 1)
    }

    @Test func threeWordPostsStillShareAMinhashBucket() throws {
        let a = Bookmark(id: "a", text: "alpha beta gamma", createdAt: 1, userId: "u")
        let b = Bookmark(id: "b", text: "alpha beta gamma", createdAt: 2, userId: "u")
        let result = report([a, b])
        #expect(result.examinedPairs == 1)
        #expect(result.clusters.count == 1)
        #expect(result.clusters.first?.isExact == false)
    }

    /// Above `exhaustiveCap` a cross-host quote is not reported unless source, normalized URL,
    /// or minhash also pairs them. A quote is never an exact merge: linking it can chain
    /// unrelated posts, and past the cap the embedding pass only searches inside one host.
    @Test func crossHostQuoteAboveExhaustiveCapIsNotClustered() {
        let originalId = "qorig1790009001"
        let quoteId = "qresp1790009002"
        var marks: [Bookmark] = (0..<199).map { index in
            Bookmark(
                id: String(format: "fill%04d", index),
                text: "x",
                createdAt: Int64(index),
                userId: "u",
                url: "https://h\(index).example/item/\(index)"
            )
        }
        marks.append(Bookmark(
            id: originalId, text: "yo", createdAt: 1_000, userId: "u",
            url: "https://alpha.test/only"
        ))
        marks.append(Bookmark(
            id: quoteId, text: "no", createdAt: 1_001, userId: "u",
            url: "https://beta.test/status/\(originalId)"
        ))
        let items = marks.enumerated().map { index, mark in
            var vector = [Float](repeating: 0, count: marks.count)
            vector[index] = 1
            return DuplicateItem(bookmark: mark, embedding: vector)
        }
        var options = fixedClock()
        options.exhaustiveCap = 200
        let result = DuplicateDetector.detect(items, options: options)
        #expect(marks.count == 201)
        #expect(result.clusters.contains { cluster in
            cluster.memberIds.contains(originalId) && cluster.memberIds.contains(quoteId)
        } == false)
        #expect(result.examinedPairs == 0)
    }

    /// Under three words, in every shape that still produces no shingles. A crowd of them must
    /// not share a bucket with each other.
    @Test func fewerThanThreeWordsNeverExamineEachOther() {
        let samples = [
            "",
            "   \n\t",
            "!!! ... ???",
            "\u{200B}\u{200B}",
            "\u{0301}\u{0301}\u{0301}",
            "👍🔥✨",
            "Hello",
            "ok 🔥",
            "１２３４５６７８９",
            "999999",
            "hello, world",
            "one... two!!!",
            "café au",
            "e\u{0301} a",
            "123 456",
            "1 2",
            "\nRT @someone:",
        ]
        var crowd: [DuplicateItem] = []
        for (offset, text) in samples.enumerated() {
            let left = detectPair(text, text, tag: "b\(offset)")
            #expect(left.examinedPairs == 0, "under-three words were examined: \(text.debugDescription)")
            #expect(left.clusters.isEmpty)
            #expect(left.cutShort == false)
            crowd.append(contentsOf: pairItems(text, text, tag: "c\(offset)"))
        }
        let together = DuplicateDetector.detect(crowd.shuffledStable(), options: fixedClock())
        let reversed = DuplicateDetector.detect(Array(crowd.reversed()), options: fixedClock())
        #expect(together.examinedPairs == 0)
        #expect(together.clusters.isEmpty)
        #expect(together.cutShort == false)
        #expect(together == reversed)
    }

    @Test func threeWordBoundariesStillClusterOnce() throws {
        let pairs: [(String, String)] = [
            ("alpha beta gamma", "alpha beta gamma"),
            ("  Alpha,  BETA! gamma?  ", "alpha beta gamma"),
            ("one,two,three", "one two three"),
            ("café au lait", "CAFÉ AU LAIT"),
            ("cafe\u{0301} noir extra", "cafe\u{0301} noir extra"),
            ("hi 👍 there friend", "hi there friend"),
            ("１２３ ４５６ ７８９", "１２３ ４５６ ７８９"),
            ("1, 2, 3", "1 2 3"),
            ("123 456 789", "123 456 789"),
            ("a\nb\nc", "a b c"),
            ("½ ¼ ¾", "½ ¼ ¾"),
        ]
        for (offset, pair) in pairs.enumerated() {
            let result = detectPair(pair.0, pair.1, tag: "w\(offset)")
            #expect(result.examinedPairs == 1, "\(pair.0.debugDescription) vs \(pair.1.debugDescription)")
            #expect(result.clusters.count == 1)
            #expect(result.clusters.first?.isExact == false)
            #expect(result.cutShort == false)
        }
        let titled = Bookmark(id: "t-a", text: "gamma!", createdAt: 1, userId: "u", title: "Alpha, beta")
        let plain = Bookmark(id: "t-b", text: "alpha beta gamma", createdAt: 2, userId: "u")
        let fromTitle = DuplicateDetector.detect(
            [titled, plain].map { DuplicateItem(bookmark: $0, embedding: nil) },
            options: fixedClock()
        )
        #expect(fromTitle.examinedPairs == 1)
        #expect(fromTitle.clusters.count == 1)

        let viaSourceTitleA = Bookmark(
            id: "st-a", text: "hi", createdAt: 1, userId: "u", sourceTitle: Self.longText
        )
        let viaSourceTitleB = Bookmark(
            id: "st-b", text: "yo", createdAt: 2, userId: "u", sourceTitle: Self.longText + " again"
        )
        let fromSourceTitle = DuplicateDetector.detect(
            [viaSourceTitleA, viaSourceTitleB].map { DuplicateItem(bookmark: $0, embedding: nil) },
            options: fixedClock()
        )
        #expect(fromSourceTitle.examinedPairs == 1)
        let cluster = try #require(fromSourceTitle.clusters.first)
        #expect(cluster.memberIds == ["st-a", "st-b"])
    }

    @Test func twoShortPostsSharingANormalizedURLCostOnePair() throws {
        let fillers = (0..<12).map { index -> DuplicateItem in
            let text = ["", "hi", "two words", "👍", "café au"][index % 5]
            return DuplicateItem(
                bookmark: Bookmark(id: String(format: "f%02d", index), text: text, createdAt: Int64(index), userId: "u"),
                embedding: nil
            )
        }
        let left = DuplicateItem(
            bookmark: Bookmark(
                id: "u-a", text: "hi", createdAt: 1, userId: "u",
                url: "HTTPS://WWW.Example.com/path/?utm_source=x&fbclid=abc#frag"
            ),
            embedding: nil
        )
        let right = DuplicateItem(
            bookmark: Bookmark(
                id: "u-b", text: "yo", createdAt: 2, userId: "u",
                url: "https://example.com/path/"
            ),
            embedding: nil
        )
        let orders = [
            [left, right] + fillers,
            Array((fillers + [left, right]).reversed()),
            [right, fillers[0], left] + fillers.dropFirst(),
        ]
        let reports = orders.map { DuplicateDetector.detect($0, options: fixedClock()) }
        for report in reports {
            #expect(report.examinedPairs == 1)
            #expect(report.cutShort == false)
            let cluster = try #require(report.clusters.first)
            #expect(cluster.memberIds == ["u-a", "u-b"])
            #expect(cluster.isExact == false)
            #expect(cluster.reasons.contains { $0.signal == "link" })
        }
        #expect(reports[0] == reports[1])
        #expect(reports[0] == reports[2])
    }

    @Test func unrelatedShortPostsStayUnexaminedInAnyOrder() {
        let texts = ["", "hi", "two words", "👍🔥", "１２３４", "1 2", "café au", "\u{0301}", "url"]
        var items: [DuplicateItem] = []
        for (index, text) in texts.enumerated() {
            items.append(DuplicateItem(
                bookmark: Bookmark(id: String(format: "n%02d", index), text: text, createdAt: Int64(100 - index), userId: "u"),
                embedding: nil
            ))
            items.append(DuplicateItem(
                bookmark: Bookmark(id: String(format: "m%02d", index), text: text, createdAt: Int64(index), userId: "u", url: " "),
                embedding: nil
            ))
        }
        let orders = [items, Array(items.reversed()), items.shuffledStable()]
        let reports = orders.map { DuplicateDetector.detect($0, options: fixedClock()) }
        for report in reports {
            #expect(report.examinedPairs == 0)
            #expect(report.clusters.isEmpty)
            #expect(report.cutShort == false)
        }
        #expect(reports[0] == reports[1])
        #expect(reports[0] == reports[2])
    }

    /// Short ids sit before, between, and after the long ids. Each long pair costs one comparison,
    /// so a budget of 2 is enough for both when shorts never enter a band.
    @Test func twoLongPairsBothFitUnderATwoComparisonBudget() throws {
        let shorts = shortLibrary(count: 24)
        let longs = twoLongPairs()
        var bareOptions = fixedClock()
        bareOptions.maxComparisons = 2
        var crowdedOptions = bareOptions
        let bare = DuplicateDetector.detect(longs, options: bareOptions)
        let crowded = DuplicateDetector.detect(shorts + longs, options: crowdedOptions)
        let crowdedAgain = DuplicateDetector.detect(Array((shorts + longs).reversed()), options: crowdedOptions)
        #expect(bare.examinedPairs == 2)
        #expect(bare.clusters.count == 2)
        #expect(crowded.examinedPairs == bare.examinedPairs)
        #expect(crowded.clusters == bare.clusters)
        #expect(crowded.cutShort == bare.cutShort)
        #expect(crowded == crowdedAgain)
        for pair in [["m-long-a1", "m-long-a2"], ["m-long-b1", "m-long-b2"]] {
            #expect(crowded.clusters.contains { $0.memberIds == pair })
        }
        #expect(crowded.clusters.allSatisfy { cluster in
            cluster.memberIds.allSatisfy { $0.hasPrefix("m-long-") }
        })
        _ = try #require(crowded.clusters.count == 2)
    }

    @Test func shortQuoteUnderTheCapStillClusters() throws {
        let original = Bookmark(id: "shortorig01", text: "yo", createdAt: 1, userId: "u", url: "https://alpha.test/only")
        let quote = Bookmark(
            id: "shortquote02", text: "no", createdAt: 2, userId: "u",
            url: "https://beta.test/status/shortorig01"
        )
        let items = [original, quote].enumerated().map { index, mark in
            var vector = [Float](repeating: 0, count: 4)
            vector[index] = 1
            return DuplicateItem(bookmark: mark, embedding: vector)
        }
        let result = DuplicateDetector.detect(items, options: fixedClock())
        #expect(result.examinedPairs == 1)
        let cluster = try #require(result.clusters.first)
        #expect(cluster.memberIds == ["shortorig01", "shortquote02"])
        #expect(cluster.reasons.contains { $0.signal == "quote" })
        #expect(cluster.isExact == false)
    }

    @Test func zeroBudgetAndDegenerateInputsDoNotInventPairs() {
        let sameSource = [
            DuplicateItem(
                bookmark: Bookmark(id: "a", text: "hi", createdAt: 1, userId: "u", sourceType: .ARXIV, sourceId: "2401.9"),
                embedding: nil
            ),
            DuplicateItem(
                bookmark: Bookmark(id: "b", text: "", createdAt: 2, userId: "u", sourceType: .ARXIV, sourceId: "2401.9"),
                embedding: nil
            ),
        ]
        var none = fixedClock()
        none.maxComparisons = 0
        let capped = DuplicateDetector.detect(sameSource, options: none)
        #expect(capped.examinedPairs == 0)
        #expect(capped.clusters.isEmpty)
        #expect(capped.cutShort == true)

        var expired = DuplicateDetector.Options()
        expired.timeBudget = 0
        expired.now = { Date(timeIntervalSince1970: 1_700_000_000) }
        let timedOut = DuplicateDetector.detect(sameSource, options: expired)
        #expect(timedOut.examinedPairs == 0)
        #expect(timedOut.clusters.isEmpty)
        #expect(timedOut.cutShort == true)

        for options in [none, expired, fixedClock()] {
            let empty = DuplicateDetector.detect([], options: options)
            #expect(empty.examinedPairs == 0)
            #expect(empty.totalPairs == 0)
            #expect(empty.clusters.isEmpty)
            #expect(empty.cutShort == false)
            let solo = DuplicateDetector.detect([sameSource[0]], options: options)
            #expect(solo.examinedPairs == 0)
            #expect(solo.totalPairs == 0)
            #expect(solo.clusters.isEmpty)
            #expect(solo.cutShort == false)
        }

        let duplicateIds = [
            DuplicateItem(bookmark: Bookmark(id: "dup", text: "hi", createdAt: 1, userId: "u"), embedding: nil),
            DuplicateItem(bookmark: Bookmark(id: "dup", text: "yo", createdAt: 2, userId: "u"), embedding: nil),
        ]
        let dup = DuplicateDetector.detect(duplicateIds, options: fixedClock())
        let dupReversed = DuplicateDetector.detect(Array(duplicateIds.reversed()), options: fixedClock())
        #expect(dup.examinedPairs == 0)
        #expect(dup.clusters.isEmpty)
        #expect(dup.totalPairs == 1)
        #expect(dup == dupReversed)

        let duplicateIdsSameSource = [
            DuplicateItem(
                bookmark: Bookmark(id: "dup", text: "hi", createdAt: 1, userId: "u", sourceType: .ARXIV, sourceId: "9"),
                embedding: nil
            ),
            DuplicateItem(
                bookmark: Bookmark(id: "dup", text: "yo", createdAt: 2, userId: "u", sourceType: .ARXIV, sourceId: "9"),
                embedding: nil
            ),
        ]
        let dupSource = DuplicateDetector.detect(duplicateIdsSameSource, options: fixedClock())
        #expect(dupSource.examinedPairs == 1)
        #expect(dupSource.cutShort == false)
    }

    @Test func stringsLongerThanOneHundredThousandCharactersFollowTheWordCount() throws {
        let oneWord = String(repeating: "9", count: 100_001)
        let twoWords = String(repeating: "a", count: 60_000) + " " + String(repeating: "b", count: 60_000)
        let threeWords = String(repeating: "a", count: 40_000) + " "
            + String(repeating: "b", count: 40_000) + " "
            + String(repeating: "c", count: 40_001)
        #expect(oneWord.count > 100_000)
        #expect(twoWords.count > 100_000)
        #expect(threeWords.count > 100_000)

        let shortPair = detectPair(oneWord, oneWord, tag: "huge1")
        #expect(shortPair.examinedPairs == 0)
        #expect(shortPair.clusters.isEmpty)
        let twoWordPair = detectPair(twoWords, twoWords, tag: "huge2")
        #expect(twoWordPair.examinedPairs == 0)
        #expect(twoWordPair.clusters.isEmpty)

        let longPair = detectPair(threeWords, threeWords, tag: "huge3")
        #expect(longPair.examinedPairs == 1)
        #expect(longPair.cutShort == false)
        let cluster = try #require(longPair.clusters.first)
        #expect(cluster.memberIds == ["huge3-a", "huge3-b"])
        // Identical text of 40 characters or more is an exact repost once a band compares it.
        // The comparison itself still has to come from minhash: there is no repost clique.
        #expect(cluster.isExact)
        #expect(cluster.reasons.contains { $0.signal == "exact" })
    }

    private func fixedClock() -> DuplicateDetector.Options {
        var options = DuplicateDetector.Options()
        options.timeBudget = 30
        options.now = { Date(timeIntervalSince1970: 1_700_000_000) }
        return options
    }

    private func tightComparisonBudget() -> DuplicateDetector.Options {
        var options = fixedClock()
        options.maxComparisons = 5
        return options
    }

    /// Twenty short posts sort ahead of the long pair, so an all-max band would be walked first.
    private func shortsPlusLongPair() -> [DuplicateItem] {
        var marks = (0..<20).map { index -> Bookmark in
            let text = ["", "hi", "two words"][index % 3]
            return Bookmark(id: String(format: "s%03d", index), text: text, createdAt: Int64(index), userId: "u")
        }
        marks.append(Bookmark(id: "z-long-a", text: Self.longText, createdAt: 100, userId: "u"))
        marks.append(Bookmark(id: "z-long-b", text: Self.longText + " again", createdAt: 101, userId: "u"))
        return marks.map { DuplicateItem(bookmark: $0, embedding: nil) }
    }

    private func detectPair(_ left: String, _ right: String, tag: String) -> DuplicateReport {
        DuplicateDetector.detect(pairItems(left, right, tag: tag), options: fixedClock())
    }

    private func pairItems(_ left: String, _ right: String, tag: String) -> [DuplicateItem] {
        [
            DuplicateItem(bookmark: Bookmark(id: "\(tag)-a", text: left, createdAt: 1, userId: "u"), embedding: nil),
            DuplicateItem(bookmark: Bookmark(id: "\(tag)-b", text: right, createdAt: 2, userId: "u"), embedding: nil),
        ]
    }

    /// Ids and texts that used to share the single all-max band, planted before, between, and after the long ids.
    private func shortLibrary(count: Int) -> [DuplicateItem] {
        let texts = ["", "hi", "two words", "👍", "café au", "1 2", "１２３４", "\u{0301}\u{0301}", "!!!"]
        return (0..<count).map { index in
            let id: String
            switch index % 3 {
            case 0: id = String(format: "a-short-%02d", index)
            case 1: id = String(format: "m-long-a%d", index + 3)
            default: id = String(format: "z-short-%02d", index)
            }
            return DuplicateItem(
                bookmark: Bookmark(id: id, text: texts[index % texts.count], createdAt: Int64(index), userId: "u"),
                embedding: nil
            )
        }
    }

    private func twoLongPairs() -> [DuplicateItem] {
        let other = "pack my box with five dozen liquor jugs before the quiet midnight train leaves the station under a pale moon and silver clouds"
        let specs = [
            ("m-long-a1", Self.longText),
            ("m-long-a2", Self.longText + " again"),
            ("m-long-b1", other),
            ("m-long-b2", other + " again"),
        ]
        return specs.map { id, text in
            DuplicateItem(bookmark: Bookmark(id: id, text: text, createdAt: 1, userId: "u"), embedding: nil)
        }
    }
}

private extension Array {
    /// Order-independent, seedless permutation so a run does not depend on the clock.
    func shuffledStable() -> [Element] {
        var copy = self
        for index in copy.indices.reversed() where index > 0 {
            let slot = (index * 17 + 3) % (index + 1)
            copy.swapAt(index, slot)
        }
        return copy
    }
}
