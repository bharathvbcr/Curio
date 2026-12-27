# Build report

Date: 2026-10-13. Repository: Curio (`f5a0875c-3c1c-49cc-b6fe-21de12f38fe4`). Main stays at `6088aa636a81fba0eeeb01080636736488cc51df`. Nothing was merged. `dev gate status --json` reports `verification_mode: off` (origin `default`). No card was moved to done. Requesting done from this checkout would be held for review: the commits are on `audit/*` branches, Manvi verification is null, and the full CurioMac / iOS / Android suites were not run.

Post-wave GitPulse scan (both `ok: true`): one registered worktree (this main checkout), overlapping files 0, one idle claude-desktop session on main (pid 40305). Isolated agent worktrees are invisible to that scan. DevMap generation 264 is available and source-fresh; the analyzer payload is obsolete (`is_fresh: false`). Impact and affected-test answers from that index are unknown where they were truncated or fail-closed. Gaps recorded: `wave2-affected-tests-stale`, `wave5-ios-sweeper-affected-tests-stale`, `wave6-desk-scan-impact-truncated`, `wave6-analyzed-body-impact-truncated`.

## Moved to review

| Task | Id | Revision | Branch tip |
| --- | --- | --- | --- |
| Arm and disarm the global paste shortcut | `ft-e82c493e24f1052e37ba2fa1fb09220d` | 3 | `audit/hotkey` `992089f` |
| Stop tiny posts from using up the duplicate budget | `ft-f7a5822625bdc5b3329263ea7c244c6c` | 3 | `audit/short-duplicates` `5063c36` |
| Only keep http and https links from the share sheet | `ft-a3a1f32bb10a124598cf88db642cd58e` | 3 | `audit/share-scheme` `2fd8b06` |
| Save and clear the login keychain as one transaction | `ft-dd04db96d7c54f600670cc973ba71ffb` | 3 | `audit/keychain-rollback` `b525c8f` |
| Handle the login redirect after the activity is recreated | `ft-560e057f7d94a10f94d20ccd50139480` | 3 | `audit/oauth-recreate` `561f792` |
| Drop non-finite scores from similarity ranking | `ft-29744d9eba8fbae0fbcb304691dbfd55` | 3 | `audit/nonfinite-scores` `50832e7` |
| Show tweets only under the post filter | `ft-e267a5c7f83460965ff849fc3a47074f` | 3 | `audit/post-filter` `c8637d0` |
| Check the signed-in user before returning a research card | `ft-bbad87139c8f96b8d15eefd62a416dc9` | 3 | `audit/research-card` `fca9040` |
| Cancel a Mac desk load that outlives sign-out | `ft-f1b75cc4045b6453e15940af81b42a38` | 3 | `audit/desk-signout` `99992b0` |
| Stop the model download once it passes a byte cap | `ft-90dde9afc6f7e9dcb0004a52ff091af3` | 3 | `audit/download-cap` `11a8582` |
| Resolve a page-title host before opening a connection | `ft-7acfcbe3c543edfce7944f5803a17641` | 3 | `audit/title-dns` `1a36e99` |
| Preserve the port and query of a captured link | `ft-16dec515ab0dc8ad1233f1e629c68cb0` | 5 | `audit/url-shape` `2bab62e` |
| Limit stale-link cleanup to the signed-in user | `ft-8aac35b552329f732e519dbdb27c381a` | 3 | `audit/sweeper-user` `c711ce8` |
| Keep one library update in flight and inside its deadline | `ft-1646acaa912cb6cafce028524fba7451` | 5 | `audit/pipeline` `25f194e` |
| Limit the Apple link sweeper to the signed-in user | `ft-e73dca66e89de31ffb3eadb707d7b60e` | 3 | `audit/ios-sweeper` `03b20fb` |
| Filter the desk once per keystroke | `ft-f8ff0e8442c0adb1567b0c428cc24ad8` | 3 | `audit/desk-scan` `105225f` |
| Keep the analyzed body when a refresh replaces the post text | `ft-8d3d64c9b9daceb83dfa0da38288fcaf` | 5 | `audit/analyzed-body` `c8320d6` |

