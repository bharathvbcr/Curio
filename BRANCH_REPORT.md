# Branch consolidation report

Date: 2026-10-13. Repository: `/Users/bharath/Code/apps/Curio`. Local only. `origin` was not updated.

HEAD is `3747354a64ac1f1fce2b6f36715bd9173fb44df4` on `main`, 190 commits ahead of `origin/main`. The pre-merge main used for the inventory is `6088aa636a81fba0eeeb01080636736488cc51df` (`refs/backup/2026-10-13/main`).

`git fsck --no-dangling` exited 0 with no output, both after the fix commits and again after the branch names were removed. GitPulse Insights after the deletion: one worktree, branch `main`, collisions `ok` with 0 overlapping files, sessions `ok`. The live session is still Claude pid 40305, idle, cwd this checkout, on `main`. The only local branch left is `main`.

## Inventory

Counted against pre-merge main. Every last commit is by BHARATH CHANDRA VADDARAM. `git worktree list` has only this checkout, on `main`. No audit branch is checked out in a registered worktree. No task is `in_progress` (GitPulse list, this session). Every audit task below is still `review`. `git cherry` against pre-merge main returned only `+` lines, so none of these tips is patch-equivalent to main.

There is one remote branch, `origin/main`. It was not part of the merge set and was not deleted.

| Branch | Ahead | Behind | Last commit | Merged into pre-merge main | Worktree / dirty | Live agent | Task | Class |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| main | 0 | 0 | 2026-10-12 17:26:21 -0700 | yes | this checkout; 2 untracked reports | pid 40305 idle | none | keep |
| audit/analyzed-body | 6 | 0 | 2026-10-13 22:28:29 -0500 | no | none | no | `ft-8d3d64c9b9daceb83dfa0da38288fcaf` review | mergeable tip |
| audit/desk-scan | 11 | 0 | 2026-10-13 21:33:16 -0500 | no | none | no | `ft-f8ff0e8442c0adb1567b0c428cc24ad8` review | mergeable tip |
| audit/desk-signout | 4 | 0 | 2026-10-13 19:18:25 -0500 | no | none | no | `ft-f1b75cc4045b6453e15940af81b42a38` review | contained in desk-scan |
| audit/download-cap | 3 | 0 | 2026-10-13 19:58:14 -0500 | no | none | no | `ft-90dde9afc6f7e9dcb0004a52ff091af3` review | mergeable |
| audit/hotkey | 2 | 0 | 2026-10-13 17:51:21 -0500 | no | none | no | `ft-e82c493e24f1052e37ba2fa1fb09220d` review | contained in desk-scan |
| audit/ios-sweeper | 2 | 0 | 2026-10-13 21:39:05 -0500 | no | none | no | `ft-e73dca66e89de31ffb3eadb707d7b60e` review | contained in analyzed-body |
| audit/keychain-rollback | 2 | 0 | 2026-10-13 18:33:38 -0500 | no | none | no | `ft-dd04db96d7c54f600670cc973ba71ffb` review | mergeable |
| audit/nonfinite-scores | 2 | 0 | 2026-10-13 18:37:49 -0500 | no | none | no | `ft-29744d9eba8fbae0fbcb304691dbfd55` review | mergeable |
| audit/oauth-recreate | 2 | 0 | 2026-10-13 18:23:19 -0500 | no | none | no | `ft-560e057f7d94a10f94d20ccd50139480` review | mergeable |
| audit/pipeline | 9 | 0 | 2026-10-13 21:00:06 -0500 | no | none registered; clone has an uncommitted test delta | no | `ft-1646acaa912cb6cafce028524fba7451` review | contained in desk-scan (committed tip only) |
| audit/post-filter | 2 | 0 | 2026-10-13 18:13:17 -0500 | no | none | no | `ft-e267a5c7f83460965ff849fc3a47074f` review | mergeable |
| audit/research-card | 2 | 0 | 2026-10-13 19:00:57 -0500 | no | none | no | `ft-bbad87139c8f96b8d15eefd62a416dc9` review | mergeable |
| audit/share-scheme | 3 | 0 | 2026-10-13 17:53:13 -0500 | no | none | no | `ft-a3a1f32bb10a124598cf88db642cd58e` review | mergeable |
| audit/short-duplicates | 2 | 0 | 2026-10-13 17:41:48 -0500 | no | none | no | `ft-f7a5822625bdc5b3329263ea7c244c6c` review | mergeable |
| audit/sweeper-user | 2 | 0 | 2026-10-13 19:29:49 -0500 | no | none | no | `ft-8aac35b552329f732e519dbdb27c381a` review | mergeable |
| audit/title-dns | 3 | 0 | 2026-10-13 20:07:36 -0500 | no | none | no | `ft-7acfcbe3c543edfce7944f5803a17641` review | mergeable |
| audit/url-shape | 5 | 0 | 2026-10-13 20:47:00 -0500 | no | none | no | `ft-16dec515ab0dc8ad1233f1e629c68cb0` review | mergeable |

