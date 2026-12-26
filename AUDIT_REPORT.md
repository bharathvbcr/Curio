# Curio audit — 2026-10-13

Read-only audit of `/Users/bharath/Code/apps/Curio` on `main`. No source, config, or dependency was modified. The only writes are this file and the GitPulse cards below.

HEAD was clean. GitPulse Insights (re-pulled before filing): one worktree, branch `main`, zero dirty files, collisions `ok` with `overlapping_files` 0. One idle Claude Desktop session (pid 40305) in this checkout. No finding sits in a file another lane holds.

DevMap generation 263, 5497 symbols, 21844 edges, `query_ready` true. GitPulse's codeintel facet disagrees: `analyzer_freshness` false, "stored extraction payload is obsolete." Empty graph answers were treated as unknown. Swift net resolution is 482/1000. The status text says 5 partial parses; the partial-parse list totals 16. `devmap gap-record` was not run, because it writes `.devcouncil`. The index was not rebuilt.

Named models could not be selected. `spawn_subagent` has no model argument. Slice audits used read-only `code-reader` subagents. Verification was a re-read of the cited lines by this session. Grouping followed the one-concern rule in the GitPulse tasks skill (one card per shared fix, waves of at most four with no shared file inside a wave).

## Severity × dimension

Counts are filed cards, not raw auditor rows. A card is counted once, under its main dimension.

| Severity | Correctness | Security | Async / error boundary | Performance | Validation |
| --- | ---: | ---: | ---: | ---: | ---: |
| Critical | 0 | 0 | 0 | 0 | 0 |
| High | 5 | 6 | 2 | 0 | 1 |
| Medium | 4 | 1 | 1 | 2 | 0 |
| Low | 0 | 0 | 0 | 1 | 0 |

High correctness: identity, sweeper, URL shape, SwiftData migration, Mac desk sign-out. High security: hotkey, share scheme, keychain, research-card read, agent-write default, release signing. High async: OAuth recreate, cloud failure (also correctness). The share-scheme card is the validation count. Medium performance: embedding download and desk scan. The low performance row is the benchmark baseline.

## Top 10 risks

1. One X account replaces another account's row. The primary key is the tweet id. `ft-7f26d63d00b36d667abdf768e8bac949`
2. The link sweeper deletes any user's unprotected row, then that cloud id. `ft-8aac35b552329f732e519dbdb27c381a`
3. Clear-library does not delete the cloud copy, and a failed pull looks like an empty library. `ft-fc4016816aa8489a7225ae12d8313f2b`
4. The Mac hotkey switch does not register or unregister the live shortcut. `ft-e82c493e24f1052e37ba2fa1fb09220d`
5. An in-flight Mac desk reload or save commits after sign-out. `ft-f1b75cc4045b6453e15940af81b42a38`
6. The share sheet stores any `public.url`, including a file URL, as `absoluteString`. `ft-a3a1f32bb10a124598cf88db642cd58e`
7. The shared URL regex drops the port and a query that has no path. Android, iOS, and the Mac desk. `ft-16dec515ab0dc8ad1233f1e629c68cb0`
8. `MainActivity` skips the OAuth callback when `savedInstanceState != null`. `ft-560e057f7d94a10f94d20ccd50139480`
9. Keychain login and logout are several writes. A mid-write failure leaves a mixed session. `ft-dd04db96d7c54f600670cc973ba71ffb`
10. The macOS release script defaults to an ad-hoc identity and still says the package is ready. `ft-4846567b5d0f20c1ad868c9f1701ccac`

## New cards