Opus approved each of these. Every review card still needs a full-suite run, a gate that is actually on, and a landing commit on the default branch before done is honest.

### Analyzed body (this wave)

Tip `c8320d6` on `audit/analyzed-body`, four commits from `audit/ios-sweeper` `03b20fb`:

- `9f745af` drops analysis when an X refresh replaces the post text. Equality is exact scalars (Kotlin `!=`, Swift `unicodeScalars`, because `String.==` folds café).
- `a141b6b` clears the iOS embedding only when that X-fetch `mergeUpsert` runs with `dropEmbeddingOnTextChange: true`. The flag defaults false, so cloud pull still keeps the vector. `BookmarkModel.apply` is unchanged.
- `e45fc4f` saturates the Android step at `Long.MAX_VALUE`. Plain `+ 1` wrapped to `Long.MIN_VALUE`, and `maxOf(5, wrapped)` stored `5`.
- `c8320d6` is the attack tests only.

Android result XML at 22:26 local (after the saturation fix, before the commits): `XFetchMergeTest` 16 tests, `UpdatedAtTriggersTest` 15 tests, 0 failures. iOS `XFetchMergeTests` 18 tests, 0 failures, simulator `A655B8C3-5B6A-4A76-98C2-010255F8553F`, reported by the attacker; Swift was not edited after that run. The SQL triggers and `mergeCloudPull` were not edited. iOS gained no `updatedAt` column.

## Deferred or blocked

| Task | Id | Why it was not started |
| --- | --- | --- |
| Replace the checksum marker with a real store stage | `ft-6b64bde16351c1ffd2368cdcdd98c01a` | Ready. Decision recorded: a pre-`savedAt` store can exist; migrate a V12 fixture. Implementation not started (schema migration). |
| A wiped library comes back, and a failed mirror looks empty | `ft-fc4016816aa8489a7225ae12d8313f2b` | Ready. Decision recorded below. Implementation not started. It stays off the last-writer-wins spike. |
| Record baselines for scan, download, and mirror size | `ft-bc4b7c7126b7307832b43b99ec1b3ccf` | Ready, revision 1. Its assertions assume the one-pass desk scan, the download cap, and the Android pull truncation. Those behavior branches are in review and unmerged. Running it now would encode the wrong baseline. The desk-scan millisecond budget lives on this card. |
| Stop one X account from replacing another account's row | `ft-7f26d63d00b36d667abdf768e8bac949` | Backlog. Decision recorded: composite `(userId, tweet id)`. Implementation not started (schema migration). |
| Choose the default for assistant edits | `ft-c9b61801cf6210fcb8fb74eeaf93d27f` | Backlog. Decision recorded: a missing preference does not allow writes. Implementation not started. |
| Refuse to publish a package signed with the ad-hoc identity | `ft-4846567b5d0f20c1ad868c9f1701ccac` | Backlog. Decision recorded: fail closed, with an explicit local ad-hoc flag that cannot call the package ready. Implementation not started. |

No in-progress incident card was touched. Pre-existing review cards were left alone: dedupe data-loss `ft-8439a74ec6290d099626d193ab7e2b6c`, savedAt `ft-0ced7efa58dc827e369cf41cc784d213`, last-writer-wins spike `ft-7e89188550b9206b5996e3339e11a6da`, PKCE `ft-29d290a044f926d942af8aa4dad8a246`, Android fuzzy-duplicates `ft-11eda1e7497e4e934250cd404f42dad4`, docs `ft-def852ff196ff636465cfb457e899c93`, land in-flight `ft-d5c4e4bb770fb6ab1fd25463d67b291a`. Inbox chores `ft-fdfaeba843731246b29dc6b7fb71594d` and `ft-549a19a598d5fe0ccae87e3040aadcd3` were not this backlog.

## Benchmark deltas

