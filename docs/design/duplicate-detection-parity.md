# Duplicate detection — Android / Apple parity

Status: **decision recorded 2026-10-12**, written against `main@c49f4c9`. Tracks GitPulse task ft-11ed.

Question: iOS/macOS has a scored, explainable near-duplicate detector (`DuplicateDetector` on `UnionFind`) that drives the Mac desk's review screen. Android has only exact `sourceId` dedup. Should the Android app get the equivalent — by porting it to Kotlin, by sharing one implementation, or by leaving it Apple-only?

**Decision: leave fuzzy detection Mac/iOS-only for now. Do not port it and do not introduce a shared Rust core for it.** Close the two cheap, user-visible Android gaps inside the existing exact path instead (§4). The trigger that reopens the decision is in §5.

Evidence labels: **verified** = read in source at the cited `file:line` (line numbers are at `c49f4c9`); **inferred** = follows from verified facts; **unverified** = not checked.

---

## 1. Inventory — Android (`app/src/main/java/com/example/`)

Searched with `rg -uu -i 'duplicate|dedup|jaccard|minhash|simhash|levenshtein'` over `app/src` (no hits hidden by ignore rules), then by reading each hit and the cosine/union-find callers. DevMap (generation 226, `walk_incomplete`: 5 files parsed with ERROR regions) was used to corroborate rather than as the primary source: `devmap_search deduplicateBySource` returns the Kotlin and Swift definitions, the contract and the two view-model entry points listed below, and `devmap_impact DuplicateDetector` shows references only from `macos/CurioMac/{MacCapture,MacDeskModel,MacDeskView}.swift` and `macos/CurioMacTests/DeskOverhaulTests.swift`. Its name search does not read file contents and its walk stopped at depth 3, so absence claims below rest on `rg -uu`, not on the graph. **Android has no fuzzy-text, MinHash or URL-normalization duplicate detection, and no UI that lists duplicate groups** (verified: no such symbol in `app/src/main` or `app/src/test`).

### 1.1 Duplicate handling proper

| # | Path | What it does | Where | Status |
| --- | --- | --- | --- | --- |
| A1 | **Exact id upsert** | `insertBookmarks` is `OnConflictStrategy.REPLACE` on the tweet-id primary key, so re-syncing never creates a second row for the same tweet. A re-sync rebuilds the row from the API and carries the existing row's enrichment and curation (`summary`, `tags`, `notes`, `isFavorite`, `isSavedForLater`, `spaceId`, `embedding`, ...). | `data/local/BookmarkDao.kt:52`; merge in `data/repo/BookmarkRepositoryImpl.kt:344-368` | verified |
| A2 | **Exact `sourceId` dedup (user-triggered)** | `BookmarkRepository.deduplicateBySource` groups rows by non-null `sourceId`, keeps the earliest-`createdAt` row as canonical, copies the canonical row's source fields back to itself, sets `referenceCount` to the group size, then bulk-deletes the others in chunks of `SQLITE_IN_CHUNK` (500). It is a delete, not a merge: the removed rows' notes, favourites, tags and Space are not carried over. *(Described by behaviour: a parallel lane is rewriting this function to fold curation, so do not rely on the line numbers.)* | `domain/repo/BookmarkRepository.kt:49` (contract); `data/repo/BookmarkRepositoryImpl.kt` `deduplicateBySource` | verified |
| A3 | **A2's only UI** | Settings row "Deduplicate Sources" with a `DEDUP` button; `BookmarkViewModel.deduplicateBySource` reports "Merged N duplicate(s)" or "No duplicates found". No preview, no per-group choice, no undo. | `ui/SettingsScreen.kt:978-997`; `ui/BookmarkViewModel.kt:1109-1123` | verified |
| A4 | **Dedup on source resolution** | When a single bookmark's source resolves and another bookmark already has that `sourceId`, the VM calls `incrementReferenceCount` and **deletes the new bookmark** (again without folding curation). The batch path `resolveNewSources` does not check for an existing `sourceId` and relies on A2 later. | `ui/BookmarkViewModel.kt:1028-1060` (`resolveSource`, `incrementReferenceCount` at 1042); `data/local/BookmarkDao.kt:132`; batch at `BookmarkViewModel.kt:1064-1108` | verified |
| A5 | **Source-id canonicalisation** | arXiv ids are regex-extracted from `arxiv.org` / `ar5iv.org` `abs`/`pdf` URLs (trailing dot no longer captured) and the `vN` version suffix is stripped before lookup, so `v1` and `v2` of a paper share a `sourceId`. GitHub uses `fullName`, HF uses model/dataset id, Crossref uses the DOI. This is the only normalization that feeds A2/A4. | `data/remote/ArxivClient.kt:147-148`; `data/source/SourceResolver.kt:134`, `:106`, `:182`, `:224`, `:247` | verified |
| A6 | **Unused DAO lookup** | `getBookmarkBySourceId` and `getBookmarksWithSourceId` exist; the first has no caller in `app/src/main` (the second backs A2). | `data/local/BookmarkDao.kt:61-65` | verified (callers searched with `rg -F`) |