| Item | Title | Priority | Severity | Status | Wave |
| --- | --- | ---: | --- | --- | ---: |
| `ft-e82c493e24f1052e37ba2fa1fb09220d` | Arm and disarm the global paste shortcut from its switch | 1 | high | ready | 1 |
| `ft-4846567b5d0f20c1ad868c9f1701ccac` | Refuse to publish a package signed with the ad-hoc identity | 1 | high | backlog | 1 |
| `ft-f7a5822625bdc5b3329263ea7c244c6c` | Stop tiny posts from using up the duplicate budget | 1 | medium | ready | 1 |
| `ft-a3a1f32bb10a124598cf88db642cd58e` | Only keep http and https links from the share sheet | 1 | high | ready | 1 |
| `ft-dd04db96d7c54f600670cc973ba71ffb` | Save and clear the login keychain as one transaction | 1 | high | ready | 2 |
| `ft-560e057f7d94a10f94d20ccd50139480` | Handle the login redirect after the activity is recreated | 1 | high | ready | 2 |
| `ft-29744d9eba8fbae0fbcb304691dbfd55` | Drop non-finite scores from similarity ranking | 1 | medium | ready | 2 |
| `ft-e267a5c7f83460965ff849fc3a47074f` | Show tweets only under the post filter | 2 | medium | ready | 2 |
| `ft-f1b75cc4045b6453e15940af81b42a38` | Cancel a Mac desk load that outlives sign-out | 1 | high | ready | 3 |
| `ft-bbad87139c8f96b8d15eefd62a416dc9` | Check the signed-in user before returning a research card | 1 | high | ready | 3 |
| `ft-90dde9afc6f7e9dcb0004a52ff091af3` | Stop the model download once it passes a byte cap | 2 | medium | ready | 3 |
| `ft-6b64bde16351c1ffd2368cdcdd98c01a` | Replace the checksum marker with a real store stage | 2 | high | ready | 3 |
| `ft-7f26d63d00b36d667abdf768e8bac949` | Stop one X account from replacing another account's row | 1 | high | backlog | 4 |
| `ft-c9b61801cf6210fcb8fb74eeaf93d27f` | Choose the default for assistant edits | 1 | high | backlog | 4 |
| `ft-7acfcbe3c543edfce7944f5803a17641` | Resolve a page-title host before opening a connection | 2 | medium | ready | 4 |
| `ft-8aac35b552329f732e519dbdb27c381a` | Limit stale-link cleanup to the signed-in user | 1 | high | ready | 5 |
| `ft-16dec515ab0dc8ad1233f1e629c68cb0` | Preserve the port and query of a captured link | 1 | high | ready | 5 |
| `ft-1646acaa912cb6cafce028524fba7451` | Keep one library update in flight and inside its deadline | 2 | medium | ready | 5 |
| `ft-8d3d64c9b9daceb83dfa0da38288fcaf` | Keep the analyzed body when a refresh replaces the post text | 2 | medium | ready | 6 |
| `ft-f8ff0e8442c0adb1567b0c428cc24ad8` | Filter the desk once per keystroke | 2 | medium | ready | 6 |
| `ft-fc4016816aa8489a7225ae12d8313f2b` | A wiped library comes back, and a failed mirror looks empty | 1 | high | ready | 7 |
| `ft-bc4b7c7126b7307832b43b99ec1b3ccf` | Record baselines for scan, download, and mirror size | 2 | low | ready | 7 |

Every new card is labeled `audit-2026-10-13` and `curio-audit`.

## Folded card

`ft-0ced7efa58dc827e369cf41cc784d213` (savedAt, revision 4, still `review`, priority 1, severity medium). Two follow-ups from its log are marked `[MET — verified in source]`:

- iOS `savedAtLookup` passes library anchors at `BookmarkRepositoryImpl.swift:1431-1446`.
- Android X merge passes those anchors at `BookmarkRepositoryImpl.kt:404-413`.

The original four criteria were not re-run against the migration test. They were not marked met. The card was not moved to done.

## Verified-stale existing cards (not moved)

Nothing was moved to done. Done still needs Manvi.

- `ft-8439a74ec6290d099626d193ab7e2b6c` dedupe data-loss. The log says the fold was fixed. This audit did not re-read `CurationLossTest`. Not marked met.
- `ft-29d290a044f926d942af8aa4dad8a246` PKCE persistence. Left as it is (priority 2, severity low). The recreate bug is the new card above, not a fold onto this one.
- `ft-7e89188550b9206b5996e3339e11a6da` last-writer-wins spike. Not met. Android `mergeCloudPull` does let a newer cloud stamp replace content, and it still keeps local notes, space, and favorite. The spike's product decision is still open. iOS cloud merge was not compared line-by-line with the design doc in this pass.
- `ft-d5c4e4bb770fb6ab1fd25463d67b291a` land in-flight work. The tree is clean, so "please commit" is stale. Build and test criteria were not re-run.
- `ft-def852ff196ff636465cfb457e899c93` docs. Not re-checked.
- `ft-11eda1e7497e4e934250cd404f42dad4` Android fuzzy duplicates. Left. The new duplicate card is bugs inside the Mac detector, not that product decision.
- `ft-fdfaeba843731246b29dc6b7fb71594d` on-device validation chore. Left. The download-cap card is a code bug, not that device checklist.
- `ft-549a19a598d5fe0ccae87e3040aadcd3` ChronosFlow iOS file drain. Left. Android's content URI is a different contract.

## Build order

Waves share no planned file. Later waves wait on earlier ones where the table in each card says so.

- Wave 1: hotkey, release, short-duplicate budget, share scheme.
- Wave 2: keychain, OAuth recreate, non-finite scores, post filter.
- Wave 3: desk sign-out, research-card read, embedding download cap, SwiftData stage.
- Wave 4: cross-account identity, assistant-write default, title-fetch DNS.
- Wave 5: sweeper user scope, URL shape, pipeline single-flight.
- Wave 6: stale analyzed body, desk scan.
- Wave 7: cloud failure honesty, benchmark baselines.

## Rejected or downgraded

