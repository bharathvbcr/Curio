# Last-writer-wins for curation on cloud pull (ft-7e89)

Status: spike, design only. Nothing here is implemented. Known-issue tests that pin today's
behaviour and flip when this lands:

- Android `app/src/test/java/com/example/CloudPullCurationLwwKnownIssueTest.kt` (`assertThrows`).
- iOS `ios/CurioTests/CloudPullCurationLwwKnownIssueTests.swift` (`withKnownIssue`).

Both use the same convention: the post-fix expectation is asserted inside a wrapper that fails once
the bug is fixed, so the suite is green today and breaks on purpose when LWW lands. Neither asserts
the bug itself.

Evidence labels: **[verified]** read in the code at the cited line; **[inferred]** follows from
the cited code but was not run; **[unverified]** a claim about external behaviour I did not check.

## 0. Read this first: two blockers and one reframing

1. **Cross-device sync does not exist today, so LWW has nothing to arbitrate in production.**
   Cloud documents live at `users/{authUid}/bookmarks/{id}` where `authUid` is a Firebase
   *anonymous* uid (`FirebaseSyncManager.kt:55-88`, `FirebaseSyncManager.swift:11-17` and `:67-69`).
   Two devices get two uids and two disjoint subtrees. The code says so itself: "sync is per-device ...
   Cross-device sync would require a custom token whose uid == X userId (needs a backend)"
   (`FirebaseSyncManager.kt:84-86`). `firestore.rules:1-13` says the same, and the Mac target ships a
   no-op mirror for this reason (`BookmarkCloudMirror.swift:3-5`). [verified] Everything below is
   dormant until a shared identity path lands. That is a separate, security-relevant decision
   (it widens who can address a subtree) and must not be bundled into this work.
2. **The push side destroys remote edits before any merge rule can help.** Step 3 of every sync
   pushes *all* local rows (`BookmarkRepositoryImpl.kt:417-419`, `BookmarkRepositoryImpl.swift:344-347`)
   with `updatedAt = serverTimestamp()` and `SetOptions.merge()` (`FirebaseSyncManager.kt:108-121`,
   `FirebaseSyncManager.swift:77-91`). Once two devices share a subtree, device A's routine sync would
   overwrite device B's `isFavorite`/`spaceId` in the cloud with A's stale values and re-stamp the
   document as newest. A pull-side LWW rule alone cannot fix that. LWW needs a **push-side change**:
   push only rows with local curation edits newer than what the cloud holds (section 6). [verified
   for the push-all behaviour; the overwrite consequence is inferred]
