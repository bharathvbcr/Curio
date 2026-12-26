import Foundation
import Testing
@testable import Curio

/// A cloud-only row (fresh install pulling a mirrored library) keeps the Space the push wrote only
/// when that Space exists on this device for this user. Spaces are not mirrored, so an unknown id
/// would orphan the row: in no Space, yet skipped by every unfiled-only filer. Port of Android
/// `CloudPullCurationRoundTripTest`.
@Suite("Cloud pull and Spaces", .serialized)
struct CloudPullSpaceTests {

    private func space(_ id: String, userId: String = "u") -> Space {
        Space(id: id, userId: userId, name: "Name \(id)", color: 0, icon: "book", createdAt: 1)
    }

    private func sync(_ cloud: [Bookmark], seeding: (RepoFixture) async throws -> Void = { _ in }) async throws -> RepoFixture {
        let fx = try RepoFixture(mirror: SpyCloudMirror(pull: cloud))
        try await seeding(fx)
        try await fx.repo.syncBookmarks(userId: "u", fetchNextPage: false)
        return fx
    }

    @Test func aCloudOnlyRowKeepsItsStarReadLaterFlagAndASpaceThatExistsHere() async throws {
        let cloud = Bookmark(
            id: "c1", text: "", createdAt: 5, userId: "u", title: "Mirrored",
            isFavorite: true, isSavedForLater: true, spaceId: "space_9"
        )
        let fx = try await sync([cloud]) { await $0.spaces.upsertSpace(space("space_9")) }

        let stored = try #require(await fx.store.getBookmarkById(id: "c1"))
        #expect(stored.isFavorite)
        #expect(stored.isSavedForLater)
        #expect(stored.spaceId == "space_9")
    }

    @Test func aCloudOnlyRowNamingASpaceThisDeviceDoesNotHaveArrivesUnfiled() async throws {
        let cloud = [
            Bookmark(id: "c3", text: "", createdAt: 5, userId: "u", title: "Gone", spaceId: "space_missing"),
            Bookmark(id: "c4", text: "", createdAt: 6, userId: "u", title: "Foreign", spaceId: "space_other_user"),
            Bookmark(id: "c5", text: "", createdAt: 7, userId: "u", title: "Blank", spaceId: "  "),
        ]
        let fx = try await sync(cloud) { await $0.spaces.upsertSpace(space("space_other_user", userId: "u2")) }

        for id in ["c3", "c4", "c5"] {
            let stored = try #require(await fx.store.getBookmarkById(id: id), "\(id) must still be pulled")
            #expect(stored.spaceId == nil, "\(id) must arrive unfiled")
        }
    }

    @Test func anExistingLocalRowKeepsItsOwnSpaceOverTheCloudCopy() async throws {
        let cloud = Bookmark(id: "c2", text: "", createdAt: 5, userId: "u", title: "Mirrored", spaceId: "space_cloud")
        let fx = try await sync([cloud]) {
            try await $0.store.insertBookmarks([
                Bookmark(id: "c2", text: "body", createdAt: 5, userId: "u", spaceId: "space_local")
            ])
        }

        #expect(await fx.store.getBookmarkById(id: "c2")?.spaceId == "space_local")
    }
}