| Path | Result |
| --- | --- |
| Short-duplicate budget | Debug `-Onone`, 200 bookmarks, **+1.15%**. Under the 5% line. |
| Non-finite ranking | Swift `-O` cosine 0.532 → 0.569 ms (**+6.8%**). Written justification: over 5%, noisy single sample. Top-k 1.320 → 1.245 ms (−5.7%). Implementer-reported, not re-run this wave. |
| Hotkey, share, keychain, OAuth, post filter, research, desk sign-out | No hot-path bench. Each change is one registration, one string check, or one sign-out gate. |
| Download cap | No bench. One hostname scan on a one-shot download. 30/30 `EmbeddingModelDownloadTests`. |
| DNS | No bench. One `getaddrinfo` per fetch. 57/57 `PageTitleFetcherTests`. |
| URL shape | No bench. One parse of a captured token. |
| Pipeline deadline | No bench. One deadline race per run. 47 tests in `LibraryPipelineBudgetTests` + `DeskOverhaulTests` after the flake assertion change. |
| Android sweeper, iOS sweeper | No bench. One sweep cycle. |
| Desk scan | A second full-library scan was removed. The card committed a ≥2000-row fixture and a once-scan counter. The millisecond number was not measured. |
| Analyzed body | No bench. One row merge. |

## New tasks filed

`ft-e73dca66e89de31ffb3eadb707d7b60e` (Apple link sweeper scoped to the signed-in user) was filed earlier in this run and is now in review at revision 3. No other card was filed. The `Long.MAX_VALUE` wrap was fixed on the analyzed-body card instead of becoming a new task.

## Fable's decisions

- Research: a signed-out read is `notSignedIn`. An empty user id is not an owner and is not deleted. A caller-supplied user id on `save_research` is ignored. Match the exact string. `Date()` / `UUID()` in `saveResearch` stay.
- Download cap: 384 MiB ceiling. `MIN_MODEL_BYTES` stays 1_000_000. https only, host `huggingface.co` or a dotted suffix `.huggingface.co` after lowercasing and stripping trailing dots, then only ASCII letters, digits, `.`, and `-`. Re-check every hop. A short `Content-Length` must not hide an over-cap body. `download()` still maps cancellation to a failed download and cleanup. Hyphen-edge labels and a punycode host that still ends in `.huggingface.co` stay allowed.
- DNS: `PublicHostPolicy` stays a pure textual check and does not resolve. `PageTitleFetcher` resolves through an injected per-call resolver (default 2s) before connecting and on every redirect hop. Any failed, empty, timed-out, or cancelled lookup means do not connect. Kotlin and the classification rules stay as they are.
- Android sweeper: scope selection and delete to the signed-in id. A blank id sweeps nobody. The cursor is keyed by user id. `firestore.rules` and the primary key stay. NBSP-only notes stay because `TRIM` is ASCII-only.
- Share filter: a string is a link only when it contains `://` or the scheme is `file`, `javascript`, or `data`. Keep only http/https with a non-empty host. Return the trimmed original. `TODO: buy milk` and `C:\Users\a` stay plain text.
- Hotkey: one process-wide `MacHotKeyController.shared`. Settings call `setEnabled` and must not replace `onFire`. Carbon `OSStatus` is checked.
- Desk sign-out: a sign-out that lands inside `assignToSpace` after a successful insert that happened while still signed in keeps that row.
- Pipeline: the deadline does not join the work task. A later vector is discarded. The flake `aStuckEmbedIsUnfinishedAndLaterStagesStillRun` accepts 0 or 1 embed entries, because an immediate fake clock can cancel the unstructured embed before its body. `PipelineClock.system` uses `Task.sleep`.
- URL fixture `ios/CurioTests/Fixtures/captured-urls.txt` is the spec. A NUL anywhere in the raw token is nil on both platforms. Host letters are Lu, Ll, Lt, Lm, Lo. Kotlin `Character.isLetter` stays. `host2048` is kept, `host2049` is nil.
- Desk scan: one parse and one body step per `setQuery`. The numeric millisecond budget is the bench card's job. Space export with an empty query stays off the keystroke path.
- iOS sweeper: one trimmed user id per cycle. Nil, empty, and whitespace (including NBSP) sweep nobody and do not touch a cursor. The cursor key is `curio.sweeper.cursor.v2.` plus that id. The legacy key is never read. ZWSP-only trimming to empty is fail-safe (signed out). `try? await Task.sleep` stays; `isStopped` still stops the cycle.
- Analyzed body: do not add an iOS `updatedAt` column. That would be a schema migration. Android moves the existing stamp only when the text changes, with the step saturated at `Long.MAX_VALUE`. Clear the iOS embedding in the X-fetch write, in the same store turn, and leave `apply` alone so cloud pull keeps vectors.