- "EmbeddingIndexWorker loads the whole library." Rejected. `BookmarkDao.getUnembedded` is `LIMIT 200` (`BookmarkDao.kt:277`). Residual, not filed: that limit has no `ORDER BY`, so a failing row can starve later rows.
- "Page-title fetch does not check redirects." Rejected as stated. `PageTitleFetcher.RedirectGuard` (`PageTitleFetcher.swift:61-69`) re-checks `isFetchable` on each hop. The DNS gap is the separate card.
- Short-post duplicate budget was filed as medium / priority 1, not high / priority 0. Two all-max signatures have Jaccard 0, so they burn the budget and skip the embedding pass. They do not merge by that score alone.
- SwiftData migration stays high, priority 2. Release `fatalError` is the comment's chosen posture (`CurioDatabase.swift:102-105`). A shipped pre-`savedAt` store was not shown.
- Mac desk sign-out and the hotkey stay high, priority 1. Both need an overlapping sign-out or a switch that was previously turned on. The hotkey default is false.
- `TokenStore.tryDelete` was not filed. DevMap's only dead-symbol row is low confidence because extraction is incomplete.
- WorkManager's 10KB `Data` cap was inferred from platform docs, not from this repo. Not filed.
- The mock Firebase api key in `FirebaseSyncManager.kt` is a placeholder string used when no app is configured. Not filed as a leaked credential.
- The stale deny-all comment in `firestore.rules` does not match the rules. Not its own card.
- Favorite/read-later clones and the third FlowLayout copy were not filed. The chat and insights layouts were not re-read in this verification pass.

## Not filed — auditor cited, this pass did not re-read the lines

These stay off the board until someone re-reads them. They are not rejected.

- Android PKCE double-tap replacing the challenge (`AuthViewModel`).
- Android toasts that report success before the write (`BookmarkViewModel` share, Chronos, reminder, undo).
- iOS share/export presentation order, Live Activity update ordering, feed `ForEach` without a window, reminder false success, dialog dismiss-before-result, Reader `openURL` of a raw string.
- Cancellation swallowed inside arXiv, Crossref, and the source resolver.
- RAG compressor letting an empty embedding bypass `maxTokens`.
- BookmarkMerge whitespace class drift between Swift and Kotlin.
- `LibraryAgentAPI` blank-query match and App Intent entity caps, beyond the research-card read that was filed.
- iOS `getUnembedded` fetch of 200 with no sort.

## Decisions made without asking

- Model names were not selectable. The report says so above. No scope change followed from that.
- The OAuth recreate bug was not folded into `ft-29d290a044f926d942af8aa4dad8a246`. That card is priority 2 / severity low and its persistence criteria are a different fix. Folding would hide a high bug on a low card. The user rule against lowering priority also argues against burying it there.
- SwiftData migration priority was set to 2. Severity stayed high.
- Identity, assistant-write default, and release signing are `backlog` because each needs an owner decision before code changes. The other new cards are `ready`.
- Missing-`userId` cloud import stays an acceptance criterion on the identity card. `CloudBookmarkMapping.swift:13-18` documents it as intentional. Changing it is the identity decision, not a silent tightening.
- No existing priority or severity was lowered. No card was deleted or merged. No `in_progress` card existed.
- `devmap gap-record` and `devmap build` were skipped so `.devcouncil` stayed untouched.

## Owner decisions before anyone builds

- How two X accounts share one device and one anonymous Firebase uid: composite key, namespaced ids, or a custom token whose uid is the X user id. Do not widen `firestore.rules`.
- Whether a cloud document with a missing `userId` may be imported. The code accepts it on purpose.
- Whether a missing assistant-write preference stays allowed. iOS and Android default to true (`TokenStore.swift:268`, `TokenStore.kt:180` and `:420`). The Mac desk defaults to false.
- Whether a release with no Developer ID fails closed, or an explicit ad-hoc flag is allowed and must not say the package is ready to distribute. Same question for an Android release with no keystore (`app/build.gradle.kts:69-99`).
- Whether any installed iOS store predates `savedAt`. If none can exist, the migration card can stay priority 2.
- Last-writer-wins versus keeping local notes, stars, and space. That remains `ft-7e89188550b9206b5996e3339e11a6da`. Android already applies a content stamp check and still keeps local curation.
- Cloud documents already store title, url, and spaceId (`FirebaseSyncManager.kt` `buildMinimalMap`, confirmed in the earlier segment). Notes and body stay off the document by the KDoc. A stricter "store nothing but ids" policy would be a product change. It is not a separate card.

## What was not verified

- No unit test, instrumented test, or release script was executed.
- The process-death OAuth path is inferred from the `Activity` contract plus the `savedInstanceState == null` guard. The guard itself was read.
- Gatekeeper's rejection of an ad-hoc zip was not executed.
- A public DNS name resolving to a private address was not executed. The fetcher has no DNS lookup; that was read.
- `PublicHostPolicy.swift:29-32` was cited by the desk auditor. This pass re-read the fetcher, not that comment. The DNS card says to re-check the comment before editing.
- The Android insert trigger (`AppDatabase.kt:180-186`) was read in the earlier segment of this audit, not re-opened after the context compaction. The X-merge text overwrite was re-read in this segment.
- iOS feed performance (`BookmarkFeedScreen`, `CurioPostCard`) was not re-read. The benchmark card covers the Mac desk scan, the download cap, and the Android pull cap. It does not yet name an iOS feed fixture.

Stop here. No code changes until you say to build.