Containment was checked with `git merge-base --is-ancestor`: `audit/hotkey`, `audit/desk-signout`, and `audit/pipeline` are ancestors of `audit/desk-scan`. `audit/ios-sweeper` is an ancestor of `audit/analyzed-body`. All 17 tips are ancestors of current HEAD.

Fable reviewed that classification and kept it. Nothing was marked superseded. The uncommitted pipeline test delta stays off `audit/pipeline` and off main. Ambiguous items were kept: the pipeline delta, the Grok clones, and every non-audit GitPulse card.

Seventeen extra checkouts under `/Users/bharath/.grok/worktrees/apps-curio/` each have their own `.git` and are not registered worktrees. They were not deleted and were not committed. The pipeline clone is the dirty one. Its extra `DeskOverhaulTests.swift` tests are saved as a patch (below) and are not on main. Each clone also has an untracked `AUDIT_REPORT.md`, which was not committed.

## Backups

Backup refs, all commits unless noted:

| Ref | Object |
| --- | --- |
| `refs/backup/2026-10-13/main` | `6088aa636a81fba0eeeb01080636736488cc51df` |
| `refs/backup/2026-10-13/audit/analyzed-body` | `c8320d63f5e709c828b60bdb35bb3d98d24d21ca` |
| `refs/backup/2026-10-13/audit/desk-scan` | `105225fe65ad839aa697224d30ce873d96e5163d` |
| `refs/backup/2026-10-13/audit/desk-signout` | `99992b01e93ece51f1aaf27e84d4cedc284bf099` |
| `refs/backup/2026-10-13/audit/download-cap` | `11a8582f283bc0dcda132ee8f959eb94d5c02d88` |
| `refs/backup/2026-10-13/audit/hotkey` | `992089faeccee008bc024a1acd76f4d73e39d0d8` |
| `refs/backup/2026-10-13/audit/ios-sweeper` | `03b20fbe69e8fc6ff2b30c084b60fc27f7d2adff` |
| `refs/backup/2026-10-13/audit/keychain-rollback` | `b525c8fd267ea6e7b4033adb29e41f20d744e24b` |
| `refs/backup/2026-10-13/audit/nonfinite-scores` | `50832e7be55fd2031a987308d11e12d26d1b3b9e` |
| `refs/backup/2026-10-13/audit/oauth-recreate` | `561f792a103363d874f4839b57be5dc40443e313` |
| `refs/backup/2026-10-13/audit/pipeline` | `25f194ebffef2d5b373107b250ea1d1d530056d0` |
| `refs/backup/2026-10-13/audit/post-filter` | `c8637d0a90a36592b05bae563051243e047a8052` |
| `refs/backup/2026-10-13/audit/research-card` | `fca9040bf450126af16b192902fccb5a7aac4102` |
| `refs/backup/2026-10-13/audit/share-scheme` | `2fd8b060ab9725a6816f57bb0ac9c19c228ac078` |
| `refs/backup/2026-10-13/audit/short-duplicates` | `5063c364af1ae24be25cdb2017695d6746e95bae` |
| `refs/backup/2026-10-13/audit/sweeper-user` | `c711ce88eba20dad7aaeff335fc709906e5baf6a` |
| `refs/backup/2026-10-13/audit/title-dns` | `1a36e99e0a84d538a69ab5f8eae463a680e38753` |
| `refs/backup/2026-10-13/audit/url-shape` | `2bab62e560c3fe986315fd5fbdd41d46d39c6038` |
| `refs/backup/2026-10-13/bundle-blob` | blob `c0721000c84aab553041ab3443083f8d9cbf0894` |
| `refs/backup/2026-10-13/pipeline-patch-blob` | blob `0a55c1dae8979e1e6ce78d65e23ab28effba4685` |