3. **Reframing: the existing `updatedAt` cannot be the curation clock.** Android's `updatedAt` is
   maintained by SQL triggers on *every* INSERT/UPDATE (`AppDatabase.kt:124-155`, "every write
   path is stamped"), including embedding backfill, analysis, OCR and the pull merge itself, which
   writes with `OnConflictStrategy.REPLACE` (`BookmarkDao.kt:52`) and so fires the insert trigger.
   [verified: the migration comment says REPLACE re-fires the insert trigger,
   `AppDatabase.kt:127-129`; `Migration12To13Test` asserts both triggers stamp.] So it means "last
   time anything touched this row on this device", not "last time the user edited curation".
   Consequence [inferred]: the `updatedAt = maxOf(existing.updatedAt, cloudStamp)` at
   `BookmarkRepositoryImpl.kt:200` is overwritten by the trigger when the merged row is inserted, and a
   background embedding write would make a stale local row look newer than a genuine remote edit. iOS
   has no `updatedAt` at all (`BookmarkModel.swift`; the "no updatedAt column" TODO is at
   `BookmarkRepositoryImpl.swift:185`). Curation needs its own stamps, set by application code.
   *Update:* the insert trigger now stamps only a row inserted unstamped (`updatedAt <= 0`), so a
   cloud-pull or X-sync write that carries a stamp keeps it (`StampSemanticsTriggersOnTest`); the
   "any touch" meaning of `updatedAt` for UPDATEs and creations is unchanged, so it is still not a
   curation clock.

## 1. Current behaviour

| Concern | Android | iOS |
|---|---|---|
| Cloud pull merge | `mergeCloudPull` `BookmarkRepositoryImpl.kt:154-201`. Content fields: cloud wins only if `cloudStamp > existing.updatedAt` (`:170`), blank never erases (`pick`, `:132`). Curation copied from local unconditionally (`isFavorite :196`, `spaceId :198`, `notes :199`). | `mergeCloudPull` `BookmarkRepositoryImpl.swift:1180-1213`. Cloud wins content where non-nil. `spaceId`/`notes` local (`:1210-1211`), `isFavorite = existing \|\| fresh` (`:1205`). |
| Cloud stamp available to merge | Yes: `CloudPullSnapshot.updatedAtById` from the document's `updatedAt` (`FirebaseSyncManager.kt:203`). | No: `pullBookmarks` returns bare `[Bookmark]` (`BookmarkCloudMirror.swift:9`). |
| Cloud curation read back | **No.** `mapDocument` (`FirebaseSyncManager.kt:220-247`) and the entity built at `BookmarkRepositoryImpl.kt:246-258` never read `isFavorite`, `isSavedForLater` or `spaceId`. | Yes for flags and `spaceId` (`FirebaseSyncManager.swift:190-192`); never `notes`. |
| Curation pushed | `isFavorite`, `isSavedForLater`, `spaceId` (`:113-115`). `notes` not pushed. | Same plus `savedAt` (`:83-90`). |
| Which edits trigger a push | `setFavorite`/`setSavedForLater` mirror (`:607-616`). `updateNotes` is "intentionally not mirrored" (`:619-624`). `assignToSpace` does not mirror (`:678-681`); it still rides the next sync's push-all. | `setFavorite`/`setSavedForLater` mirror (`:607-620`); `updateNotes` (`:625-631`) and `assignToSpace` (`:729-732`) do not. |
| Delete | Local delete plus hard `batch.delete` in Firestore (`BookmarkRepositoryImpl.kt:488-499`, `FirebaseSyncManager.kt:264`). | Same (`FirebaseSyncManager.swift:206`). |

Pull never deletes local rows on either platform, and push re-creates any local row, so a delete
on device B cannot reach device A and A's next push resurrects it [inferred from the two rows above].

The two platforms also disagree on flags: Android's `CloudPullMergeHardeningTest` ("favorites stay
local even when cloud is newer", `:155-170`) locks local-wins, the merge KDoc at `BookmarkRepositoryImpl.kt:143-145`
explains why (the old OR-merge resurrected unfavourited items), while iOS still OR-merges.
ft-7e89 must settle one rule (section 3) and update that test.

### 1a. `createdAt` rule on cloud pull (implemented, both platforms)

`createdAt` is the post time. It is not a curation field, carries no LWW stamp, and the same rule
applies on both platforms: **a non-zero local `createdAt` wins; the cloud value fills a zero (or
missing) local one.** A cloud `createdAt` of 0 never erases a local value.

| | Rule | Where |
|---|---|---|
| Android | `createdAt = if (existing.createdAt != 0L) existing.createdAt else cloud.createdAt` | `BookmarkRepositoryImpl.kt` `mergeCloudPull` |
| iOS | `createdAt: existing.createdAt != 0 ? existing.createdAt : fresh.createdAt` | `BookmarkRepositoryImpl.swift` `mergeCloudPull(fresh:existing:userId:)`; tests in `CloudPullMergeTests` ("createdAt rule") |

Reason: the X sync is the authority for the post time and a user reorder never touches it
(reorder moves `savedAt`, section 2), so an existing local value is already correct; only a row
that never had one needs filling. Before this, iOS kept `existing.createdAt` unconditionally, so a
local 0 stayed 0, while Android took the cloud value unconditionally.

## 2. What counts as a curation edit

A *curation edit* is a deliberate user change to data that exists only because the user made it
and that the app cannot re-derive.

| Field | Android | iOS | In scope | Notes |
|---|---|---|---|---|
| `notes` | `BookmarkEntity.notes` | `BookmarkModel.notes` | yes | User-authored text; highest loss cost. Not synced today (privacy choice, `BookmarkEntity.kt` comment "Local-only; not cloud-mirrored"). Syncing it is a product/privacy decision, flag it. |
| `spaceId` | `BookmarkEntity.spaceId` | `BookmarkModel.spaceId` | yes, manual only | Written by `assignToSpace` (manual) *and* by `fileByRules`/`applySpaceRules` (automatic, `BookmarkRepositoryImpl.kt:685-700`). Automatic filing must **not** stamp: a background rule on A would otherwise beat B's manual filing. `CategorySpaces.bookmarkEligibleForRuleFiling` (`CategorySpaces.kt:28`) already treats AI category Spaces as overwritable, so they carry no user intent either. |
| `isFavorite` | yes | yes | yes | |
| `isSavedForLater` | yes | yes | yes | |
| `category` (manual bulk change via `updateCategoryForIds`, `:505-508`) | yes | yes | no | Shares a column with AI categorisation; cannot tell intent apart. Keep current content rules. |
| `tags`, `title`, `summary` | | | no | Content fields; keep the existing recency+blank-guard rule. |
| `embedding`, `referenceCount`, `isAnalyzed`, `isOcrScheduled`, `isDeepAnalyzed` | | | no | Derived or monotonic; stay local / OR-merge. |
| `savedAt` | iOS has it (v13); lane A is adding it on Android (Room 14) | | no | Provenance, `min` on fold (`BookmarkMerge.swift`). |

**Spaces themselves are not synced.** `SpaceEntity`/`SpaceModel` have no Firestore collection and
`firestore.rules:19-23` only matches `bookmarks`. A pulled `spaceId` can therefore name a Space
that does not exist on this device. Adopting it blindly orphans the bookmark. Either sync Spaces
first (out of scope here) or have the merge adopt a remote `spaceId` only when that Space exists
locally, otherwise keep the local value and leave the remote stamp unconsumed. [verified for the
absence of a Spaces collection; consequence inferred]

## 3. Per-row versus per-field stamps (recommendation: per-field)

- **Per-row** (`curationUpdatedAt`, one column): simplest, one comparison. Loses data when two
  devices edit *different* curation fields of the same bookmark between syncs: A stars while B edits
  the note, the later row wins wholesale and the other edit is dropped. Notes are user-authored
  text, so the loss is the expensive kind.
- **Per-field** (`notesAt`, `spaceAt`, `favoriteAt`, `savedForLaterAt`): four additive
  `INTEGER NOT NULL DEFAULT 0` columns; the merge is one function applied four times, so it stays
  uniform: `lww(local, localAt, cloud, cloudAt)`.

**Recommendation: per-field.** The extra columns are additive and cheap on both stores, and the
Firestore shape (section 7) maps one-to-one. If scope forces a first cut, ship per-row with the
same Firestore shape and the same function and split later; do not ship per-row on the wire.

**Flag rule** (decision needed): with stamps, `isFavorite`/`isSavedForLater` become plain LWW and
the Android "local always wins" and iOS "OR" rules both retire. This is the only way an un-star on
B can ever reach A. `CloudPullMergeHardeningTest` `favorites stay local even when cloud is newer`
encodes the old rule and must be rewritten in the same change (not deleted: keep a case for
"cloud flag with an older or equal stamp loses").

**Optional phase 2 for notes**: LWW silently drops the losing text. If both sides edited since the
last common sync and the texts differ, keep the winner and append the loser the way the fold does
(`BookmarkMerge.noteSeparator`). That needs a per-row "last synced" base stamp; defer.

## 4. Clocks, skew and tie-breaking

Two clocks exist: device wall clock (edit time, available offline) and Firestore
`serverTimestamp()` (push time, authoritative but assigned late). Using the server stamp as the
*edit* time is wrong: an offline edit on A at 10:00 that syncs at 12:00 would outrank B's edit at
11:00 that synced at 11:01. Using raw device time is exposed to skew (a phone set a day ahead wins
every conflict until its clock is fixed).

**Recommendation: a hybrid logical clock (HLC) per curation edit, kept in a single `Int64`.**

- Layout (to be validated, not final): 48 bits milliseconds, 8 bits logical counter, 7 bits install-id
  hash; positive in `Int64`. 48 bits of ms outlasts any realistic horizon.
- On local edit: `hlc = max(now_ms, lastSeenHlc.ms) , counter++ if the ms did not advance`.
- On pull: fold every remote stamp into `lastSeenHlc` so a device with a slow clock still produces
  stamps that sort after anything it has seen. This bounds the damage from skew to "within the
  skew, concurrent edits are ordered arbitrarily but consistently", and a fast clock cannot be
  *exceeded* by a later honest edit only until the honest device next pulls.
- **Tie-break must be symmetric.** If equal stamps resolved as "cloud wins", A and B would swap
  values and never converge. Equal HLCs compare by the install-id bits already embedded in the low
  bits, so a genuine tie is only possible for the same writer; then the values are equal by
  construction.
- Skew guard: reject remote stamps more than, say, 24 h ahead of the local wall clock when folding
  into `lastSeenHlc` (otherwise one bad device poisons every peer's clock). Surface it in logs.
- `updatedAt` (`serverTimestamp()`) stays as the document-level "last pushed" stamp for diagnostics
  and for the existing content rule. It is not used for curation.

Why not the server timestamp alone: it cannot be assigned while offline, and the app is explicitly
offline-first (writes return at local-DB speed, `BookmarkRepositoryImpl.kt:55-60` comment).

## 5. Deletes and tombstones

Today a delete is a hard delete on both sides and neither pull nor push propagates it (section 1).
With shared subtrees this becomes a resurrection bug the moment LWW exists, because a pull that
adopts "the newer write" must also be able to adopt "the row is gone".

- Replace the cloud `delete` with a **tombstone**: set `deletedAt = <hlc>` and clear the curation
  map; keep the document for a retention window (proposal: 90 days, then a scheduled cleanup).
- Rule: tombstone vs row edit compares `deletedAt` with `max(curation stamps)`. Higher wins. A
  re-save after deletion (the X sync re-fetching the same id, or the user re-adding) produces fresh
  stamps and legitimately revives the row.
- Pull applies tombstones to local rows (delete locally) and **never** pushes a row that a
  tombstone outranks. Push-all must go (section 6).
- Local deletes also write the tombstone locally (or a small `deleted_ids` table) so an offline
  delete is not undone by the next pull before it has been pushed.
- Existing behaviour worth flagging, **[inferred, not verified]**: deleting a bookmark that is
  still bookmarked on X is probably undone by the next X sync, independent of this design; a tombstone
  must not be what prevents that.

## 6. Interaction with `SetOptions.merge()` and the push

`set(..., SetOptions.merge())` (`FirebaseSyncManager.kt:132-135`, `:152-155`;
`FirebaseSyncManager.swift:setData(... merge: true)`) does a field-level merge, nested maps
included [unverified against current Firestore docs; confirm before relying on it]. That is exactly
why it cannot arbitrate: a stale device pushing `curation.notes = {v, at}` overwrites a newer
`{v, at}` leaf, because merge replaces leaves unconditionally.

Required changes:

1. **Push only dirty rows**: rows whose local per-field stamp exceeds the stamp last confirmed
   from the cloud. Needs a per-row "pushed up to" marker or a dirty flag (one more column, or derive
   from `stamp > cloudStampLastSeen` stored in memory per sync, which is enough if the pull always
   runs first, as it does today at `BookmarkRepositoryImpl.kt:241` before the push at `:417`).
2. **Enforce monotonicity server-side** so a racing stale push cannot win: a rules clause
   comparing `request.resource.data.curation.<f>.at >= resource.data.curation.<f>.at`
   (sketch in section 7). A rejected write inside a `WriteBatch` fails the whole batch, so the push
   must either write per document or, on `PERMISSION_DENIED`, re-pull and retry the batch once.
3. Do not push `notes` until the privacy decision in section 2 is made; the per-field map allows
   shipping `spaceId`/flags first with `notes` kept local.

## 7. Firestore shape and rules impact

New nested map on the existing bookmark document; `updatedAt` (Timestamp) is unchanged:

```
curation: {
  notes:           { v: string | null, at: int64 },
  spaceId:         { v: string | null, at: int64 },
  isFavorite:      { v: bool,          at: int64 },
  isSavedForLater: { v: bool,          at: int64 }
}
deletedAt: int64   // tombstone, absent while live
```

- `at` is an HLC `Int64`, **not** a Firestore `Timestamp` (a Timestamp cannot carry the counter
  and install bits). Read with `getLong` (Android) and `Self.long` (iOS, `FirebaseSyncManager.swift:153`).
- **Absent is not cleared.** A document without `curation.<f>` means "no edit recorded", never
  "the user cleared it". A clear is written as `{ v: null, at: <hlc> }`. This is what keeps legacy
  documents (written by today's clients, with flat `isFavorite`/`spaceId`) from erasing local
  curation. The flat fields stay written for old readers during rollout.
- Rules sketch (**unverified, untested** - I did not run the emulator; adding the Firebase rules
  test harness is a new dependency and needs approval):
  keep `request.auth.uid == userId` ownership as is; add validation that `curation.*.at` is an int
  and `request.resource.data.curation[f].at >= resource.data.curation[f].at` when both exist.
  This does **not** widen access. The identity change in section 0.1 is the access-widening item and
  needs its own security-impact statement and sign-off.
- Forward compatibility: old clients ignore unknown fields (`doc.getString` etc.) and keep writing
  flat fields with merge, which would leave `curation` untouched, i.e. a legacy writer can change a
  flat field without bumping its `at`. During rollout the merge must treat "flat value differs from
  `curation.v` but `at` did not move" as a legacy edit with stamp 0 (loses to any real stamp).

## 8. Migration of rows with no stamp

- Default **0 = "older than any real edit"** on both stores (`INTEGER NOT NULL DEFAULT 0`;
  SwiftData `Int64 = 0`, the same pattern as `savedAt`). Do **not** back-stamp legacy values with
  the migration time: that would make every pre-migration value on a freshly updated device outrank
  genuine edits made earlier on a peer.
- Merge outcomes for field `f`:
  - local `at` < cloud `at`: adopt cloud (including a cleared `v: null`).
  - local `at` > cloud `at`: keep local; it is dirty and will push.
  - local `at` == cloud `at` and both > 0: same writer, values equal; no-op.
  - **both 0**: neither side has recorded an edit since migration, but pre-migration values may
    differ. Keep local and do nothing. Nothing is lost, and the next real edit on either device
    converges. (Union would be tempting for flags and wrong for notes: it duplicates text.)
  - local value present with `at == 0`, cloud has no `curation.<f>`: keep local, do not push (no edit
    to assert). It is seeded the first time the user edits it.
- Android: new columns are plain `ALTER TABLE ... ADD COLUMN ... DEFAULT 0`, no trigger changes.
  The stamps are set in `BookmarkRepositoryImpl` mutators (`setFavorite`, `setSavedForLater`,
  `updateNotes`, `assignToSpace`), **not** by a trigger: a trigger cannot tell `assignToSpace` from
  `fileByRules`, and it cannot compute an HLC.

## 9. The dedupe fold

iOS: `BookmarkMerge.fold` (`BookmarkMerge.swift:7-56`) unions curation: favourite/saved are OR-ed
(`:41-42`), notes are joined and de-duplicated (`joinedNotes`), `spaceId` takes the keeper's else the
first duplicate's (`:13`), `savedAt` is the earliest. `mergeDuplicates`
(`BookmarkRepositoryImpl.swift:524-541`) writes the folded row and deletes the duplicates.

Android has **no fold**: `deduplicateBySource` (`BookmarkRepositoryImpl.kt:542-566`) updates the
canonical row's source info and bulk-deletes the rest, so a duplicate's note or star is lost on
Android. (iOS pins this with `CurationLossTests`; there is no Android equivalent. Lane A may be
changing this area; confirm before building on it.)

Stamp rule for the keeper, per field:

- the fold left the field's value unchanged: keep the keeper's stamp;
- the fold changed it (notes concatenated, a flag flipped to true, a Space adopted from a
  duplicate): this is a new local edit, so **stamp = a fresh HLC tick (now)**. It must outrank
  both the keeper's and the duplicates' old stamps and propagate to peers;
- every duplicate that is deleted writes a tombstone (section 5) with its own fresh stamp, so a peer
  that still has the duplicate drops it instead of pushing it back.

Never copy a duplicate's stamp onto the keeper unless the value was copied verbatim, and even then
prefer "now": it is always safe because the result is genuinely a new edit.

## 10. Versions and migrations

- Android: lane A is taking Room to **14** (adds `savedAt`). LWW takes **14 -> 15**:
  `MIGRATION_14_15` adds the four stamp columns (and the tombstone column if the tombstone is
  stored locally), no triggers. Export `schemas/15.json`, update `AppDatabase.kt:13` and
  `:166-168`, model the migration test on `Migration12To13Test`.
- iOS is already at SwiftData **v13** (it has `savedAt`, `CurioMigrationPlan.swift:111-125`). LWW is
  **v13 -> v14**, a `.lightweight` stage (additive defaults). The same plan needs a checksum-marker
  model like `SavedAtEpoch` (`CurioMigrationPlan.swift:47-50, 121-125`) because the versioned schemas
  reference the same live classes and SwiftData rejects identical checksums.
- The comment at `CurioMigrationPlan.swift:58` says each iOS `versionIdentifier` "mirrors the Room
  database version". That stops being true as soon as Android lands v14 for `savedAt` while iOS
  already did it in v13, and LWW makes it v15 vs v14. Retire the convention and fix the comment;
  do not invent a SwiftData v15 to chase parity.
- The Mac target uses a no-op mirror, but compiles the same persistence sources (**[inferred]**
  from `macos/project.yml` including `ios/Curio` files), so the v14 migration reaches the Mac store
  with no sync behaviour behind it.

## 11. Test plan

Android (JUnit + Robolectric, as the existing suite):
1. Table-driven unit tests for the pure `mergeCurationField` (local newer / older / equal, 0 vs 0,
   0 vs real, absent vs cleared, tie-break symmetry, skew guard). No DB needed.
2. Flip `CloudPullCurationLwwKnownIssueTest` (replace `assertThrows` with the plain assertion) and
   rewrite `CloudPullMergeHardeningTest.favorites stay local...`.
3. `Migration14To15Test` from `Migration12To13Test`: legacy rows survive, columns default 0, exported
   schema matches.
4. DAO/repository: manual mutators stamp; `fileByRules`/`applySpaceRules`, embedding backfill and the
   pull merge itself do **not** bump any curation stamp.
5. Needs a seam: `BookmarkRepositoryImpl` takes the concrete `FirebaseSyncManager`
   (`BookmarkRepositoryImpl.kt:44`). Extract an interface (iOS already has `BookmarkCloudMirror`) so a
   two-device round trip can run against a fake cloud.

iOS (Swift Testing):
1. Flip the three known-issue tests; keep `a cloud row without curation never erases local curation`
   as the permanent absent-is-not-cleared guard.
2. Add the stamp to `BookmarkCloudMirror.pullBookmarks` (the compile break in the fake is the second
   tripwire noted in the test file).
3. `BookmarkMerge.fold` stamp tests (unchanged field keeps the stamp; changed field gets a fresh tick).
4. SwiftData v13 -> v14 lightweight migration test.
5. Two-store round trip with a shared fake mirror (feasible today because the mirror is a protocol),
   including push-dirty-only (spy asserts untouched rows are not pushed) and tombstones.

Cross-platform:
- One golden Firestore document (JSON) parsed by both clients to the same stamps; guards drift between
  the two `FirebaseSyncManager`s.
- Rules unit tests against the Firebase emulator (**new dev dependency: ask first**).

## 12. Order of work

1. Decide the shared-identity path (section 0.1) and the notes-sync privacy question (section 2).
   Without the first, ship nothing user-visible.
2. Extract the Android cloud-mirror interface; make Android read curation back (it currently does not).
3. Stamps + migrations (Room 14->15, SwiftData 13->14), mutators stamp, tests (1)-(4).
4. Push-dirty-only and tombstones.
5. Rules monotonicity (after sign-off), then the pull-side `mergeCurationField` switch-over, flipping
   the known-issue tests in the same change.

## 13. Open questions

- Is a custom-token / backend identity planned, and when? (blocker)
- Sync `notes` at all? (privacy)
- Flag rule: confirm plain per-field LWW, retiring both the Android "local wins" and iOS "OR" rules.
- Tombstone retention window.
- Whether Spaces sync first or the merge guards on Space existence.