### 1.2 Embedding-similarity code that is *not* duplicate detection but shares the machinery

| # | Path | What it does | Where | Status |
| --- | --- | --- | --- | --- |
| S1 | **Vector math** | `cosineSimilarity` (returns 0 on dimension mismatch), `dotProduct`, `normalizeL2`, `topK` / `topKScored` with a 0.30 floor. | `data/embedding/VectorSearch.kt:9`, `:22`, `:30`, `:48`, `:56`, `:40` | verified |
| S2 | **SemanticOrganizer clustering** | `buildPlan` auto-files unfiled bookmarks into the nearest Space centroid (cosine >= 0.68), suggests at >= 0.50, and groups the leftovers into new-Space clusters at mutual cosine >= 0.62, capped at 200 per dimension bucket. The cluster step is connected components over the pairwise graph with an **inline union-find** (path halving, `union` attaches `rb` under `ra`). It groups *similar* bookmarks into Spaces; it never deletes or merges. Wired from `BookmarkRepositoryImpl.organizeByEmbedding` and `BookmarkViewModel.organizeByEmbedding`. | `data/embedding/SemanticOrganizer.kt:22-40` (constants), `:60` (`buildPlan`), `:102` (`clusterLeftovers`), `:114-157` (`clusterLeftoversSameDim`), `:119-132` (union-find); caller `data/repo/BookmarkRepositoryImpl.kt:764` | verified |
| S3 | **RAG near-duplicate suppression** | Maximal-marginal-relevance selection over retrieved context: `lambda * relevance - (1 - lambda) * maxRedundancy` with `lambda = 0.7`, so near-identical retrieved bookmarks are dropped from the chat prompt. Affects the prompt only, never the library. | `data/semantic/RagCompressor.kt:15`, `:22`, `:40-43`; test `RagCompressorStressTest.kt:83` | verified |
| S4 | **Semantic response cache** | Chat answers are cached by exact query hash first, then by cosine of the query embedding against cached queries (adaptive threshold); `store` upserts by hash. De-duplicates *questions*, not bookmarks. | `data/semantic/OnDeviceSemanticLayer.kt:54-81` (`lookup`), `:84` (`store`), `:140` (`hashQuery`); `SemanticPreference.kt` | verified |
| S5 | **Cloud-pull merge** | `mergeCloudPull` reconciles a Firestore pull against local rows: local `isFavorite` / `isSavedForLater` always win, content fields follow the newer `updatedAt`, and `embedding` / `spaceId` / `notes` stay local. A merge of the *same* bookmark across devices, not a duplicate between two bookmarks. | `data/repo/BookmarkRepositoryImpl.kt:138-154` (contract and function) | verified |

### 1.3 Gap that matters in practice

- **A7 — manual and share-sheet capture never check for an existing link.** `addBookmark` assigns a fresh `manual:`-prefixed UUID and inserts; `captureSharedText` and `addManualBookmark` go straight to it (`addManualBookmark` then calls `resolveSource`, i.e. A4). Sharing a URL that is already saved therefore creates a second row, which A2/A4 can only collapse *if* both rows resolve to the same `sourceId` (so a plain blog link, with no resolvable source, is never collapsed). The Mac desk guards the same action with `DuplicateDetector.normalizedURL` (§2.A9). Files: `data/repo/BookmarkRepositoryImpl.kt:457-478`, `ui/BookmarkViewModel.kt:884-893` (`captureSharedText`) and `:1320-1326` (`addManualBookmark`). **Verified** for the missing check; **inferred** for the user-visible consequence.

### 1.4 Tests