In-repo bundle: `build/backups/curio-branches-2026-10-13.bundle` (4.5M). `git bundle verify` says it is okay, contains 36 refs, and records a complete history. The same bytes are the `bundle-blob` above. The pipeline delta is `build/backups/pipeline-DeskOverhaulTests-uncommitted.patch` and the `pipeline-patch-blob` above. `build/backups/backup-refs.txt` lists the refs.

A bundle outside the repo was refused three times by the write gate (`path.outside_root`, target `/Users/bharath/Code/apps/Curio-backups`). Nothing was created there. The in-repo bundle and the backup refs are the copies that exist. A third attempt, just before deletion, failed the same way.

## Pending work

No registered dirty worktree belonged to a finished agent. The only registered checkout is this one, which has the live idle session. Its untracked `AUDIT_REPORT.md` and `BUILD_REPORT.md` were left untracked. This report is untracked too.

The pipeline clone's extra tests were not committed. Fable's condition was that a new commit on `audit/pipeline` would stop that tip being an ancestor of `audit/desk-scan`. The delta has no test run on record. Apply it later, on main, from the patch, if you want those tests.

## Merges

History style in this repo is `--no-ff`. Order was the one Fable gave: small independent fixes, then the tips that contain the others, `audit/desk-scan` last. Each command was `git merge --no-ff <branch>` on main. Every merge finished. None stopped for a conflict. A search of the tree found no `<<<<<<<` markers. Opus was not asked to review a resolution, because there was no conflicted hunk.

| Merge commit | Branch |
| --- | --- |
| `705db34ee98e5bb89f59f50c7a62924d4050f68e` | audit/keychain-rollback |
| `a61586fd27cc53b5f42633e5cdf3fb01d65a7598` | audit/nonfinite-scores |
| `0a9ac4544350480b051400e468cdc0a9a6472325` | audit/research-card |
| `e641a7a36d12391de4bb21da139b2679d11658d5` | audit/download-cap |
| `83798aa164b68c8e976f58e2cf32915be0dba740` | audit/title-dns |
| `d2a39831f426d3f9006a6728612123e218749956` | audit/short-duplicates |
| `31186e832794375ba49d9695099047260194c5b6` | audit/oauth-recreate |
| `68bac39a876a591c9d58044bdef0caebc7440927` | audit/analyzed-body |
| `af6c2cfe5ac55f9c5cb4f15c1cdcaf74ff4b27d8` | audit/sweeper-user |
| `f961cf7ebf7b59f676919d05e29edb6a35b7b5a5` | audit/share-scheme |
| `2c583edc59860ec4d37cc11cc650307923db777e` | audit/post-filter |
| `4b7c2f877e3208a64a55721fde2f7399180b4067` | audit/url-shape |
| `232d578cb6f7d6810c8474747af5a3446dcac86f` | audit/desk-scan |

`audit/hotkey`, `audit/desk-signout`, and `audit/pipeline` landed because they are inside `audit/desk-scan`. `audit/ios-sweeper` landed because it is inside `audit/analyzed-body`.

Both sides of the overlapping work are still present on HEAD: `deleteIfStillSweepable` takes `userId` (`BookmarkDao.kt`), `dropEmbeddingOnTextChange: true` is the X-fetch path (`XFetchMergeTests.swift`, `BookmarkStore.swift`), `firstCapturedLink` / `CapturedLink.first` is the shared link decision, and `setQuery` is the one-pass desk filter (`MacDeskModel.swift`).

There is no `ci:local`. The gates that exist were run once on the integrated tree `232d578`, not between each merge:

- Android `./gradlew :app:testDebugUnitTest`: 63 result files, 565 tests, 0 failures, 0 errors, 0 skipped. `BUILD SUCCESSFUL in 5m 40s`. Log: `build/agent-logs/consolidate-android.log`.
- iOS `xcodebuild test` scheme Curio: `** TEST SUCCEEDED **`. Log: `build/agent-logs/consolidate-ios.log`.
- Mac scheme CurioMac, first run: `** TEST FAILED **`. `HardeningTests.swift` calls `waitUntil`, and CurioMacTests did not compile `AsyncTestHelpers.swift`. Log: `build/agent-logs/consolidate-mac.log`.

## Fixes after the merges

The Mac target was red on the merge commit, so these two commits are on main. They do not reset any merge.

`54588ea0cf899eaca3c9a6cb369fa405f243b212` `fix(mac): compile the sweeper wait helper with the shared hardening tests`

`macos/project.yml` now lists `../ios/CurioTests/AsyncTestHelpers.swift` beside `HardeningTests.swift`. The iOS target compiles the whole test directory, which is why iOS was already green. The generated `macos/CurioMac.xcodeproj` is gitignored and was regenerated.

`3747354a64ac1f1fce2b6f36715bd9173fb44df4` `fix(mac): treat an uppercase scheme as the same saved link`

`SaveDedupeParityTests` expected `HTTPS://example.com/a` not to match `https://example.com/a`. That was true of the old Mac regex `https?://`, which is case-sensitive, so `firstURL` returned nil. `firstURL` now calls `CapturedLink.first`. That matcher uses a case-insensitive scheme (`CapturedLink.swift` `.caseInsensitive`; the fixture `captured-urls.txt` keeps `HTTPS://Example.COM/...`). `DuplicateDetector.normalizedURL` lowercases the scheme, so the saved link matches. The desk and the menu bar already agreed with each other (both said duplicate). The oracle row was the stale side. Path case stays distinct: `https://example.com/A` is still not a duplicate. This is an expectation correction, not a deleted assertion.

Mac re-run after both edits, before the commits, on that same tree: 469 tests in 25 suites passed. `** TEST SUCCEEDED **`. Log: `build/agent-logs/consolidate-mac3.log`. The focused `SaveDedupeParityTests` run also passed (3 tests). Android and iOS were not re-run after these two Mac-only edits.

## Conflicts

None. No file was taken with ours or theirs.

## Deleted

`git branch -d` removed all 17 names. Each tip was an ancestor of HEAD and matched its backup ref. `-d` accepted every one. No `-D`. No worktree was removed. No remote branch was deleted. The Grok clones were left in place. GitPulse cards were left in `review`. HEAD stayed `3747354a64ac1f1fce2b6f36715bd9173fb44df4`.

| Branch | Was | Backup ref |
| --- | --- | --- |
| audit/analyzed-body | `c8320d63f5e709c828b60bdb35bb3d98d24d21ca` | `refs/backup/2026-10-13/audit/analyzed-body` |
| audit/desk-scan | `105225fe65ad839aa697224d30ce873d96e5163d` | `refs/backup/2026-10-13/audit/desk-scan` |
| audit/desk-signout | `99992b01e93ece51f1aaf27e84d4cedc284bf099` | `refs/backup/2026-10-13/audit/desk-signout` |
| audit/download-cap | `11a8582f283bc0dcda132ee8f959eb94d5c02d88` | `refs/backup/2026-10-13/audit/download-cap` |
| audit/hotkey | `992089faeccee008bc024a1acd76f4d73e39d0d8` | `refs/backup/2026-10-13/audit/hotkey` |
| audit/ios-sweeper | `03b20fbe69e8fc6ff2b30c084b60fc27f7d2adff` | `refs/backup/2026-10-13/audit/ios-sweeper` |
| audit/keychain-rollback | `b525c8fd267ea6e7b4033adb29e41f20d744e24b` | `refs/backup/2026-10-13/audit/keychain-rollback` |
| audit/nonfinite-scores | `50832e7be55fd2031a987308d11e12d26d1b3b9e` | `refs/backup/2026-10-13/audit/nonfinite-scores` |
| audit/oauth-recreate | `561f792a103363d874f4839b57be5dc40443e313` | `refs/backup/2026-10-13/audit/oauth-recreate` |
| audit/pipeline | `25f194ebffef2d5b373107b250ea1d1d530056d0` | `refs/backup/2026-10-13/audit/pipeline` |
| audit/post-filter | `c8637d0a90a36592b05bae563051243e047a8052` | `refs/backup/2026-10-13/audit/post-filter` |
| audit/research-card | `fca9040bf450126af16b192902fccb5a7aac4102` | `refs/backup/2026-10-13/audit/research-card` |
| audit/share-scheme | `2fd8b060ab9725a6816f57bb0ac9c19c228ac078` | `refs/backup/2026-10-13/audit/share-scheme` |
| audit/short-duplicates | `5063c364af1ae24be25cdb2017695d6746e95bae` | `refs/backup/2026-10-13/audit/short-duplicates` |
| audit/sweeper-user | `c711ce88eba20dad7aaeff335fc709906e5baf6a` | `refs/backup/2026-10-13/audit/sweeper-user` |
| audit/title-dns | `1a36e99e0a84d538a69ab5f8eae463a680e38753` | `refs/backup/2026-10-13/audit/title-dns` |
| audit/url-shape | `2bab62e560c3fe986315fd5fbdd41d46d39c6038` | `refs/backup/2026-10-13/audit/url-shape` |