## Owner decisions

Recorded 2026-10-13. Implementation of these is not started. Schema migrations stay unstarted until a later pass.

1. **Two X accounts, one device** (`ft-7f26d63d00b36d667abdf768e8bac949`). Composite local key `(userId, tweet id)`. The tweet id stays the tweet id. Namespaced ids would break every caller that treats `id` as the X id. A custom token whose Firebase uid equals the X user id needs a backend and would widen who can address a subtree; `firestore.rules` already requires `request.auth.uid == userId` and stays unchanged. Logout is not a library wipe: both accounts' rows stay on disk and the UI shows the signed-in user. A cloud document with a missing or blank `userId` still imports into the signed-in library (shipped builds write the field; old docs under the anonymous uid must not vanish). A present, different `userId` is dropped.

2. **Assistant edits** (`ft-c9b61801cf6210fcb8fb74eeaf93d27f`). A missing preference does not allow writes. Explicit true allows. Explicit false denies. iOS and Android move to the Mac default. An already-saved true or false is left as the user set it. No other permission changes.

3. **Release signing** (`ft-4846567b5d0f20c1ad868c9f1701ccac`). No Developer ID: the script exits non-zero and writes no zip and no dmg. An explicit ad-hoc flag may sign a local install and must not say the package is ready to distribute, and CI must not upload that artifact. A nested `codesign` failure fails the script. The GitHub release stays a draft until the uploaded archive is notarized. An Android release job with no keystore uploads nothing and does not fall back to the debug keystore. Local debug builds may still use the debug keystore.

4. **Pre-`savedAt` stores** (`ft-6b64bde16351c1ffd2368cdcdd98c01a`). A store from before `savedAt` can exist (local and development installs). Do not record that none exist. The fixture is a V12 store, the stage before `savedAt`. The next added column is a versioned stage whose models differ, not a marker type added to change a checksum. Release does not delete the store when migration fails.

5. **Last-writer-wins** (`ft-7e89188550b9206b5996e3339e11a6da`). Do not implement it yet. Cloud documents sit under a per-device anonymous uid, so there is no second writer. When a shared identity exists, use per-field stamps for `isFavorite`, `isSavedForLater`, and manual `spaceId` (adopt a remote space only when that space exists locally). Notes stay on the device and are not pushed. Android's `updatedAt` is a last-write stamp, not a curation clock, so it is not the LWW clock. The clock is the hybrid logical clock in `docs/design/sync-last-writer-wins.md`. Equal stamps do not let the cloud win. Retire Android "local always wins" and iOS "OR" for those flags in that same change. The spike stays in review.

6. **iOS `updatedAt`.** Do not add the column. Analysis drop does not need it. Curation, when it syncs, gets the per-field stamps above.

7. **Wiped library** (`ft-fc4016816aa8489a7225ae12d8313f2b`). `clearAll` deletes that user's cloud bookmark documents under the install's anonymous uid, and a later pull does not reinsert ids cleared in that operation even if the cloud delete has not landed yet. A failed delete stays visible to the caller. This is not a logout wipe and it is not the LWW spike.

## Leftovers

- `audit/pipeline` worktree `/Users/bharath/.grok/worktrees/apps-curio/subagent-01a137d6-2037-7f73-8c56-f9c21ab3c188` still has uncommitted `macos/CurioMacTests/DeskOverhaulTests.swift` (sign-out race tests past the committed 1027 lines) and an untracked `AUDIT_REPORT.md`. Those lines are not part of the pipeline review commit `25f194e`.
- `audit/ios-sweeper` changed the `UndoSpaceRepository` stub in `DeskOverhaulTests.swift` by a `userId` parameter only. That will conflict with the uncommitted pipeline copy on a later merge.
- Main's only untracked file before this report was `AUDIT_REPORT.md`. This file is the other one. Neither is committed.