`app/src/test` has no test of `deduplicateBySource`: the only reference is a stub returning `0` in `ExampleRobolectricTest.kt:145`. `SemanticOrganizerTest.kt` and `RagCompressorStressTest.kt` cover S2/S3. (verified, `rg -uu -i 'duplicate|dedup' app/src/test`)

---

## 2. Inventory — iOS / macOS (`ios/Curio/Curio/`, `macos/CurioMac/`)

| # | Path | What it does | Where | Status |
| --- | --- | --- | --- | --- |
| A8 | **`DuplicateDetector.detect`** | Pure function `[DuplicateItem] -> DuplicateReport`. Candidate generation, in order: group by trimmed `sourceId`; group by `normalizedURL`; MinHash LSH over word-trigram shingles (128 hashes, 16 bands x 8 rows) of `title + text` with `RT @user:` stripped; embedding pairs — exhaustive up to 200 embedded items, otherwise per-host buckets with `topKScored(k = 5, minSimilarity = 0.92)`. Each candidate pair is scored by `scorePair` (§A10) and kept if `score > 0`. Edges with score >= 0.80 (text), >= 0.999 (exact) or >= 0.92 (cosine) are unioned with `UnionFind`; each connected group of >= 2 becomes a `DuplicateCluster` with `memberIds`, `score` (best edge), `reasons` (de-duplicated across edges) and `weakestLink` (lowest direct edge, so a transitive chain still shows its weak join). Bounded: `maxComparisons = 50_000`, `timeBudget = 1.5 s` (injected clock), and the report carries `examinedPairs`, `totalPairs`, `cutShort`. `suppressedPairs` removes user-dismissed pairs. Input is sorted by id, so output is order-independent. | `Intelligence/DuplicateDetector.swift:50-208` (`detect`), `:35-44` (`Options`), `:88-103` (exact buckets), `:105-119` (LSH), `:121-160` (embeddings), `:162-201` (union + clusters) | verified |
| A9 | **`normalizedURL`** | Lower-cases scheme/host, strips `www.`, fragment, userinfo, trailing slash, and `utm_*` / `fbclid` / `ref` / `s` query items; rejects non-http(s). Also used outside the detector as a "link already saved" guard. | `DuplicateDetector.swift:210-237`; callers `macos/CurioMac/MacDeskModel.swift:353`, `macos/CurioMac/MacCapture.swift:30` | verified |
| A10 | **`scorePair`, `sameRepost`, MinHash** | Signals `exact` (same `sourceId`, same normalized link, same reposted/quoted post — `RT @x:` prefix stripped, >= 40 chars, or one URL containing the other's id), `text` (Jaccard estimate from MinHash), `semantic` (cosine). Score is the best signal plus 0.02 per extra signal, capped at 1. Hash is a deterministic FNV-style mix over UTF-8 bytes with `&+` / `&*` wrapping `UInt64` arithmetic. NaN, empty and all-zero vectors are rejected by `usable`. | `DuplicateDetector.swift:269-297`, `:299-314`, `:321-353`, `:355-360` | verified |
| A11 | **`keeperId` / `curationRank`** | Picks which duplicate to keep: highest curation score (favourite +4, read-later +2, non-blank notes +4, up to 4 tags, Space +1), then earliest `addedAt`, then lowest id. | `DuplicateDetector.swift:239-257` | verified |
| A12 | **`UnionFind`** | Disjoint set with path halving, `union`, `groups(minimumSize:)`. Extracted from the inline copy in `SemanticOrganizer` (commit `d6f99fe`) and now shared by `DuplicateDetector` and `SemanticOrganizer`. | `Intelligence/UnionFind.swift:5-35`; users `DuplicateDetector.swift:162`, `Intelligence/SemanticOrganizer.swift:97` | verified |
| A13 | **`SemanticOrganizer`** | Same algorithm as Android S2 (Swift port). | `Intelligence/SemanticOrganizer.swift:6`, `:41` (`buildPlan`), `:84`, `:92` | verified |
| A14 | **`BookmarkMerge.fold`** | Folds duplicate rows into the keeper without dropping curation: unique tags (case-insensitive), notes joined with a blank line (identical notes de-duplicated), favourite/read-later OR-ed, earliest non-zero `savedAt`, longest OCR text and deep summary, first non-empty category/entities/image/author fields, most complete source block, `referenceCount` summed. | `Domain/BookmarkMerge.swift:4-50` | verified |
| A15 | **`mergeDuplicates` and exact dedup** | `BookmarkRepositoryImpl.mergeDuplicates` loads keeper + duplicates, writes `BookmarkMerge.fold`, then deletes the duplicates. `deduplicateBySource` (earliest `createdAt` canonical) now routes through it, so iOS exact dedup keeps curation. `LibraryPipeline` and the iOS VM use the same call when a newly resolved source already exists. | `Repository/BookmarkRepositoryImpl.swift:509-539`; `Domain/BookmarkRepository.swift:81`, `:121`; `Platform/LibraryPipeline.swift:50`, `:95`; `Platform/BookmarkViewModel.swift:1128`, `:1184`; iOS Settings row `Screens/SettingsScreen.swift:535` | verified |
| A16 | **Mac review UI (the only consumer of A8)** | `MacDeskModel.refreshDuplicates` loads embeddings, runs `DuplicateDetector.detect` with the user's dismissed pairs, and stores `duplicateReport`. `MacDeskView.duplicateReview` lists clusters with member count, score, reasons and weakest link, with **Merge**, **Not duplicates** (persists pair keys in `UserDefaults`) and **Merge all exact** (undoable, restores embeddings). | `macos/CurioMac/MacDeskModel.swift:533-542` (detect call at 541), `:445` (`mergeCluster`), `:467` (`mergeAllExact`), `:494` (`dismissCluster`); `macos/CurioMac/MacDeskView.swift:640-665` | verified |

**Important correction to the premise:** the iOS *app* does not consume `DuplicateDetector.detect`. Its only call site in the repository is `MacDeskModel.swift:541` (verified: `rg 'DuplicateDetector.detect'` over `ios/` and `macos/`). The file sits in the shared `ios/Curio/Curio` source tree, which both `ios/project.yml` (target `Curio`) and `macos/project.yml` (target `CurioMac`, `sources: ../ios/Curio/Curio`) compile, so it is built into the iOS app without being called from it. DevMap's `devmap_impact` agrees: no iOS-app symbol references `DuplicateDetector`. iOS users get exact `sourceId` dedup with curation folding (A15), exactly the shape Android is about to get.

### 2.1 Tests on the Apple side

`macos/CurioMacTests/DeskOverhaulTests.swift` holds the detector's coverage: `trackingParametersCollapseToOneLink` (`:74`), `exactURLClusterIsStableAcrossInputOrder` (`:79`), `nanAndEmptyLibrariesDoNotCrash` (`:89`), the `BookmarkMerge` curation test (`:46`) and an end-to-end `mergeAllExact` + undo test, `oneUndoRestoresEveryExactMerge` (`:184`). There is **no direct test** of `UnionFind`, MinHash scoring, the LSH path, the embedding path, `cutShort`, `suppressedPairs` or `keeperId` (verified: `rg -c 'DuplicateDetector|UnionFind|BookmarkMerge' ios/CurioTests macos/CurioMacTests` returns only `DeskOverhaulTests.swift`). `ios/CurioTests/CurationLossTests.swift` pins the iOS exact-dedup curation fix.

---

## 3. Options considered

Who consumes it: today **one** screen on **one** platform (§2.A16). Android has no duplicate-review surface, and adding one is a product decision (new screen, undo, dismissed-pair storage), not a porting detail.

| Option | Cost | Risk | Fits house policy? |
| --- | --- | --- | --- |
| **Port to Kotlin** | `DuplicateDetector.swift` is 368 lines, `UnionFind` 35, `BookmarkMerge` 129. The algorithm is portable, but bit-parity is not automatic: Swift `Character.isLetter` / `lowercased()` and Kotlin `Char.isLetter` / `lowercase()` differ on non-BMP and special-casing text, which changes shingles and so MinHash buckets; `URLComponents` (RFC 3986, lenient) and `java.net.URI` / `android.net.Uri` disagree on percent-encoding, IDN hosts and malformed input, which changes `normalizedURL`; the time budget needs the same injected clock. Needs golden vectors generated on the Swift side plus a Kotlin test file of roughly 15 cases (the Swift side has 3 direct detector tests plus one end-to-end merge/undo test today, so the port would out-test its source). *(Estimates: inferred.)* | Third copy of drift-prone logic; no UI to exercise it, so it ships unused. | Matches the **existing** practice: Android is the reference and Swift is a hand port with identical constants and tests (`ios/docs/DESIGN.md:9`, `CONVENTIONS.md` §10, e.g. `VectorSearch.swift` and `SemanticOrganizer.swift` are line-for-line ports). |
| **Share via a Rust core** (UniFFI or C ABI) | The detector is a good fit for Rust — pure, deterministic, CPU-bound, bounded — and one implementation would remove the parity-test burden. But the repository has **no Rust at all** (verified: `git ls-files` has no `*.rs`, `Cargo.toml` or UniFFI config). The first Rust module means a Cargo workspace, Android NDK builds for four ABIs, an Xcode build phase for macOS/iOS, UniFFI bindgen in CI, and replacing the Swift copy that the Mac desk uses today. UniFFI's current Kotlin/Swift generation and packaging must be re-verified from its docs before any commitment (unverified; not looked up here). | Large, cross-cutting, and justified by one feature with one consumer. | It is the **stated long-term direction** for shared cross-platform logic, but the policy is about where shared logic should live, not a mandate to start a core for a feature with a single UI. |
| **Leave Mac/iOS-only** (chosen) | Zero. Android keeps exact dedup; closes gaps A2/A4/A7 locally. | Android users with reposts / quote-tweets / tracking-parameter link variants see them as separate bookmarks. Today that is a missing feature, not data loss. | Yes. |

---

## 4. Recommendation

**Leave `DuplicateDetector` and `UnionFind` Apple-only. On Android, do the following instead, in this order, each as its own change with its own failing-first test:**

1. **Mirror `BookmarkMerge.fold` in Kotlin and route A2 and A4 through it** (already in flight in a parallel lane). This removes the one *harmful* Android behaviour — deleting a duplicate's notes, favourite, tags and Space — and brings Android to parity with iOS exact dedup (§2.A15). After it lands, update A2/A4 above.
2. **Extract Android's inline union-find** (`SemanticOrganizer.kt:119-132`) into a small `UnionFind` class mirroring `ios/Curio/Curio/Intelligence/UnionFind.swift`. Behaviour-preserving, covered by the existing `SemanticOrganizerTest.kt`, and it removes the one place Android and Apple already diverge structurally. Add the direct `UnionFind` test that neither platform has.
3. **Guard share-sheet and manual capture against an already-saved link (A7).** Port only `normalizedURL` (about 28 lines), with golden vectors from `DeskOverhaulTests.swift:74-77` (`https://WWW.Example.com/a/?utm_source=x&fbclid=1` and `https://example.com/a/#frag` must normalize to the same string) plus malformed-input cases. Compare against existing bookmarks' URLs in `captureSharedText` / `addManualBookmark` and select the existing one instead of inserting. This is the cheapest change that fixes a real Android duplicate source, needs no new UI, and is a prerequisite for any later port.

Not recommended now: porting MinHash/LSH, the embedding signal, `scorePair`, or a review screen.

## 5. Trigger condition that changes the decision

Reopen the port-vs-core question when **either** holds:

- **Product:** a duplicate-review screen is scheduled for Android (or for the iOS app) — i.e. a second UI consumer of `DuplicateReport` exists. Then: if two or more further Android/Apple logic modules (candidates: `SemanticOrganizer`, `VectorSearch`, the `SpaceRule` engine) are also queued for convergence, start the Rust core with `DuplicateDetector` as its first module and delete both hand-written copies in the same change; otherwise do a Kotlin port with Swift-generated golden vectors.
- **Evidence:** a support report or a library-level measurement shows Android libraries carrying material numbers of reposts, quote-tweets or link variants that exact dedup (A2) and the §4.3 guard cannot catch. Measure on a real library first by running the Swift detector against an exported Android backup; do not port on suspicion.

Either trigger alone is enough to revisit; neither alone settles port versus core.

## 6. Not verified

- UniFFI / NDK / Xcode packaging details (§3): not looked up.
- Behavioural differences between `URLComponents` and `java.net.URI` / `android.net.Uri` and between Swift and Kotlin Unicode handling (§3): stated from general knowledge of the two platforms, not exercised here. A golden-vector test is the way to settle them.
- The parallel lane's rewrite of `deduplicateBySource` had not landed when this was written; A2/A4 describe `c49f4c9`.
- Nothing was built or run: no Gradle, Xcode or test execution was performed for this document. DevMap's index (generation 226) reports its stored extraction payload as obsolete (`gitpulse_insights` codeintel facet) and its answers carry `walk_incomplete`, so the graph is corroboration only; every row above was read in source.