## Kept

| Branch or checkout | Reason |
| --- | --- |
| main | Live idle session pid 40305. Current line of work. |
| origin/main | Only remote branch. Not pushed. Not deleted. |
| backup refs under `refs/backup/2026-10-13/` | The deleted names. Not branches. Left in place. |
| pipeline uncommitted tests | Flagged. Not on the committed tip. Patch saved. |
| Grok clones | Separate git dirs, not registered worktrees. Not in use by a live session here. Left alone. |
| non-audit review cards | No branch in this set. Left in review: dedupe data-loss `ft-8439a74ec6290d099626d193ab7e2b6c`, savedAt `ft-0ced7efa58dc827e369cf41cc784d213`, last-writer-wins `ft-7e89188550b9206b5996e3339e11a6da`, PKCE `ft-29d290a044f926d942af8aa4dad8a246`, fuzzy duplicates `ft-11eda1e7497e4e934250cd404f42dad4`, docs `ft-def852ff196ff636465cfb457e899c93`, land in-flight `ft-d5c4e4bb770fb6ab1fd25463d67b291a`. |
| ready / backlog / inbox cards with no branch | Left alone. Includes checksum stage, wiped library, baselines, two-account key, assistant default, ad-hoc signing, and the two inbox chores. |

No release branch exists in this checkout.

## Blocked

No merge was aborted. The Mac suite was red twice and is green on the committed fixes.

Still open, and needs you:

1. Copy `build/backups/curio-branches-2026-10-13.bundle` somewhere outside this repo if you want a copy the write gate would not let this session create. The backup refs already hold the same tips.
2. Decide whether to apply `build/backups/pipeline-DeskOverhaulTests-uncommitted.patch` onto main. It adds pipeline tests that are not in the merged `DeskOverhaulTests.swift`.
3. Say if main should be pushed. It is 190 commits ahead of `origin/main`.

DevMap's store is generation 269, `is_fresh` false, reason `stored extraction payload is obsolete; rebuild with the current analyzer`. File-level impact from that store is a lower bound. The merge overlap check used `git merge-tree` and ancestry, which Fable accepted. A gap for `devmap_impact` was recorded earlier as `branch-consolidate-blast-2026-10-13`.

## Restore

Restore any deleted name with the backup ref. Example:

```sh
git branch audit/keychain-rollback refs/backup/2026-10-13/audit/keychain-rollback
```

Use the same form for each branch in the deleted table. Pre-merge main:

```sh
git branch backup-main-2026-10-13 refs/backup/2026-10-13/main
```

The bundle, if the working-tree file is gone:

```sh
git cat-file blob c0721000c84aab553041ab3443083f8d9cbf0894 > curio-branches-2026-10-13.bundle
git bundle verify curio-branches-2026-10-13.bundle
git fetch curio-branches-2026-10-13.bundle 'refs/heads/*:refs/backup/restore/*'
```

The pipeline test delta:

```sh
git cat-file blob 0a55c1dae8979e1e6ce78d65e23ab28effba4685 > pipeline-DeskOverhaulTests-uncommitted.patch
```
